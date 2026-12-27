"""The settings page contract (protocol v2) of this package: config/settings.json, the vendored engine
scripts/lib/woow_app_settings.py and its stub scripts/settings.py (canonical copies: WOOWTECH/Woow_cockpit
app-settings/).

get, apply, action and doc run through scripts/settings.py the way the Cockpit helper runs them (python3 -I, as the
app's owner, HOME set), against a throw-away copy of the package: the installer and the maintenance scripts there are
fakes that only record how they were called, and systemctl, systemd-run and podman are PATH shims. Nothing here
touches the real systemd or Podman, and no container is created.

    python3 -m unittest discover -s tests -p 'test_app_settings.py' -v
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
# The engine release this package vendors: Woow_cockpit app-settings/VERSIONS. Upgrading the engine = copy
# woow_app_settings.py and settings-stub.py again and change these lines together.
ENGINE_VERSION = '2.0.8'
ENGINE_SHA256 = 'eedf65b0c7780d705c83f6e82c69f56951fe3caf6cc9ff4de63cdc309004e59f'
STUB_SHA256 = '5c7bd0a37490c10aa7caccb4b031130f44470ad69c2fc964aa977aef7e020ee7'

MANIFEST = json.loads((REPO / 'config/settings.json').read_text(encoding='utf-8'))
_SPEC = importlib.util.spec_from_file_location('woow_app_settings_vendored', REPO / 'scripts/lib/woow_app_settings.py')
engine = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(engine)

# One fake for systemctl, systemd-run, podman and git (symlinked under each name). State: $SHIM_STATE (JSON); every
# call is appended to $SHIM_LOG. systemd-run runs the unit's command at once, as the transient unit would.
SHIM = r'''
import json, os, subprocess, sys
tool, args = os.path.basename(sys.argv[0]), sys.argv[1:]
with open(os.environ['SHIM_STATE'], encoding='utf-8') as handle:
    state = json.load(handle)

def record(**extra):
    with open(os.environ['SHIM_LOG'], 'a', encoding='utf-8') as handle:
        handle.write(json.dumps({'tool': tool, 'argv': args, **extra}) + '\n')

def save():
    with open(os.environ['SHIM_STATE'], 'w', encoding='utf-8') as handle:
        json.dump(state, handle)

if tool == 'systemctl':
    words = [word for word in args if word != '--user']
    record()
    if words[0] == 'is-active':
        sys.exit(0 if words[-1] in state.get('active', []) else 3)
    if words[0] == 'show':
        if '--property=LoadState' in words and '--property=ActiveState' in words:
            if state.get('show_exit'):
                sys.exit(state['show_exit'])
            unit = words[1]
            active = unit in state.get('active', [])
            print('LoadState=' + ('loaded' if active else 'not-found'))
            print('ActiveState=' + ('active' if active else 'inactive'))
            sys.exit(0)
        prop = next(word.split('=', 1)[1] for word in words if word.startswith('--property='))
        unit = words[-1]
        if prop == 'LoadState':
            print('loaded' if unit in state.get('loaded', []) else 'not-found')
        else:
            print('inactive' if unit in state.get('inactive', []) else 'active')
        sys.exit(0)
    sys.exit(0)
if tool == 'systemd-run':
    record()
    with open(os.environ['SHIM_RUN_OUT'], 'a', encoding='utf-8') as out:
        subprocess.run(args[args.index('--') + 1:], stdin=subprocess.DEVNULL, stdout=out, stderr=out)
    sys.exit(0)
if tool == 'podman':
    secrets = state.setdefault('secrets', {})  # name -> labels
    if args[:2] == ['secret', 'create']:
        record(stdin=sys.stdin.read())
        secrets[args[-2]] = dict(args[i + 1].split('=', 1) for i, word in enumerate(args) if word == '--label')
        save()
        sys.exit(0)
    record()
    if args[:2] == ['secret', 'inspect']:
        if args[-1] not in secrets:
            print('Error: no secret with name or id: no such secret', file=sys.stderr)
            sys.exit(125)
        print(json.dumps([{'ID': 'f00d', 'Spec': {'Name': args[-1], 'Labels': secrets[args[-1]]}}]))
        sys.exit(0)
    sys.exit(0)
record()
if tool == 'git' and 'describe' in args:
    print('v0.0.0-1-gabcdef0')
    sys.exit(0)
sys.exit(1)
'''

FAKE_SCRIPT = '''#!/bin/bash
# A stand-in for {path}: records its arguments, working directory and WOOW_SETTINGS_CHANGES.
printf '%s|%s|%s\\n' "$*" "$PWD" "${{WOOW_SETTINGS_CHANGES-}}" >>"$HOME/fake-calls"
printf '{{"tool": "{path}", "argv": []}}\\n' >>"$SHIM_LOG"
exit 0
'''


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class Package:
    """A copy of this package (stub, vendored engine, manifest, documents, version sources; fake scripts) and the
    owner's home after a first install (the env file made from the example, the quadlet-lib install manifest)."""

    def __init__(self, root, env_text=None):
        self.root = Path(root)
        self.pkg, self.home, self.bin = self.root / 'pkg', self.root / 'home', self.root / 'bin'
        keep = ['scripts/settings.py', 'scripts/lib/woow_app_settings.py', 'config/settings.json']
        keep += [MANIFEST['docs'][name] for name in ('guide', 'changelog') if name in MANIFEST.get('docs', {})]
        keep += [value for source in MANIFEST.get('version', []) for kind, value in source.items() if kind != 'git']
        for rel in keep:
            (self.pkg / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO / rel, self.pkg / rel)
        scripts = [MANIFEST['install']['argv'][0]] if 'install' in MANIFEST else []
        scripts += [action['argv'][0] for action in MANIFEST.get('actions', [])]
        for rel in scripts:
            (self.pkg / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.pkg / rel).write_text(FAKE_SCRIPT.format(path=rel), encoding='utf-8')
            os.chmod(self.pkg / rel, 0o755)
        self.env_file = self.home / MANIFEST['env_file']
        self.env_file.parent.mkdir(parents=True, mode=0o700)
        self.env_file.write_text(ENV_EXAMPLE.read_text(encoding='utf-8') if env_text is None else env_text,
                                 encoding='utf-8')
        os.chmod(self.env_file, 0o600)
        quadlet = self.home / '.local/state/woow-quadlet' / MANIFEST.get('quadlet_app', MANIFEST['app'])
        quadlet.mkdir(parents=True)
        (quadlet / 'manifest').write_text('0000  /home/owner/.config/containers/systemd/x.container\n')
        self.state = self.home / '.local/state' / MANIFEST['app']
        self.bin.mkdir()
        shim = self.bin / 'shim.py'
        shim.write_text(f'#!{sys.executable} -I\n' + SHIM, encoding='utf-8')
        os.chmod(shim, 0o755)
        for tool in ('systemctl', 'systemd-run', 'podman', 'git'):
            os.symlink(shim, self.bin / tool)
        self.shim_state, self.shim_log = self.root / 'shim.json', self.root / 'shim.log'
        self.set_shim(loaded=list(MANIFEST.get('units', [])))
        self.env = {'HOME': str(self.home), 'PATH': f'{self.bin}:/usr/bin:/bin', 'LANG': 'C.UTF-8',
                    'SHIM_STATE': str(self.shim_state), 'SHIM_LOG': str(self.shim_log),
                    'SHIM_RUN_OUT': str(self.root / 'run.out')}

    def set_shim(self, **state):
        self.shim_state.write_text(json.dumps(state), encoding='utf-8')

    def calls(self, tool=None):
        if not self.shim_log.exists():
            return []
        entries = [json.loads(line) for line in self.shim_log.read_text(encoding='utf-8').splitlines()]
        return [entry for entry in entries if tool is None or entry['tool'] == tool]

    def restarts(self):
        return [c['argv'] for c in self.calls('systemctl') if {'restart', 'try-restart', 'start'} & set(c['argv'])]

    def script_calls(self):
        path = self.home / 'fake-calls'
        return path.read_text(encoding='utf-8').splitlines() if path.exists() else []

    def run(self, *argv, stdin=None):
        result = subprocess.run([sys.executable, '-I', str(self.pkg / 'scripts/settings.py'), *argv],
                                input=None if stdin is None else json.dumps(stdin),
                                stdin=subprocess.DEVNULL if stdin is None else None, capture_output=True, text=True,
                                env=self.env, timeout=60, cwd=str(self.root))
        lines = [line for line in result.stdout.splitlines() if line.strip()]
        assert len(lines) == 1, f'expected one JSON line, got {result.stdout!r} {result.stderr!r}'
        data = json.loads(lines[0])
        assert result.returncode == (0 if data['ok'] else 1), (result.returncode, data)
        return data

    def apply(self, request):
        return self.run('apply', stdin=request)

    def env_value(self, key):
        """The value podman --env-file and quadlet-lib read: the last KEY= line."""
        value = None
        for line in self.env_file.read_text(encoding='utf-8').splitlines():
            if line.startswith(key + '='):
                value = line[len(key) + 1:]
        return value

    def status(self):
        return json.loads((self.state / 'settings-apply.json').read_text(encoding='utf-8'))


class PackageCase(unittest.TestCase):
    env_text = None

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.p = Package(self.temp.name, self.env_text)


def fields():
    return {field['key']: field for field in MANIFEST['fields']}


def validated():
    return engine.validate_manifest(json.loads(json.dumps(MANIFEST)))


def unit_source(unit):
    """The file of this repo that becomes `unit` (a Quadlet .container, or a plain unit under systemd/)."""
    name = unit[:-len('.service')]
    found = [p for p in REPO.glob('quadlet/**/*.container') if p.stem == name]
    found += [p for p in REPO.glob('systemd/**/*.service') if p.name == unit]
    return found[0] if len(found) == 1 else None


class Contract(PackageCase):
    """The same checks in every package that adopts the engine."""

    def test_engine_and_stub_are_the_pinned_canonical_copies(self):
        self.assertEqual(sha256(REPO / 'scripts/lib/woow_app_settings.py'), ENGINE_SHA256)
        self.assertEqual(engine.ENGINE_VERSION, ENGINE_VERSION)
        self.assertEqual(sha256(REPO / 'scripts/settings.py'), STUB_SHA256)
        self.assertTrue(os.access(REPO / 'scripts/settings.py', os.X_OK))

    def test_manifest_passes_the_engine_and_names_this_repo(self):
        manifest = validated()
        self.assertEqual(manifest['app'], APP)
        self.assertEqual(manifest['env_file'], f'.config/{CONFIG_DIR}/{ENV_EXAMPLE.name[:-len(".example")]}')
        for unit in manifest['units']:
            self.assertIsNotNone(unit_source(unit), f'{unit}: no quadlet/*.container or systemd/*.service for it')
        for name in ('guide', 'changelog'):
            self.assertTrue((REPO / manifest['docs'][name]).is_file(), name)
        self.assertEqual(manifest['docs']['homepage'], f'https://github.com/WOOWTECH/{REPO_NAME}')
        if manifest['install']:
            self.assertTrue((REPO / manifest['install']['argv'][0]).is_file())
        for action in manifest['actions']:
            self.assertTrue((REPO / action['argv'][0]).is_file(), action['id'])
            self.assertTrue(os.access(REPO / action['argv'][0], os.X_OK), action['id'])
        # Every field is exercised by the apply test below.
        self.assertEqual(sorted(SAMPLES), sorted(fields()))

    def test_runtime_fields_restart_only_units_that_read_their_value(self):
        for field in validated()['fields']:
            if field['apply'] != 'runtime':
                continue
            for unit in field['restart']:
                text = unit_source(unit).read_text(encoding='utf-8')
                with self.subTest(field=field['key'], unit=unit):
                    if field['storage']['kind'] == 'podman_secret':
                        self.assertRegex(text, rf'(?m)^Secret={re.escape(field["storage"]["name"])},')
                    else:
                        self.assertIn(f'\nEnvironmentFile=%h/{field["storage"]["file"]}\n', text)

    def test_get_on_a_fresh_install(self):
        data = self.p.run('get')
        self.assertEqual((data['ok'], data['schema'], data['engine'], data['app'], data['installed']),
                         (True, 2, ENGINE_VERSION, APP, True))
        self.assertNotIn('problems', data)  # the example env file holds only values the page accepts
        self.assertRegex(data['package_version'], r'^[0-9A-Za-z][0-9A-Za-z.+_~:-]*$')
        self.assertEqual(sorted(data['docs']), ['changelog', 'guide', 'homepage'])
        self.assertEqual([f['key'] for f in data['fields']], [f['key'] for f in MANIFEST['fields']])
        for field in validated()['fields']:
            value = data['values'][field['key']]
            if field['type'] == 'password':
                self.assertEqual(value, {'set': False}, field['key'])
            elif field['type'] != 'env_list':
                raw = engine.EnvFile.load(self.p.env_file, 'env').get(field['env'][0])
                self.assertEqual(value, engine.decode(field, raw)[0], field['key'])
        self.assertEqual(data['apply'], {'state': 'idle'})
        self.assertEqual(self.p.calls('systemd-run'), [])

    def test_documents(self):
        for name in ('guide', 'changelog'):
            data = self.p.run('doc', name)
            self.assertEqual((data['doc'], data['path'], data['truncated']), (name, MANIFEST['docs'][name], False))
            self.assertTrue(data['markdown'].strip())

    def test_each_field_applies_the_way_it_declares(self):
        for key, value in SAMPLES.items():
            with self.subTest(key):
                p = Package(tempfile.mkdtemp(dir=self.temp.name), self.env_text)
                field = next(f for f in validated()['fields'] if f['key'] == key)
                request = {'set': {key: value}}
                if 'confirm_change' in field:
                    self.assertEqual(p.apply(request)['code'], 'confirm-required')
                    request['confirm'] = [key]
                data = p.apply(request)
                self.assertTrue(data['ok'], data)
                self.assertEqual((data['changes'], data['started']), ([key], True))
                self.assertEqual(data['install'], field['apply'] == 'install')
                self.assertEqual(data['restart'], [u for u in MANIFEST['units'] if u in field['restart']])
                run = p.calls('systemd-run')[0]['argv']
                self.assertEqual(run[:4], ['--user', '--quiet', '--collect', f'--unit={APP}-settings-apply.service'])
                self.assertEqual(run[-3:], ['-I', str((p.pkg / 'scripts/lib/woow_app_settings.py').resolve()), 'run'])
                if field['apply'] == 'install':
                    self.assertEqual(p.script_calls(), [f'|{p.pkg.resolve()}|{key}'])
                else:
                    self.assertEqual(p.script_calls(), [])
                self.assertEqual(p.restarts(), [['--user', 'try-restart', *data['restart']]] if data['restart'] else [])
                if field['storage']['kind'] == 'podman_secret':
                    create = [c for c in p.calls('podman') if c['argv'][:2] == ['secret', 'create']]
                    self.assertEqual([(c['argv'], c['stdin']) for c in create],
                                     [(['secret', 'create', '--replace', '--label', f'io.woowtech.app={APP}',
                                        field['storage']['name'], '-'], value)])
                    self.assertEqual(p.run('get')['values'][key], {'set': True})
                    for path in p.state.iterdir():
                        self.assertNotIn(value.encode(), path.read_bytes(), path.name)
                elif field['type'] == 'env_list':
                    text = p.env_file.read_text(encoding='utf-8')
                    block = text[text.index(f'# BEGIN woow-app-settings {key}\n'):]
                    for entry in value:
                        self.assertIn(f'\n{entry["name"]}={entry["value"]}\n', block)
                else:
                    text = engine.encode(field, engine.normalize(field, value, reserved=frozenset(),
                                                                 outside=frozenset()))
                    for env in field['env']:
                        self.assertEqual(p.env_value(env), text, env)
                self.assertEqual(stat.S_IMODE(p.env_file.stat().st_mode), 0o600)
                self.assertEqual(p.status()['state'], 'succeeded')
                self.assertEqual(p.run('get')['values'][key], {'set': True} if field['type'] == 'password' else
                                 (value if field['type'] != 'number' else int(value)))


# ======================================================================================================== the package
# Everything above this line is the same in every package; below are this package's names and checks.
ENV_EXAMPLE = REPO / 'config/nextcloud.env.example'
APP = 'nextcloud'
CONFIG_DIR = 'nextcloud'
REPO_NAME = 'Woow_podman_nextcloud'
# One valid value for every field, different from the example env file's (Contract applies each one).
SAMPLES = {
    'php_memory_limit': '1G',
    'php_upload_limit': '2G',
    'default_phone_region': 'JP',
    'office_enabled': True,
    'office_origin': 'https://cloud.example.com',
    'overwriteprotocol': 'https',
    'overwritecliurl': 'https://cloud.example.com',
    'trusted_proxies': '10.89.0.1 172.16.0.0/12',
}
HOOK = REPO / 'config/woow-before-starting.sh'
HOOK_MOUNT = ('Volume=%h/.config/nextcloud/woow-before-starting.sh:'
              '/docker-entrypoint-hooks.d/before-starting/50-woow-settings.sh:ro')


def run_bash(script, home, **env):
    """Run a bash snippet that sources quadlet-lib and scripts/app.sh as the package scripts do; (code, out)."""
    path = Path(home) / 'driver.sh'
    path.write_text('set -euo pipefail\n'
                    f'REPO={str(REPO)!r}\n'
                    '. "$REPO/scripts/lib/quadlet-lib.sh"\n'
                    '. "$REPO/scripts/app.sh"\n' + script, encoding='utf-8')
    result = subprocess.run(['bash', str(path)], capture_output=True, text=True, timeout=60,
                            env={'HOME': str(home), 'PATH': '/usr/bin:/bin', 'LANG': 'C.UTF-8', **env})
    return result.returncode, result.stdout + result.stderr


class NextcloudSettings(PackageCase):
    def test_values_the_page_refuses(self):
        for key, value, code in [
                ('php_memory_limit', '4G', 'not-an-option'),
                ('php_upload_limit', '512', 'pattern'), ('php_upload_limit', '0M', 'pattern'),
                ('php_upload_limit', '512MB', 'pattern'), ('php_upload_limit', '', 'required'),
                ('default_phone_region', 'TWN', 'too-long'), ('default_phone_region', 'T1', 'pattern'),
                ('default_phone_region', 'T', 'pattern'), ('default_phone_region', 'ÄB', 'pattern'),
                ('default_phone_region', 'ＴＷ', 'pattern'), ('default_phone_region', 'T-', 'pattern'),
                ('office_origin', 'https://cloud.example.com/', 'pattern'),
                ('office_origin', 'https://cloud.example.com/office', 'pattern'),
                ('office_origin', 'ftp://cloud.example.com', 'pattern'), ('office_origin', '', 'required'),
                ('overwriteprotocol', 'HTTPS', 'not-an-option'),
                ('overwritecliurl', 'cloud.example.com', 'url-invalid'),
                ('trusted_proxies', '10.0.0.1, 10.0.0.2', 'pattern'),
                ('trusted_proxies', '10.0.0.1;rm', 'pattern'), ('trusted_proxies', '10.0.0.1  10.0.0.2', 'pattern')]:
            with self.subTest(key=key, value=value):
                data = self.p.apply({'set': {key: value}, 'confirm': [key]})
                self.assertEqual((data['ok'], data['code'], data.get('field')), (False, code, key))
        self.assertEqual(self.p.calls('systemd-run'), [])
        self.assertEqual(self.p.env_file.read_text(encoding='utf-8'), ENV_EXAMPLE.read_text(encoding='utf-8'))

    def test_office_is_confirmed_and_the_configure_action_waits_for_it(self):
        data = self.p.run('get')
        self.assertIs(data['values']['office_enabled'], False)
        action = data['actions'][0]
        self.assertEqual((action['id'], action['available']), ('configure-office', False))
        self.assertIn('線上文件', action['note'])
        self.assertEqual(self.p.run('action', 'configure-office', stdin={'confirm': True})['code'], 'unavailable')
        self.assertEqual(self.p.apply({'set': {'office_enabled': True}})['code'], 'confirm-required')
        self.assertTrue(self.p.apply({'set': {'office_enabled': True}, 'confirm': ['office_enabled']})['ok'])
        self.assertEqual(self.p.env_value('WOOW_OFFICE_ENABLED'), '1')
        self.assertTrue(self.p.run('get')['actions'][0]['available'])
        self.assertEqual(self.p.run('action', 'configure-office', stdin={})['code'], 'confirm-required')
        data = self.p.run('action', 'configure-office', stdin={'confirm': True})
        self.assertEqual((data['ok'], data['started'], data['action']), (True, True, 'configure-office'))
        self.assertEqual(self.p.script_calls()[-1], f'|{self.p.pkg.resolve()}|')
        self.assertEqual(self.p.restarts(), [])
        self.assertEqual(self.p.status()['state'], 'succeeded')

    def test_the_settings_reach_nextcloud_only_through_the_env_file(self):
        app = (REPO / 'quadlet/nextcloud-app.container').read_text(encoding='utf-8')
        self.assertIn('\nEnvironmentFile=%h/.config/nextcloud/nextcloud.env\n', app)
        self.assertIn(f'\n{HOOK_MOUNT}\n', app)
        render_vars = (REPO / 'quadlet/render-vars').read_text(encoding='utf-8').split()
        installer = (REPO / 'scripts/render-args.sh').read_text(encoding='utf-8')
        for field in validated()['fields']:
            for env in field['env']:
                with self.subTest(env):
                    # app_validate_env refuses NC_* keys: they would override config.php unseen.
                    self.assertFalse(env.startswith('NC_'))
                    if field['apply'] == 'runtime':
                        # podman --env-file only, never a rendered Environment= line (allow_chars relies on it)
                        self.assertNotIn(env, render_vars)
                    else:
                        self.assertIn(f'ql_env_get {env} ', installer)

    def test_the_office_url_pattern_is_the_installers(self):
        installer = (REPO / 'scripts/render-args.sh').read_text(encoding='utf-8')
        regex = re.search(r"""ql_assert_match OFFICE_ORIGIN "\$origin" '([^']+)'""", installer).group(1)
        self.assertEqual(fields()['office_origin']['pattern'], regex)

    def test_install_records_the_checkout_and_keeps_office_on(self):
        text = (REPO / 'scripts/install.sh').read_text(encoding='utf-8')
        ensure, record = text.index('ql_env_ensure "$ENV_EXAMPLE"'), text.index('\napp_record_package_dir')
        load, keep = text.index('\nql_env_load "$render_env"'), text.index('\napp_settings_keep_office\n')
        validate = text.index('\napp_validate_env\n')
        self.assertLess(ensure, record)
        self.assertLess(load, keep)
        self.assertLess(keep, validate)

    def test_package_dir_is_written_for_the_settings_page(self):
        home = Path(self.temp.name) / 'owner'
        (home / '.config/nextcloud').mkdir(parents=True, mode=0o700)
        code, out = run_bash('app_record_package_dir\n', home, QL_DRY_RUN='1')
        self.assertEqual(code, 0, out)
        self.assertFalse((home / '.config/nextcloud/package-dir').exists())  # a dry run writes nothing
        code, out = run_bash('app_record_package_dir\n', home)
        self.assertEqual(code, 0, out)
        record = home / '.config/nextcloud/package-dir'
        self.assertEqual(record.read_text(encoding='utf-8'), f'{REPO}\n')
        self.assertEqual(stat.S_IMODE(record.stat().st_mode), 0o600)
        self.assertEqual(sorted(p.name for p in record.parent.iterdir()), ['package-dir'])
        other = Path(self.temp.name) / 'nobody'
        other.mkdir()
        self.assertEqual(run_bash('app_record_package_dir\n', other)[0], 0)  # no env dir yet: nothing to do
        self.assertFalse((other / '.config').exists())

    def test_the_page_cannot_switch_office_off_once_installed(self):
        home = Path(self.temp.name) / 'owner'
        env_file = home / '.config/nextcloud/nextcloud.env'
        env_file.parent.mkdir(parents=True, mode=0o700)
        quadlet = home / '.config/containers/systemd'
        quadlet.mkdir(parents=True)
        script = 'ql_env_load "$ENV_FILE"\napp_settings_keep_office\necho passed\n'

        def run(value, installed, changes):
            env_file.write_text(ENV_EXAMPLE.read_text(encoding='utf-8').replace(
                'WOOW_OFFICE_ENABLED=0', f'WOOW_OFFICE_ENABLED={value}'), encoding='utf-8')
            os.chmod(env_file, 0o600)
            (quadlet / 'nextcloud-office.container').unlink(missing_ok=True)
            if installed:
                (quadlet / 'nextcloud-office.container').write_text('[Container]\n', encoding='utf-8')
            extra = {} if changes is None else {'WOOW_SETTINGS_CHANGES': changes}
            code, out = run_bash(script, home, **extra)
            stored = re.findall(r'(?m)^WOOW_OFFICE_ENABLED=(.*)$', env_file.read_text(encoding='utf-8'))
            return code, out, stored

        code, out, stored = run('0', True, 'php_memory_limit,office_enabled')
        self.assertEqual((code, stored), (1, ['1']), out)
        self.assertIn('cannot be switched off on the settings page', out)
        self.assertEqual(stat.S_IMODE(env_file.stat().st_mode), 0o600)
        # Not from the page, not installed yet, or still on: nothing to put back here (a hand edit
        # still meets app_validate_env's refusal).
        for value, installed, changes in [('0', True, None), ('0', True, 'office_origin'), ('0', False, 'office_enabled'),
                                          ('1', True, 'office_enabled')]:
            with self.subTest(value=value, installed=installed, changes=changes):
                code, out, stored = run(value, installed, changes)
                self.assertEqual((code, stored), (0, [value]), out)
                self.assertIn('passed', out)


class PhoneRegionHook(unittest.TestCase):
    """config/woow-before-starting.sh, run by the image's entrypoint as www-data before Apache starts. A fake php
    stands in for occ; the hook must never make the start fail."""

    FAKE_PHP = r'''#!/bin/sh
printf '%s\n' "$*" >>"$FAKE_LOG"
[ "${FAKE_FAIL:-0}" = 1 ] && exit 1
case $2 in
  config:system:get) [ -f "$FAKE_STORE" ] || exit 1; cat "$FAKE_STORE" ;;
  config:system:set) printf '%s\n' "${4#--value=}" >"$FAKE_STORE" ;;
esac
'''

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)
        (self.dir / 'bin').mkdir()
        (self.dir / 'bin/php').write_text(self.FAKE_PHP, encoding='utf-8')
        os.chmod(self.dir / 'bin/php', 0o755)
        self.log, self.store = self.dir / 'php.log', self.dir / 'store'

    def run_hook(self, region=None, stored=None, fail=False):
        self.log.unlink(missing_ok=True)
        self.store.unlink(missing_ok=True)
        if stored is not None:
            self.store.write_text(stored + '\n', encoding='utf-8')
        env = {'PATH': f'{self.dir / "bin"}:/usr/bin:/bin', 'LANG': 'C.UTF-8', 'FAKE_LOG': str(self.log),
               'FAKE_STORE': str(self.store), 'FAKE_FAIL': '1' if fail else '0'}
        if region is not None:
            env['WOOW_DEFAULT_PHONE_REGION'] = region
        result = subprocess.run(['sh', str(HOOK)], capture_output=True, text=True, env=env, timeout=30)
        calls = self.log.read_text(encoding='utf-8').splitlines() if self.log.exists() else []
        value = self.store.read_text(encoding='utf-8').strip() if self.store.exists() else None
        return result.returncode, result.stdout + result.stderr, calls, value

    def test_sets_the_region_only_when_it_differs(self):
        get = '/var/www/html/occ config:system:get default_phone_region'
        code, out, calls, value = self.run_hook('TW')
        self.assertEqual((code, calls, value), (0, [get, '/var/www/html/occ config:system:set default_phone_region '
                                                         '--value=TW'], 'TW'), out)
        self.assertIn('set to TW', out)
        code, out, calls, value = self.run_hook('TW', stored='TW')
        self.assertEqual((code, calls, value), (0, [get], 'TW'), out)
        code, out, calls, value = self.run_hook('JP', stored='TW')
        self.assertEqual((code, calls[-1], value), (0, '/var/www/html/occ config:system:set default_phone_region '
                                                       '--value=JP', 'JP'), out)

    def test_lower_case_is_written_in_capitals(self):
        # As the PaaS service settings (region_code): tw is TW. The page stores what was typed; this hook writes capitals.
        sets = '/var/www/html/occ config:system:set default_phone_region --value='
        for region, want in (('tw', 'TW'), ('jP', 'JP'), ('Us', 'US')):
            with self.subTest(region=region):
                code, out, calls, value = self.run_hook(region, stored='DE')
                self.assertEqual((code, calls[-1], value), (0, sets + want, want), out)
        code, out, calls, value = self.run_hook('tw', stored='TW')
        self.assertEqual((code, len(calls), value), (0, 1, 'TW'), out)

    def test_the_page_takes_the_paas_region_codes(self):
        field = next(f for f in validated()['fields'] if f['key'] == 'default_phone_region')
        for value in ('TW', 'tw', 'jP', '', ' us '):
            with self.subTest(value=value):
                self.assertEqual(engine.normalize(field, value, reserved=frozenset(), outside=frozenset()),
                                 value.strip())

    def test_empty_or_invalid_values_change_nothing(self):
        for region in (None, '', 'TWN', 'twn', 'T', 't', '1A', 'T W', 'TW;', 'ÄB', 'äb', 'ＴＷ', '$(id)'):
            with self.subTest(region=region):
                code, out, calls, value = self.run_hook(region, stored='US')
                self.assertEqual((code, calls, value), (0, [], 'US'), out)
                if region:
                    self.assertIn('ignored', out)

    def test_never_fails_the_start(self):
        code, out, calls, _ = self.run_hook('TW', fail=True)
        self.assertEqual(code, 0, out)
        self.assertEqual(len(calls), 2)
        self.assertIn('could not set default_phone_region', out)
        text = HOOK.read_text(encoding='utf-8')
        self.assertTrue(text.rstrip().endswith('\nexit 0'))
        self.assertNotRegex(text, r'(?m)^\s*set\s+-[a-z]*e')
        self.assertTrue(os.access(HOOK, os.X_OK))  # the git mode; app_render forces 0755 on the installed copy


if __name__ == '__main__':
    unittest.main()
