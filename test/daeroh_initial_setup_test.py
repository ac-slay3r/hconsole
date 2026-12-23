import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/hermes-mobile-setup.sh'


@unittest.skipUnless(shutil.which('script'), 'util-linux script is needed for PTY tests')
class InitialSetupTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.env_file = self.root / '.env'
        self.env_file.write_text('OTHER=preserve\n')
        self.env_file.chmod(0o600)
        (self.root / 'hermes-gateway.service').write_text('[Service]\nExecStart=/fixture/hermes gateway run\n')
        self.log = self.root / 'commands'
        self.env = {**os.environ, 'PATH': f'{self.root}:{os.environ["PATH"]}',
                    'HOME': str(self.root),
                    'XDG_CONFIG_HOME': str(self.root / 'config'),
                    'HERMES_WEB_DIST': str(self.root / 'web-dist'),
                    'HERMES_HOME': str(self.root), 'COMMAND_LOG': str(self.log),
                    'PYTHONPATH': str(self.root)}
        web_dist = Path(self.env['HERMES_WEB_DIST'])
        web_dist.mkdir()
        (web_dist / 'index.html').write_text('<html>Fixture</html>')
        for setting in ('HERMES_PAIR_HOST', 'HERMES_PAIR_PORT', 'HERMES_DASHBOARD_PORT',
                        'API_SERVER_HOST', 'API_SERVER_PORT', 'API_SERVER_KEY'):
            self.env.pop(setting, None)
        self.command('tailscale', '''case "$*" in
  'ip -4')
    if [ -n "$TAILNET_LATE" ] && [ ! -f "$HERMES_HOME/tailnet-ready" ]; then
      touch "$HERMES_HOME/tailnet-ready"; exit 1
    fi
    echo 100.100.100.100;;
  'serve status --json'|'funnel status --json') if [ -n "$SERVE_STATUS" ]; then echo "$SERVE_STATUS"; else echo '{}'; fi;;
  *) exit 1;;
esac''')
        self.command('systemctl', '''case "$*" in
  '--user daemon-reload')
    printf '%s\\n' "systemctl $*" >> "$COMMAND_LOG"
    if [ "$DASHBOARD_STOP_AFTER" = 'daemon-reload' ]; then kill -KILL "$PPID"; fi
    exit 0;;
  *daeroh-mobile-dashboard.service*)
    fragment="$XDG_CONFIG_HOME/systemd/user/daeroh-mobile-dashboard.service"
    case "$2" in
      show)
        if [ -f "$fragment" ]; then
          state=loaded
          if [ -n "$DASHBOARD_SHADOW_UNIT" ]; then fragment=$DASHBOARD_SHADOW_UNIT; fi
        else state=not-found; fragment=; fi
        if [ -f "$HERMES_HOME/dashboard-running" ]; then pid=424243; else pid=0; fi
        printf 'LoadState=%s\\nFragmentPath=%s\\nMainPID=%s\\nDropInPaths=\\nNeedDaemonReload=no\\n' "$state" "$fragment" "$pid"
        exit 0;;
      start) touch "$HERMES_HOME/dashboard-running";;
      enable) touch "$HERMES_HOME/dashboard-enabled";;
      disable) rm -f "$HERMES_HOME/dashboard-running" "$HERMES_HOME/dashboard-enabled";;
      is-enabled)
        if [ -f "$HERMES_HOME/dashboard-enabled" ]; then echo enabled; exit 0; fi
        echo disabled; exit 1;;
    esac;;
esac
case "$2" in
  is-active) [ ! -f "$HERMES_HOME/gateway-stopped" ]; exit $?;;
  show)
    if [ -f "$HERMES_HOME/gateway-stopped" ]; then pid=0; else pid=424242; fi
    printf 'MainPID=%s\\nDropInPaths=\\nLoadState=loaded\\nNeedDaemonReload=no\\nFragmentPath=%s\\n' "$pid" "$HERMES_HOME/hermes-gateway.service"
    exit 0;;
  show-environment) exit 0;;
esac
printf '%s\\n' "systemctl $*" >> "$COMMAND_LOG"
if [ "$2 $3" = 'restart hermes-gateway.service' ]; then
  if [ -n "$GATEWAY_RESTART_FAIL" ]; then touch "$HERMES_HOME/gateway-stopped"; exit 23; fi
  rm -f "$HERMES_HOME/gateway-stopped"
fi
if [ -n "$DASHBOARD_STOP_AFTER" ] && [ "$DASHBOARD_STOP_AFTER daeroh-mobile-dashboard.service" = "$2 $3" ]; then kill -KILL "$PPID"; fi''')
        self.command('hermes', '''if [ "$*" = 'dashboard --help' ]; then
  if [ -z "$DASHBOARD_FIXTURE" ]; then echo 'legacy dashboard --insecure'; exit 0; fi
  printf '%s\\n' '--skip-build --isolated --no-open --insecure no longer disables authentication'; exit 0
fi
if [ "$1" = dashboard ]; then
  if [ "$*" != 'dashboard --host 100.100.100.100 --port 9119 --no-open --skip-build --isolated' ]; then exit 41; fi
  if [ "$HERMES_DASHBOARD_BASIC_AUTH_USERNAME" != daeroh ] || [ ! -f "$HERMES_WEB_DIST/index.html" ]; then exit 42; fi
  expected=$(cat "$HERMES_HOME/daeroh-mobile-setup/dashboard/credential")
  if [ "$HERMES_DASHBOARD_BASIC_AUTH_PASSWORD" != "$expected" ]; then exit 43; fi
  touch "$HERMES_HOME/launcher-tested"; exit 0
fi
if [ "$2" = get ]; then
  if [ "$4" = gateway.api_server ]; then
    if [ -n "$YAML_API_SERVER" ]; then printf '%s\\n' "$YAML_API_SERVER";
    elif [ -f "$HERMES_HOME/gateway-config.json" ]; then cat "$HERMES_HOME/gateway-config.json";
    else printf '{}\\n'; fi
    exit 0
  fi
  printf 'Config key not set: %s\\n' "$4" >&2; exit 1
fi
printf '%s\\n' "hermes $*" >> "$COMMAND_LOG"
if [ "$2" = set ]; then
  python3 - "$4" "$5" <<'PY'
import json, os, sys
from pathlib import Path
path = Path(os.environ['HERMES_HOME']) / 'gateway-config.json'
block = json.loads(path.read_text()) if path.exists() else {}
key = sys.argv[1].rsplit('.', 1)[-1]
value = sys.argv[2]
block[key] = value if key == 'host' else json.loads(value)
path.write_text(json.dumps(block))
PY
  if [ "gateway.api_server.$GATEWAY_STOP_AFTER" = "$4" ]; then kill -KILL "$PPID"; fi
fi''')
        self.command('ss', '''case "$*" in
  *:9119)
    if [ -f "$HERMES_HOME/dashboard-running" ] || [ -n "$DASHBOARD_LISTENER" ]; then
      printf 'LISTEN 0 128 %s 0.0.0.0:* users:(("hermes",pid=424243,fd=42))\\n' "${DASHBOARD_LISTENER:-100.100.100.100:9119}"
    fi
    exit 0;;
esac
if [ -n "$LISTENER_OVERRIDE" ]; then address=$LISTENER_OVERRIDE
elif [ -f "$COMMAND_LOG" ] && grep -q 'gateway.api_server.enabled true' "$COMMAND_LOG"; then
  if [ -f "$HERMES_HOME/gateway-stopped" ]; then exit 0; fi
  if [ -n "$REQUIRE_RESTART" ] && ! grep -q 'systemctl --user restart' "$COMMAND_LOG"; then exit 0; fi
  address=100.100.100.100:8642
else exit 0; fi
printf 'LISTEN 0 128 %s 0.0.0.0:* users:(("hermes",pid=424242,fd=42))\\n' "$address"''')
        self.command('qrencode', 'wc -c >/dev/null')
        # Exercise real probe parsing against synthetic HTTP responses. No live
        # service or real credentials are read by the fixture.
        (self.root / 'sitecustomize.py').write_text('''
import http.client, io, json, os, socket
from email.message import Message
from pathlib import Path

real_replace = os.replace
def replace(src, dest, *args, **kwargs):
    real_replace(src, dest, *args, **kwargs)
    if Path(dest).name == '.env' and os.getenv('GATEWAY_STOP_AFTER') == 'env':
        os._exit(76)
os.replace = replace

real_unlink = Path.unlink
def unlink(path, *args, **kwargs):
    real_unlink(path, *args, **kwargs)
    if path.name == 'daeroh-mobile-dashboard.service' and os.getenv('DASHBOARD_STOP_AFTER') == 'rollback':
        os._exit(78)
Path.unlink = unlink

real_fsync = os.fsync
def fsync(fd):
    real_fsync(fd)
    checkpoint = os.getenv('DASHBOARD_STOP_AFTER')
    if checkpoint:
        current = Path(os.readlink('/proc/self/fd/%s' % fd))
        if current.is_dir() and (current / checkpoint).exists():
            os._exit(77)
os.fsync = fsync

class DashboardConnection:
    def __init__(self, host, port, timeout):
        assert (host, port) == ('100.100.100.100', 9119)
    def close(self): pass
    def request(self, method, path, data, headers):
        if os.getenv('DASHBOARD_FIXTURE') == 'offline':
            raise ConnectionRefusedError
        marker = Path(os.environ['HERMES_HOME']) / 'dashboard-http-ready'
        if os.getenv('DASHBOARD_FIXTURE') == 'transient' and not marker.exists():
            marker.touch()
            raise ConnectionRefusedError
        expected = (Path(os.environ['HERMES_HOME']) /
                    'daeroh-mobile-setup/dashboard/credential').read_text().strip()
        self.headers = Message()
        valid_cookie = headers.get('Cookie') == 'hermes_session_at=fake-session'
        if path == '/api/sessions':
            self.status = 200 if valid_cookie or os.getenv('DASHBOARD_FIXTURE') == 'open' else 401
        elif path == '/':
            self.status = 200 if valid_cookie else 302
            self.headers['Content-Type' if valid_cookie else 'Location'] = 'text/html' if valid_cookie else '/login'
        else:
            assert (method, path) == ('POST', '/auth/password-login')
            obj = json.loads(data)
            assert (obj['provider'], obj['username']) == ('basic', 'daeroh')
            self.status = 200 if obj['password'] == expected else 401
            if self.status == 200 and os.getenv('DASHBOARD_FIXTURE') != 'no-cookie':
                self.headers['Set-Cookie'] = 'hermes_session_at=fake-session; Path=/; HttpOnly'
    def getresponse(self): return self
    def __enter__(self): return self
    def __exit__(self, *args): pass
http.client.HTTPConnection = DashboardConnection
real_read_bytes = Path.read_bytes
def read_bytes(path):
    if str(path) == '/proc/424242/environ':
        home = os.getenv('SERVICE_HOME_OVERRIDE', os.environ['HERMES_HOME'])
        return b'HOME=/home/test\\0HERMES_HOME=' + os.fsencode(home) + b'\\0'
    if str(path) == '/proc/424242/cmdline':
        return b'hermes\\0gateway\\0run\\0'
    return real_read_bytes(path)
Path.read_bytes = read_bytes
class Connection:
    def __enter__(self): return self
    def __exit__(self, *args): pass
    def settimeout(self, timeout): pass
    def sendall(self, request):
        secret = next(line.split('=', 1)[1] for line in
                      (Path(os.environ['HERMES_HOME']) / '.env').read_text().splitlines()
                      if line.startswith('API_SERVER_KEY='))
        expected_header = b'Authorization: Bearer ' + secret.encode() + b'\\r\\n'
        status = b'200 OK' if expected_header in request and not os.getenv('GATEWAY_BAD_AUTH') else b'401 Unauthorized'
        self.reply = io.BytesIO(b'HTTP/1.1 ' + status + b'\\r\\nContent-Length: 0\\r\\n\\r\\n')
    def recv(self, count): return self.reply.read(count)
def connect(address, timeout):
    if not os.path.isfile(os.environ['COMMAND_LOG']):
        raise ConnectionRefusedError
    with open(os.environ['COMMAND_LOG']) as log:
        commands = log.read()
    if 'gateway.api_server.enabled true' not in commands:
        raise ConnectionRefusedError
    if os.getenv('REQUIRE_RESTART') and 'systemctl --user restart' not in commands:
        raise ConnectionRefusedError
    assert address == ('100.100.100.100', 8642), address
    return Connection()
socket.create_connection = connect
''')

    def command(self, name, body):
        path = self.root / name
        path.write_text('#!/bin/sh\n' + body + '\n')
        path.chmod(0o700)

    def invoke(self, args, answer=None, script=SCRIPT):
        command = ['sh', str(script), *args]
        if answer is not None:
            import shlex
            command = ['script', '-qec', shlex.join(command), '/dev/null']
        return subprocess.run(command, env=self.env, input=answer or '',
                              capture_output=True, text=True, timeout=15)

    def test_decline_provides_steps_without_changing_host(self):
        result = self.invoke(['--setup'], 'no\n')
        self.assertIn('1.', result.stdout)
        self.assertIn('API_SERVER_KEY', result.stdout)
        self.assertIn('hconsole', result.stdout)
        self.assertFalse(self.log.exists())
        self.assertEqual(self.env_file.read_text(), 'OTHER=preserve\n')

    def test_approval_configures_and_verifies_tailnet_pairing(self):
        result = self.invoke(['--setup'], 'yes\n')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('Gateway authentication verified', result.stdout)
        self.assertIn('gateway.api_server.host 100.100.100.100', self.log.read_text())
        self.assertIn('gateway.api_server.enabled true', self.log.read_text())
        lines = self.env_file.read_text().splitlines()
        self.assertEqual(lines[0], 'OTHER=preserve')
        secret = lines[1].split('=', 1)[1]
        self.assertRegex(secret, r'^[0-9a-f]{64}$')
        self.assertEqual(self.env_file.stat().st_mode & 0o777, 0o600)
        for text in (result.stdout, result.stderr, self.log.read_text()):
            self.assertNotIn(secret, text)

    def test_qr_failure_does_not_suppress_explicit_private_link(self):
        self.command('qrencode', 'exit 17')
        for script, args in ((SCRIPT, ['--setup', '--show-link']),
                             (SCRIPT.with_name('hermes-pair.sh'), ['--show-link'])):
            with self.subTest(script=script):
                result = self.invoke(args, 'yes\n', script=script)
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertIn('hermes://pair?', result.stdout)
                self.assertIn('QR renderer failed', result.stdout)

    def test_noninteractive_setup_never_mutates(self):
        result = self.invoke(['--setup'])
        self.assertIn('API_SERVER_KEY', result.stderr)
        self.assertFalse(self.log.exists())
        self.assertEqual(self.env_file.read_text(), 'OTHER=preserve\n')

    def test_serve_or_funnel_mapping_prevents_automatic_setup(self):
        self.env['SERVE_STATUS'] = '{"AllowFunnel":{"fixture:443":true}}'
        result = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Serve/Funnel', result.stdout)
        self.assertNotIn('hermes://pair?', result.stdout)
        self.assertFalse(self.log.exists())

    def test_null_tailscale_configuration_is_empty(self):
        self.env['SERVE_STATUS'] = 'null'
        result = self.invoke(['--setup'], 'yes\n')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('Gateway authentication verified', result.stdout)

    def test_explicit_guide_is_read_only(self):
        result = self.invoke(['--guide'])
        self.assertEqual(result.returncode, 0)
        self.assertIn('API_SERVER_KEY', result.stderr)
        self.assertFalse(self.log.exists())


    def test_existing_key_is_preserved_when_restart_is_needed(self):
        original = 'OTHER=preserve\nAPI_SERVER_KEY=synthetic-existing-key\n'
        self.env_file.write_text(original)
        self.env['REQUIRE_RESTART'] = '1'
        result = self.invoke(['--setup'], 'yes\n')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.env_file.read_text(), original)
        self.assertIn('systemctl --user restart hermes-gateway.service', self.log.read_text())
        self.assertNotIn('synthetic-existing-key', result.stdout + result.stderr)

    def test_setup_refuses_concurrent_mutation(self):
        import fcntl
        fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.invoke(['--setup', '--show-link'], 'yes\n')
        finally:
            os.close(fd)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn('another automatic setup', result.stdout)
        self.assertNotIn('hermes://pair?', result.stdout)
        self.assertFalse(self.log.exists())

    def test_gateway_retries_after_auth_failure_without_rotating_key(self):
        self.env['GATEWAY_BAD_AUTH'] = '1'
        failed = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertNotEqual(failed.returncode, 0, failed.stdout)
        self.assertNotIn('hermes://pair?', failed.stdout)
        self.assertIn('rerun --setup', failed.stdout)
        original = self.env_file.read_bytes()
        del self.env['GATEWAY_BAD_AUTH']
        self.env['REQUIRE_RESTART'] = '1'
        retry = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertEqual(retry.returncode, 0, retry.stdout)
        self.assertIn('hermes://pair?', retry.stdout)
        self.assertIn('systemctl --user restart', self.log.read_text())
        self.assertEqual(self.env_file.read_bytes(), original)
        self.assertEqual(self.log.read_text().count('gateway.api_server.enabled true'), 1)

    def test_process_death_after_each_gateway_write_can_resume(self):
        pending = self.root / 'daeroh-mobile-setup/gateway-pending-v1.json'
        config = self.root / 'gateway-config.json'
        for checkpoint in ('host', 'port', 'env', 'enabled'):
            with self.subTest(checkpoint=checkpoint):
                self.log.unlink(missing_ok=True)
                config.unlink(missing_ok=True)
                self.env_file.write_text('OTHER=preserve\n')
                self.env['GATEWAY_STOP_AFTER'] = checkpoint
                failed = self.invoke(['--setup', '--show-link'], 'yes\n')
                self.assertNotEqual(failed.returncode, 0, failed.stdout)
                self.assertNotIn('hermes://pair?', failed.stdout)
                self.assertEqual(pending.stat().st_mode & 0o777, 0o600)
                previous_env = self.env_file.read_bytes()
                del self.env['GATEWAY_STOP_AFTER']
                retry = self.invoke(['--setup', '--show-link'], 'yes\n')
                self.assertEqual(retry.returncode, 0, retry.stdout)
                self.assertIn('hermes://pair?', retry.stdout)
                self.assertFalse(pending.exists())
                for field in ('host', 'port', 'enabled'):
                    self.assertEqual(self.log.read_text().count(f'gateway.api_server.{field} '), 1)
                if b'API_SERVER_KEY=' in previous_env:
                    self.assertEqual(self.env_file.read_bytes(), previous_env)

    def test_failed_gateway_restart_can_be_retried_while_unit_is_inactive(self):
        self.env.update(REQUIRE_RESTART='1', GATEWAY_RESTART_FAIL='1')
        failed = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertNotEqual(failed.returncode, 0, failed.stdout)
        self.assertNotIn('hermes://pair?', failed.stdout)
        self.assertTrue((self.root / 'gateway-stopped').exists())
        key = self.env_file.read_bytes()
        del self.env['GATEWAY_RESTART_FAIL']
        retry = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertEqual(retry.returncode, 0, retry.stdout)
        self.assertIn('hermes://pair?', retry.stdout)
        self.assertEqual(self.env_file.read_bytes(), key)

    def test_gateway_recovery_refuses_foreign_changes(self):
        self.env['GATEWAY_STOP_AFTER'] = 'host'
        failed = self.invoke(['--setup'], 'yes\n')
        self.assertNotEqual(failed.returncode, 0, failed.stdout)
        del self.env['GATEWAY_STOP_AFTER']
        config = self.root / 'gateway-config.json'
        config.write_text('{"host":"100.100.100.100","port":9001}')
        previous_log = self.log.read_bytes()
        retry = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('no unowned changes', retry.stdout)
        self.assertNotIn('hermes://pair?', retry.stdout)
        self.assertEqual(self.log.read_bytes(), previous_log)
        self.assertIn('9001', config.read_text())

    def test_conflicting_bind_override_is_not_changed(self):
        original = 'API_SERVER_HOST=0.0.0.0\n'
        self.env_file.write_text(original)
        result = self.invoke(['--setup'], 'yes\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('API overrides manually', result.stdout)
        self.assertFalse(self.log.exists())
        self.assertEqual(self.env_file.read_text(), original)

    def test_healthy_gateway_still_requires_explicit_approval_for_addons(self):
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        original = 'gateway.api_server.enabled true\n'
        self.log.write_text(original)
        result = self.invoke(['--setup'], 'no\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Type yes', result.stdout)
        self.assertNotIn('hermes://pair?', result.stdout)
        self.assertEqual(self.log.read_text(), original)


    def test_dashboard_authentication_adds_private_pairing_fields(self):
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        self.log.write_text('gateway.api_server.enabled true\n')
        self.env['DASHBOARD_FIXTURE'] = 'ok'
        result = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('dashboard=http%3A%2F%2F100.100.100.100%3A9119', result.stdout)
        self.assertIn('label=hconsole', result.stdout)
        self.assertIn('dashboard_user=daeroh', result.stdout)
        self.assertIn('dashboard_password=', result.stdout)
        self.assertIn('Dashboard: authentication verified', result.stdout)
        self.assertNotIn('bridge_token=', result.stdout)

    def test_dashboard_retries_transient_http_before_pairing(self):
        self.env['DASHBOARD_FIXTURE'] = 'transient'
        result = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('Dashboard: authentication verified', result.stdout)
        self.assertIn('dashboard_password=', result.stdout)
        self.assertNotIn('disable --now', self.log.read_text())

    def test_late_tailnet_address_is_retried_before_mutation(self):
        self.env['TAILNET_LATE'] = '1'
        result = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('hermes://pair?', result.stdout)

    def test_dashboard_recovers_files_and_systemd_transitions(self):
        root = self.root / 'daeroh-mobile-setup'
        directory = root / 'dashboard'
        unit = Path(self.env['XDG_CONFIG_HOME']) / 'systemd/user/daeroh-mobile-dashboard.service'
        self.env['DASHBOARD_FIXTURE'] = 'ok'
        for checkpoint in ('dashboard-state-v1.json', 'credential', 'signing-key', 'launch.py',
                           unit.name, 'daemon-reload', 'start', 'enable'):
            with self.subTest(checkpoint=checkpoint):
                if root.exists():
                    shutil.rmtree(root)
                unit.unlink(missing_ok=True)
                (self.root / 'dashboard-running').unlink(missing_ok=True)
                (self.root / 'dashboard-enabled').unlink(missing_ok=True)
                self.env['DASHBOARD_STOP_AFTER'] = checkpoint
                interrupted = self.invoke(['--setup', '--show-link'], 'yes\n')
                self.assertIn('hermes://pair?', interrupted.stdout)
                self.assertNotIn('dashboard_password=', interrupted.stdout)
                previous = {file.name: file.read_bytes() for file in directory.glob('*') if file.is_file()}
                del self.env['DASHBOARD_STOP_AFTER']
                retry = self.invoke(['--setup', '--show-link'], 'yes\n')
                self.assertIn('dashboard_password=', retry.stdout)
                for name, data in previous.items():
                    self.assertEqual((directory / name).read_bytes(), data)

    def test_dashboard_readiness_exhaustion_keeps_verified_gateway_only(self):
        self.env['DASHBOARD_FIXTURE'] = 'offline'
        result = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('Dashboard readiness deadline expired', result.stdout)
        self.assertIn('hermes://pair?', result.stdout)
        self.assertNotIn('dashboard_password=', result.stdout)
        password = (self.root / 'daeroh-mobile-setup/dashboard/credential').read_bytes()
        self.env['DASHBOARD_FIXTURE'] = 'ok'
        retry = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('dashboard_password=' + password.decode().strip(), retry.stdout)

    def test_interrupted_dashboard_rollback_finishes_without_pairing_failed_credentials(self):
        self.env.update(DASHBOARD_FIXTURE='open', DASHBOARD_STOP_AFTER='rollback')
        failed = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('hermes://pair?', failed.stdout)
        self.assertNotIn('dashboard_password=', failed.stdout)
        self.env['DASHBOARD_FIXTURE'] = 'ok'
        del self.env['DASHBOARD_STOP_AFTER']
        resumed = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('completed the interrupted Dashboard rollback', resumed.stdout)
        self.assertNotIn('dashboard_password=', resumed.stdout)
        self.assertFalse((self.root / 'daeroh-mobile-setup/dashboard').exists())
        retried = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('dashboard_password=', retried.stdout)

    def test_repair_after_payload_change_does_not_replace_owned_launcher_or_password(self):
        self.env['DASHBOARD_FIXTURE'] = 'ok'
        provisioned = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('dashboard_password=', provisioned.stdout)
        directory = self.root / 'daeroh-mobile-setup/dashboard'
        launcher = directory / 'launch.py'
        original = launcher.read_bytes()
        updated = self.root / 'updated'
        updated.mkdir()
        wrapper = updated / SCRIPT.name
        shutil.copyfile(SCRIPT, wrapper)
        (updated / 'hermes-mobile-services.py').write_bytes(original + b'\n# another bundle build\n')
        password = (directory / 'credential').read_bytes()
        retry = self.invoke(['--setup', '--show-link'], 'yes\n', script=wrapper)
        self.assertIn('dashboard_password=', retry.stdout)
        self.assertEqual((directory / 'credential').read_bytes(), password)
        self.assertEqual(launcher.read_bytes(), original)

    def test_dashboard_failures_offer_gateway_only_link(self):
        for state, reason in (
                ('', 'does not advertise a fail-closed Dashboard'),
                ('open', 'did not reject an unauthenticated API request'),
                ('no-cookie', 'session cookies did not authenticate')):
            with self.subTest(state=state):
                self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
                self.log.write_text('gateway.api_server.enabled true\n')
                self.env['DASHBOARD_FIXTURE'] = state
                result = self.invoke(['--setup', '--show-link'], 'yes\n')
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertIn(reason, result.stdout)
                self.assertIn('hermes://pair?', result.stdout)
                self.assertNotIn('dashboard=', result.stdout)
                self.assertNotIn('dashboard_password=', result.stdout)
                self.assertFalse((self.root / 'dashboard-running').exists())
                self.assertFalse((self.root / 'daeroh-mobile-setup/dashboard/credential').exists())
                if state:
                    self.assertIn('disable --now daeroh-mobile-dashboard.service', self.log.read_text())
                else:
                    self.assertNotIn('systemctl --user start', self.log.read_text())

    def test_unit_shadowing_does_not_stop_or_disable_another_unit(self):
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        self.log.write_text('gateway.api_server.enabled true\n')
        self.env.update(DASHBOARD_FIXTURE='ok', DASHBOARD_SHADOW_UNIT='/fixture/unrelated.service')
        result = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('systemd did not load the expected unmodified user unit', result.stdout)
        self.assertNotIn(' start ', self.log.read_text())
        self.assertNotIn(' disable ', self.log.read_text())
        self.assertNotIn(' stop ', self.log.read_text())
        self.assertFalse((self.root / 'daeroh-mobile-setup/dashboard/credential').exists())

    def test_existing_dashboard_port_is_not_adopted_or_overwritten(self):
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        self.log.write_text('gateway.api_server.enabled true\n')
        self.env.update(DASHBOARD_FIXTURE='ok', DASHBOARD_LISTENER='0.0.0.0:9119')
        result = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('port or unit name already in use', result.stdout)
        self.assertNotIn('dashboard_password=', result.stdout)
        self.assertNotIn('systemctl --user start', self.log.read_text())
        self.assertFalse((self.root / 'daeroh-mobile-setup').exists())

    def test_missing_prebuilt_ui_does_not_start_a_recovery_build(self):
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        self.log.write_text('gateway.api_server.enabled true\n')
        self.env['DASHBOARD_FIXTURE'] = 'ok'
        (Path(self.env['HERMES_WEB_DIST']) / 'index.html').unlink()
        result = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertIn('prebuilt Dashboard assets', result.stdout)
        self.assertNotIn('dashboard_password=', result.stdout)
        self.assertNotIn('systemctl --user start', self.log.read_text())

    def test_managed_launcher_rechecks_tailnet_before_starting_hermes(self):
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        self.log.write_text('gateway.api_server.enabled true\n')
        self.env['DASHBOARD_FIXTURE'] = 'ok'
        self.assertEqual(self.invoke(['--setup'], 'yes\n').returncode, 0)
        launcher = self.root / 'daeroh-mobile-setup/dashboard/launch.py'
        command = [sys.executable, '-I', str(launcher), 'launch', str(self.root),
                   '100.100.100.100', '9119', str(self.root / 'tailscale'), str(self.root / 'hermes'),
                   self.env['HERMES_WEB_DIST']]
        safe = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(safe.returncode, 0, safe.stderr)
        marker = self.root / 'launcher-tested'
        self.assertTrue(marker.exists())
        marker.unlink()
        self.env['SERVE_STATUS'] = '{"AllowFunnel":{"fixture:443":true}}'
        blocked = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertNotEqual(blocked.returncode, 0)
        self.assertIn('Tailscale Serve/Funnel', blocked.stderr)
        self.assertFalse(marker.exists())

    def test_generated_setup_provisions_without_adjacent_companion(self):
        generated = (SCRIPT.parents[1] / 'lib/core/services/server_setup_payload.g.dart').read_text()
        source = re.search("const setupPayload = r'''\\n(.*?)''';", generated, flags=re.S).group(1)
        bundled = self.root / 'bundled-setup.sh'
        bundled.write_text(source)
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        self.log.write_text('gateway.api_server.enabled true\n')
        self.env['DASHBOARD_FIXTURE'] = 'ok'
        result = self.invoke(['--setup', '--show-link'], 'yes\n', script=bundled)
        self.assertIn('Dashboard: authentication verified', result.stdout)
        self.assertNotIn('bridge_token=', result.stdout)
        launcher = self.root / 'daeroh-mobile-setup/dashboard/launch.py'
        self.assertEqual(launcher.read_bytes(), SCRIPT.with_name('hermes-mobile-services.py').read_bytes())

    def test_wildcard_listener_is_not_used_for_pairing(self):
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        self.log.write_text('gateway.api_server.enabled true\n')
        self.env['LISTENER_OVERRIDE'] = '0.0.0.0:8642'
        result = self.invoke(['--setup', '--show-link'], 'yes\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('hermes://pair?', result.stdout)
        self.assertNotIn('config set', self.log.read_text())

    def test_different_gateway_home_is_not_modified(self):
        self.env['SERVICE_HOME_OVERRIDE'] = str(self.root / 'other')
        result = self.invoke(['--setup'], 'yes\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.log.exists())

    def test_yaml_key_is_not_shadowed_by_generated_key(self):
        self.env['YAML_API_SERVER'] = '{"extra":{"key":"synthetic-yaml-key"}}'
        result = self.invoke(['--setup'], 'yes\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.log.exists())
        self.assertEqual(self.env_file.read_text(), 'OTHER=preserve\n')

    def test_non_private_existing_env_is_not_automated(self):
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        self.env_file.chmod(0o644)
        result = self.invoke(['--setup'], 'yes\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.log.exists())


if __name__ == '__main__':
    unittest.main()
