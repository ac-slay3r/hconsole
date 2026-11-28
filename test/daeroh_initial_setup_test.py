import os
from pathlib import Path
import shutil
import subprocess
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
        self.log = self.root / 'commands'
        self.env = {**os.environ, 'PATH': f'{self.root}:{os.environ["PATH"]}',
                    'HERMES_HOME': str(self.root), 'COMMAND_LOG': str(self.log),
                    'PYTHONPATH': str(self.root)}
        for setting in ('HERMES_PAIR_HOST', 'HERMES_PAIR_PORT', 'HERMES_DASHBOARD_PORT',
                        'API_SERVER_HOST', 'API_SERVER_PORT', 'API_SERVER_KEY'):
            self.env.pop(setting, None)
        self.command('tailscale', 'echo 100.100.100.100')
        self.command('systemctl', '''case "$2" in
  is-active) exit 0;;
  show) printf 'MainPID=424242\\nDropInPaths=\\n'; exit 0;;
  show-environment) exit 0;;
esac
printf '%s\\n' "systemctl $*" >> "$COMMAND_LOG"''')
        self.command('hermes', '''if [ "$2" = get ]; then
  if [ "$4" = gateway.api_server ]; then
    if [ -n "$YAML_API_SERVER" ]; then printf '%s\\n' "$YAML_API_SERVER";
    elif [ -f "$COMMAND_LOG" ]; then printf '%s\\n' '{"host":"100.100.100.100","port":8642}';
    else printf '{}\\n'; fi
    exit 0
  fi
  printf 'Config key not set: %s\\n' "$4" >&2; exit 1
fi
printf '%s\\n' "hermes $*" >> "$COMMAND_LOG"''')
        self.command('ss', '''if [ -n "$LISTENER_OVERRIDE" ]; then address=$LISTENER_OVERRIDE
elif [ -f "$COMMAND_LOG" ] && grep -q 'gateway.api_server.enabled true' "$COMMAND_LOG"; then
  if [ -n "$REQUIRE_RESTART" ] && ! grep -q 'systemctl --user restart' "$COMMAND_LOG"; then exit 0; fi
  address=100.100.100.100:8642
else exit 0; fi
printf 'LISTEN 0 128 %s 0.0.0.0:* users:(("hermes",pid=424242,fd=42))\\n' "$address"''')
        self.command('qrencode', 'wc -c >/dev/null')
        # Exercise real probe parsing against synthetic HTTP responses. No live
        # service or real credentials are read by the fixture.
        (self.root / 'sitecustomize.py').write_text('''
import io, os, socket
from pathlib import Path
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
        status = b'200 OK' if expected_header in request else b'401 Unauthorized'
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

    def invoke(self, args, answer=None):
        command = ['sh', str(SCRIPT), *args]
        if answer is not None:
            import shlex
            command = ['script', '-qec', shlex.join(command), '/dev/null']
        return subprocess.run(command, env=self.env, input=answer or '',
                              capture_output=True, text=True, timeout=15)

    def test_decline_provides_steps_without_changing_host(self):
        result = self.invoke(['--setup'], 'no\n')
        self.assertIn('1.', result.stdout)
        self.assertIn('API_SERVER_KEY', result.stdout)
        self.assertIn('Daeroh', result.stdout)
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

    def test_noninteractive_setup_never_mutates(self):
        result = self.invoke(['--setup'])
        self.assertIn('API_SERVER_KEY', result.stderr)
        self.assertFalse(self.log.exists())
        self.assertEqual(self.env_file.read_text(), 'OTHER=preserve\n')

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

    def test_conflicting_bind_override_is_not_changed(self):
        original = 'API_SERVER_HOST=0.0.0.0\n'
        self.env_file.write_text(original)
        result = self.invoke(['--setup'], 'yes\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('API overrides manually', result.stdout)
        self.assertFalse(self.log.exists())
        self.assertEqual(self.env_file.read_text(), original)

    def test_healthy_gateway_needs_no_approval_or_reconfiguration(self):
        self.env_file.write_text('API_SERVER_KEY=synthetic-existing-key\n')
        original = 'gateway.api_server.enabled true\n'
        self.log.write_text(original)
        result = self.invoke(['--setup'], 'no\n')
        self.assertEqual(result.returncode, 0)
        self.assertNotIn('Type yes', result.stdout)
        self.assertEqual(self.log.read_text(), original)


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
