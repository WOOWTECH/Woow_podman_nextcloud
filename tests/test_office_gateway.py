"""The Office gateway (config/gateway.conf, nextcloud-gateway.service) does not serve Collabora's admin console.

The gateway publishes HOST_BIND:HOST_PORT, the URL users reach Nextcloud and Office at (often through a tunnel), and proxies
/hosting/, /browser/ and /cool/ to Collabora. It answers 404 for the admin console and adds no credentials to
any request:
- /collabora-admin, /browser/dist/admin/ and /browser/<version hash>/admin/admin*.html, except
  adminIntegratorSettings.html (Nextcloud's Office settings page embeds it with a WOPI token);
- the admin websocket and metrics (/cool/adminws, /cool/getMetrics). Collabora dispatches /cool/ on the raw request
  URI, path and query alike, after decoding /cool/0x<hex>, so nginx checks $request_uri for every location;
- any URI containing Collabora's hex form cool/0x<hex>, on the three locations that proxy to Collabora: Collabora
  rewrites it before routing (an undecodable token is dropped), so no list of decoded forms can keep up; the editor
  only uses it with hexify_embedded_urls, which quadlet/nextcloud-office.container keeps off.
Document editing (/cool/ websockets, /browser/ files, /hosting/discovery, /hosting/capabilities) is proxied as before,
and everything else goes to Nextcloud, paths that happen to contain cool/0x included.

No nginx binary is needed: the configuration is parsed and requests are matched with nginx's location rules (exact,
longest prefix, ^~, regexes in order, nested locations), as in the same check of the Home Assistant add-on
(WOOWTECH/Woow_ha_nextcloud test/test-collabora-admin.py).
"""
from pathlib import Path
import re
import unittest
import urllib.parse

REPO = Path(__file__).resolve().parents[1]
CONF = REPO / 'config/gateway.conf'
OFFICE = 'http://nextcloud-office:9980'
NEXTCLOUD = 'http://nextcloud-app:80'
HASH = '0123456789abcdef'


# --- a small nginx configuration reader -----------------------------------------------------------

def tokens(text):
    """nginx tokens as (value, quoted); comments dropped, quotes removed."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c.isspace():
            i += 1
        elif c == '#':
            j = text.find('\n', i)
            i = n if j < 0 else j + 1
        elif c in '{};':
            out.append((c, False))
            i += 1
        elif c in '"\'':
            j = i + 1
            while text[j] != c:
                j += 2 if text[j] == '\\' else 1
            out.append((text[i + 1:j], True))
            i = j + 1
        else:
            j = i
            while j < n and not text[j].isspace() and text[j] not in '{};"\'':
                j += 1
            out.append((text[i:j], False))
            i = j
    return out


def parse(text):
    """Directives as [name, args, children]; children is None for a simple directive."""
    top, stack, args = [], [], []
    stack.append(top)
    for value, quoted in tokens(text):
        if not quoted and value == ';':
            stack[-1].append([args[0], args[1:], None])
            args = []
        elif not quoted and value == '{':
            node = [args[0], args[1:], []]
            stack[-1].append(node)
            stack.append(node[2])
            args = []
        elif not quoted and value == '}':
            stack.pop()
        else:
            args.append(value)
    return top


def server(text):
    servers = [d for d in parse(text) if d[0] == 'server']
    assert len(servers) == 1, servers
    return servers[0][2]


def locations(block):
    out = []
    for name, args, children in block:
        if name == 'location':
            mod, arg = (args[0], args[1]) if len(args) == 2 else ('', args[0])
            out.append((mod, arg, children))
    return out


def find(block, uri):
    """(location, final) as ngx_http_core_find_location: final when an exact or regex location decided."""
    locs = locations(block)
    for loc in locs:
        if loc[0] == '=' and loc[1] == uri:
            return loc, True
    prefixes = [loc for loc in locs if loc[0] in ('', '^~') and uri.startswith(loc[1])]
    best = max(prefixes, key=lambda loc: len(loc[1])) if prefixes else None
    chosen = best
    if best is not None and locations(best[2]):
        nested, final = find(best[2], uri)
        if final:
            return nested, True
        chosen = nested or best
    if best is None or best[0] != '^~':
        for loc in locs:
            if loc[0] in ('~', '~*') and re.search(loc[1], uri, re.I if loc[0] == '~*' else 0):
                nested, _ = find(loc[2], uri) if locations(loc[2]) else (None, False)
                return nested or loc, True
    return chosen, False


def nginx_uri(raw):
    """$uri for a raw request URI: no query, percent-decoded, merged slashes, no dot segments."""
    path = urllib.parse.unquote(raw.split('?', 1)[0])
    out = []
    for seg in re.sub('/+', '/', path).split('/')[1:]:
        if seg == '..':
            if out:
                out.pop()
        elif seg != '.':
            out.append(seg)
    return '/' + '/'.join(out)


def if_matches(args, raw):
    """`if ($request_uri ~* "...")`, the only kind of `if` in this configuration."""
    var, op, regex = args[0].lstrip('('), args[1], args[2]
    assert var == '$request_uri' and op in ('~', '~*') and args[3:] == [')'], args
    return re.search(regex, raw, re.I if op == '~*' else 0) is not None


def request_uri(target):
    """$request_uri for a request-target. nginx keeps only the path and query of an absolute-form target
    (GET http://host//cool/x HTTP/1.1 gives //cool/x), and forwards that same string upstream; the method and the
    HTTP version (HEAD, POST, HTTP/1.0) do not change it."""
    m = re.match(r'^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*(.*)$', target)
    return (m.group(1) or '/') if m else target


def route(block, target):
    """What the server does with a request: ('return', code) or ('proxy', upstream)."""
    raw = request_uri(target)
    for name, args, children in block:  # server-level rewrite phase
        if name == 'if' and if_matches(args, raw):
            return action(children, raw)
    loc, _ = find(block, nginx_uri(raw))
    assert loc is not None, raw
    return action(loc[2], raw)


def action(directives, raw):
    """The location's rewrite phase (`if`, `return`, in order), then its content handler."""
    for name, args, children in directives:
        if name == 'if' and if_matches(args, raw):
            return action(children, raw)
        if name == 'return':
            return ('return', args[0])
    for name, args, _ in directives:
        if name == 'proxy_pass':
            return ('proxy', args[0])
    return ('static', None)


# --- the paths ------------------------------------------------------------------------------------

ADMIN_PATHS = [
    '/collabora-admin', '/collabora-admin/', '/collabora-admin/admin.html',
    '/browser/dist/admin/', '/browser/dist/admin/admin.html', '/browser/dist/admin/adminSettings.html',
    '/browser/dist/admin/adminIntegratorSettings.html', '/browser/dist/admin/css/admin.css',
    '/browser/dist//admin/admin.html', '/browser/x/../dist/admin/admin.html', '/browser/dist/%61dmin/admin.html',
] + [f'/browser/{HASH}/admin/{page}.html' for page in (
    'admin', 'adminSettings', 'adminHistory', 'adminAnalytics', 'adminLog', 'adminClusterOverview',
    'adminClusterOverviewAbout', 'ADMIN')] + [
    '/browser/Dist/admin/admin.html', f'/browser/{HASH}/admin%2Fadmin.html',
    '/cool/adminws', '/cool/adminws/', '/cool//adminws', '/cool/?adminws', '/cool/??/adminws',
    '/cool/getMetrics', '/cool/getmetrics', '/cool/?getMetrics',
    '/cool/0x61646d696e7773', '/cool/0x61646D696E7773', '/cool/0x6765744d657472696373',
    '/cool/0x2f61646d696e7773', '/cool/0x3F61646d696e7773', '/cool/0x/adminws', '/cool/0x2f/?adminws',
    '/cool/adminws/../../hosting/discovery', '/cool/adminws/../../browser/dist/cool.html',
    # Leading slashes: nginx merges them for location matching but keeps them in $request_uri and forwards them, and
    # Collabora 26.04.6 and later collapse them; the same in absolute form (any method, HTTP/1.0 too).
    '//cool/adminws', '//cool/getMetrics', '///cool/getMetrics', '//cool//adminws', '//cool/?adminws',
    '////cool/adminws/', '//cool/getmetrics?x=1', '//cool/0x61646d696e7773', '//cool/0x2f/?adminws',
    'http://cloud.example.invalid//cool/adminws', 'http://cloud.example.invalid///cool/getMetrics?x=1',
    'HTTP://cloud.example.invalid//cool//adminws', 'http://cloud.example.invalid/cool/adminws',
    'http://cloud.example.invalid:8080//cool/getMetrics',
    '//collabora-admin/', '//browser/dist/admin/admin.html', f'///browser/{HASH}/admin/adminSettings.html',
    f'http://cloud.example.invalid//browser/{HASH}/admin/admin.html', 'http://cloud.example.invalid//collabora-admin',
]

EDITING_PATHS = [
    '/hosting/discovery', '/hosting/capabilities', '/hosting/wopiAccessCheck',
    f'/browser/{HASH}/cool.html?WOPISrc=https%3A%2F%2Fcloud.example.invalid%2Findex.php%2Fapps%2Frichdocuments%2Fwopi%2Ffiles%2F12_oc',
    f'/browser/{HASH}/bundle.js', f'/browser/{HASH}/admin-bundle.js', f'/browser/{HASH}/l10n/localizations.json',
    f'/browser/{HASH}/admin/adminIntegratorSettings.html', f'/browser/{HASH}/admin/css/admin.css',
    f'/browser/{HASH}/admin/css/adminIntegratorSettings.css', f'/browser/{HASH}/admin/images/Compact.svg',
    '/cool/https%3A%2F%2Fcloud.example.invalid%2Findex.php%2Fapps%2Frichdocuments%2Fwopi%2Ffiles%2F12_oc/ws'
    '?WOPISrc=https%3A%2F%2Fcloud.example.invalid%2Findex.php%2Fapps%2Frichdocuments%2Fwopi%2Ffiles%2F12_oc&compat=/ws',
    '/cool/clipboard?WOPISrc=x&ServerId=1&ViewId=0&Tag=t', '/cool/media?WOPISrc=x&Tag=t',
    'http://cloud.example.invalid/hosting/discovery', f'http://cloud.example.invalid/browser/{HASH}/cool.html',
    # The editor's fallback without websockets (proxy socket): the websocket URL + /<session>/<command>/<serial>,
    # the session a hex string.
    '/cool/https%3A%2F%2Fcloud.example.invalid%2Findex.php%2Fapps%2Frichdocuments%2Fwopi%2Ffiles%2F12_oc/ws'
    '?WOPISrc=https%3A%2F%2Fcloud.example.invalid%2Findex.php%2Fapps%2Frichdocuments%2Fwopi%2Ffiles%2F12_oc'
    '&compat=/ws/0f1e2d3c4b5a6978/write/3',
]

# Collabora decodes cool/0x<hex> wherever it appears in the raw URI, before routing, and drops a token it cannot
# decode; the editor sends that form only with hexify_embedded_urls, which the office unit keeps off. So every
# Collabora-bound URI containing it answers 404 (in any case), however it is built.
HEX_PATHS = [
    '/cool/0x1/adminws', '/cool/0xabc/getMetrics', '/cool/0xZ/getMetrics', '/cool/0xabc/adminws?x',
    '/browser/dist/cool/0x2e2e2f61646d696e/admin.html', f'/browser/{HASH}/cool/0x2e2e2f61646d696e/adminSettings.html',
    '/browser/dist/cool/0x2e2e2f61646d696e/adminIntegratorSettings.html', '/browser/dist/xcool/0x2e2e2f/admin.html',
    '/cool/0x68747470733a2f2f636c6f75642e6578616d706c652e696e76616c6964/ws?WOPISrc=x&compat=/ws',
    '/cool/0X1/adminws', '/browser/dist/COOL/0x2e2e2f61646d696e/admin.html', '/hosting/discovery/cool/0x1/x',
    '/hosting/capabilities?cool/0x1', '/cool/clipboard?WOPISrc=cool/0x2f&Tag=t', '/remote.php/../cool/0x1/adminws',
    '//cool/0x1/adminws',
]

# Nextcloud's own requests are not proxied to Collabora, so a folder or file whose path contains the same letters
# is served as before.
NEXTCLOUD_LOOKALIKES = [
    '/remote.php/dav/files/admin/cool/0x1f.txt', '/remote.php/webdav/School/Cool/0X01%20notes.md',
    '/index.php/apps/files/files/12?dir=/cool/0xproject', '/apps/files/files/12?dir=/cool/0xproject',
]

NEXTCLOUD_PATHS = [
    '/', '/status.php', '/login', '/index.php/apps/files/', '/apps/files/', '/apps/richdocuments/index',
    '/remote.php/dav/files/admin/', '/ocs/v2.php/cloud/user', '/index.php/apps/richdocuments/wopi/files/12_oc',
    '/settings/admin/richdocuments',
]


class OfficeGateway(unittest.TestCase):
    def setUp(self):
        self.text = CONF.read_text(encoding='utf-8')
        self.block = server(self.text)

    def test_admin_console_answers_404(self):
        for path in ADMIN_PATHS:
            with self.subTest(path=path):
                self.assertEqual(route(self.block, path), ('return', '404'))

    def test_editing_is_still_proxied_to_collabora(self):
        for path in EDITING_PATHS:
            self.assertEqual(route(self.block, path), ('proxy', OFFICE), path)

    def test_hex_form_answers_404(self):
        for path in HEX_PATHS:
            with self.subTest(path=path):
                self.assertEqual(route(self.block, path), ('return', '404'))

    def test_every_location_that_reaches_collabora_refuses_the_hex_form(self):
        rule = ['if', ['($request_uri', '~*', 'cool/0x', ')'], [['return', ['404'], None]]]
        proxied = [loc for loc in locations(self.block) if ['proxy_pass', [OFFICE], None] in loc[2]]
        self.assertEqual(sorted(loc[1] for loc in proxied), ['/browser/', '/cool/', '/hosting/'])
        for loc in proxied:
            self.assertIn(rule, loc[2], loc[1])

    def test_the_office_unit_keeps_hex_urls_off(self):
        # The editor uses cool/0x<hex> URLs only with hexify_embedded_urls; the gateway refuses them.
        unit = (REPO / 'quadlet/nextcloud-office.container').read_text(encoding='utf-8')
        params = [line for line in unit.splitlines() if line.startswith('Environment="extra_params=')]
        self.assertEqual(len(params), 1, params)
        self.assertIn(' --o:hexify_embedded_urls=false', params[0])

    def test_nextcloud_is_unchanged(self):
        for path in NEXTCLOUD_PATHS + NEXTCLOUD_LOOKALIKES:
            self.assertEqual(route(self.block, path), ('proxy', NEXTCLOUD), path)
        self.assertEqual(route(self.block, '/.well-known/carddav'), ('return', '301'))
        self.assertEqual(route(self.block, '/.well-known/caldav'), ('return', '301'))

    def test_no_credentials_are_added_to_any_request(self):
        lowered = self.text.lower()
        for word in ('authorization', 'password', 'passwd', 'base64', 'auth_basic', 'secret'):
            self.assertNotIn(word, lowered)

    def test_only_the_three_editing_prefixes_reach_collabora(self):
        def walk(block, path=()):
            for name, args, children in block:
                if name == 'location':
                    yield from walk(children, path + (' '.join(args),))
                elif name == 'proxy_pass' and args[0] == OFFICE:
                    yield path
        self.assertEqual(sorted(walk(self.block)), [('^~ /browser/',), ('^~ /cool/',), ('^~ /hosting/',)])

    def test_the_installer_deploys_this_file(self):
        # app_gateway_config (scripts/app.sh) installs it when it differs and restarts the gateway; install.sh calls it.
        app = (REPO / 'scripts/app.sh').read_text(encoding='utf-8')
        self.assertIn('local src=$REPO/config/gateway.conf dest=$HOME/.config/nextcloud/gateway.conf', app)
        self.assertIn('ql_mark_changed "$APP" nextcloud-gateway.service', app)
        install = (REPO / 'scripts/install.sh').read_text(encoding='utf-8')
        self.assertIn('\napp_gateway_config\n', install)
        unit = (REPO / 'quadlet/nextcloud-gateway.container').read_text(encoding='utf-8')
        self.assertIn('\nVolume=%h/.config/nextcloud/gateway.conf:/etc/nginx/conf.d/default.conf:ro\n', unit)

    def test_matcher_follows_nginx_rules(self):
        # The matcher itself: ^~ stops regexes, nested regexes inside ^~ are used, longest prefix wins.
        block = server('server { location ^~ /a/ { location ~ x { return 1; } proxy_pass p; } '
                       'location ~ y { return 2; } location /b/ { return 3; } location ~ /b/z { return 4; } '
                       'location = /c { return 5; } location ^~ /a/long/ { return 6; } }')
        self.assertEqual(route(block, '/a/y'), ('proxy', 'p'))
        self.assertEqual(route(block, '/a/x'), ('return', '1'))
        self.assertEqual(route(block, '/a/long/x'), ('return', '6'))
        self.assertEqual(route(block, '/b/q'), ('return', '3'))
        self.assertEqual(route(block, '/b/z'), ('return', '4'))
        self.assertEqual(route(block, '/b/y'), ('return', '2'))
        self.assertEqual(route(block, '/c'), ('return', '5'))
        self.assertEqual(nginx_uri('/a//b/./c/../d%2Fe?x=/y'), '/a/b/d/e')
        # An `if` inside a location runs before its proxy_pass and sees the raw URI, query included.
        block = server('server { location ^~ /d/ { proxy_pass p; if ($request_uri ~* "x/0x") { return 7; } } }')
        self.assertEqual(route(block, '/d/a'), ('proxy', 'p'))
        self.assertEqual(route(block, '/d/X/0X1'), ('return', '7'))
        self.assertEqual(route(block, '/d/a?b=x/0x'), ('return', '7'))
        self.assertEqual(route(block, '/q/../d/x/0x'), ('return', '7'))
        # Absolute form: only the path and query count, as nginx's $request_uri.
        self.assertEqual(request_uri('http://h//cool/x?y'), '//cool/x?y')
        self.assertEqual(request_uri('HTTPS://h:8080/a'), '/a')
        self.assertEqual(request_uri('//cool/x'), '//cool/x')
        self.assertEqual(route(block, 'http://h//d/x/0x'), ('return', '7'))


if __name__ == '__main__':
    unittest.main()
