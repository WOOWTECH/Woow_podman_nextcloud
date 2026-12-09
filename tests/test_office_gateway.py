"""The Office gateway (config/gateway.conf, nextcloud-gateway.service) does not serve Collabora's admin console.

The gateway publishes OFFICE_BIND:OFFICE_PORT, the Office URL users reach (often through a tunnel), and proxies
/hosting/, /browser/ and /cool/ to Collabora. It answers 404 for the admin console and adds no credentials to
any request:
- /collabora-admin, /browser/dist/admin/ and /browser/<version hash>/admin/admin*.html, except
  adminIntegratorSettings.html (Nextcloud's Office settings page embeds it with a WOPI token);
- the admin websocket and metrics (/cool/adminws, /cool/getMetrics). Collabora dispatches /cool/ on the raw request
  URI, path and query alike, after decoding /cool/0x<hex>, so nginx checks $request_uri for every location.
Document editing (/cool/ websockets, /browser/ files, /hosting/discovery, /hosting/capabilities) is proxied as before,
and everything else goes to Nextcloud.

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


def route(block, raw):
    """What the server does with a request: ('return', code) or ('proxy', upstream)."""
    for name, args, children in block:  # server-level rewrite phase: `if ($request_uri ~* "...")`
        if name == 'if':
            var, op, regex = args[0].lstrip('('), args[1], args[2]
            assert var == '$request_uri' and op in ('~', '~*') and args[3:] == [')'], args
            if re.search(regex, raw, re.I if op == '~*' else 0):
                return action(children)
    loc, _ = find(block, nginx_uri(raw))
    assert loc is not None, raw
    return action(loc[2])


def action(directives):
    for name, args, _ in directives:
        if name == 'return':
            return ('return', args[0])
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
]

EDITING_PATHS = [
    '/hosting/discovery', '/hosting/capabilities', '/hosting/wopiAccessCheck',
    f'/browser/{HASH}/cool.html?WOPISrc=https%3A%2F%2Fcloud.example.invalid%2Findex.php%2Fapps%2Frichdocuments%2Fwopi%2Ffiles%2F12_oc',
    f'/browser/{HASH}/bundle.js', f'/browser/{HASH}/admin-bundle.js', f'/browser/{HASH}/l10n/localizations.json',
    f'/browser/{HASH}/admin/adminIntegratorSettings.html', f'/browser/{HASH}/admin/css/admin.css',
    f'/browser/{HASH}/admin/css/adminIntegratorSettings.css', f'/browser/{HASH}/admin/images/Compact.svg',
    '/cool/https%3A%2F%2Fcloud.example.invalid%2Findex.php%2Fapps%2Frichdocuments%2Fwopi%2Ffiles%2F12_oc/ws'
    '?WOPISrc=https%3A%2F%2Fcloud.example.invalid%2Findex.php%2Fapps%2Frichdocuments%2Fwopi%2Ffiles%2F12_oc&compat=/ws',
    '/cool/0x68747470733a2f2f636c6f75642e6578616d706c652e696e76616c6964/ws?WOPISrc=x&compat=/ws',
    '/cool/clipboard?WOPISrc=x&ServerId=1&ViewId=0&Tag=t', '/cool/media?WOPISrc=x&Tag=t',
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
            self.assertEqual(route(self.block, path), ('return', '404'), path)

    def test_editing_is_still_proxied_to_collabora(self):
        for path in EDITING_PATHS:
            self.assertEqual(route(self.block, path), ('proxy', OFFICE), path)

    def test_nextcloud_is_unchanged(self):
        for path in NEXTCLOUD_PATHS:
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
        app = (REPO / 'scripts/app.sh').read_text(encoding='utf-8')
        self.assertIn('cp -p "$REPO/config/gateway.conf" "$w/out/config/gateway.conf"', app)
        unit = (REPO / 'quadlet/optional/nextcloud-gateway.container').read_text(encoding='utf-8')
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


if __name__ == '__main__':
    unittest.main()
