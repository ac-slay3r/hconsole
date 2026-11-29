#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Provision and verify separate, owner-managed Daeroh systemd user services."""

import ctypes
import fcntl
import hashlib
import http.client
import ipaddress
import json
import os
import re
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from http.cookies import CookieError, SimpleCookie
from pathlib import Path
from urllib.parse import parse_qsl, urlencode, urlsplit


class SetupError(Exception):
    pass


class DashboardAuthError(SetupError):
    pass


def run(*args, timeout: float = 15):
    return subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True,
                          text=True, timeout=timeout)


def checked(*args, timeout: float = 15):
    result = run(*args, timeout=timeout)
    result.check_returncode()
    return result.stdout


def userctl(*args):
    return checked('systemctl', '--user', *args)


def secret(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                info.st_nlink != 1 or info.st_mode & 0o077):
            raise SetupError('managed credential is not an owner-only file')
        token = stream.read(130).decode('ascii').strip()
    if not re.fullmatch(r'[0-9a-f]{64}', token):
        raise SetupError('managed credential is malformed')
    return token


def private_dir(path):
    if path.resolve() != path:
        raise SetupError('managed directory is a symlink')
    try:
        path.mkdir(mode=0o700)
    except FileExistsError:
        pass
    else:
        sync_directory(path.parent)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise SetupError('managed directory is not owner-only')


def private_bytes(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                info.st_nlink != 1 or info.st_mode & 0o077):
            raise SetupError('managed file is not owner-only')
        return stream.read()


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def require_setup_lock():
    # The shell holds this same open file description until both services have
    # been reconciled. Direct companion invocation must not bypass the lock.
    try:
        descriptor = os.fstat(9)
        home = Path.home().stat()
        if (descriptor.st_dev, descriptor.st_ino) != (home.st_dev, home.st_ino):
            raise ValueError()
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except (OSError, ValueError):
        raise SetupError('Automatic setup lock is not held; run the setup wrapper.') from None


def install_file(source, path):
    # Publish atomically without replacing a foreign file or leaving the final
    # inode with two links if the installer dies immediately after publication.
    rename = ctypes.CDLL(None, use_errno=True).renameat2
    if rename(-100, os.fsencode(source), -100, os.fsencode(path), 1) != 0:  # AT_FDCWD, RENAME_NOREPLACE
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def atomic_file(path, data, previous=None):
    fd, name = tempfile.mkstemp(prefix='.daeroh-write-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        if previous is None:
            install_file(name, path)
        else:
            if private_bytes(path) != previous:
                raise SetupError('a file changed during automatic setup; no overwrite attempted')
            os.replace(name, path)
        if os.path.lexists(name):
            os.unlink(name)
        sync_directory(path.parent)
    finally:
        if os.path.lexists(name):
            os.unlink(name)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def encoded(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':')).encode()


def gateway_block(env):
    key = 'gateway.api_server'
    result = subprocess.run(['hermes', 'config', 'get', '--json', key], env=env,
                            capture_output=True, text=True, timeout=8)
    if result.returncode == 1 and result.stderr.strip() == f'Config key not set: {key}':
        return {}
    result.check_returncode()
    block = json.loads(result.stdout)
    if not isinstance(block, dict):
        raise SetupError('unexpected Gateway config structure')
    return block


def gateway_env(data, host, port):
    entries = {}
    for line in data.decode().splitlines():
        match = re.fullmatch(r'[ \t]*(?:export[ \t]+)?(API_SERVER_KEY|API_SERVER_HOST|API_SERVER_PORT)[ \t]*=[ \t]*(.*?)[ \t]*', line)
        if not match:
            continue
        name, value = match.groups()
        if name in entries or not value:
            raise ValueError()
        if value[0] in "\"'" or value[-1] in "\"'":
            if len(value) < 3 or value[0] not in "\"'" or value[-1] != value[0]:
                raise ValueError()
            value = value[1:-1]
        entries[name] = value
    for name, expected in (('API_SERVER_HOST', host), ('API_SERVER_PORT', str(port))):
        if entries.get(name, expected) != expected or os.environ.get(name, expected) != expected:
            raise ValueError()
    if 'API_SERVER_KEY' in os.environ and os.environ['API_SERVER_KEY'] != entries.get('API_SERVER_KEY'):
        raise ValueError()
    return entries


def gateway_transaction(action, home, host, port, unit_id):
    home = Path(home).resolve()
    port = int(port)
    root = home / 'daeroh-mobile-setup'
    journal = root / 'gateway-pending-v1.json'
    envfile = home / '.env'
    env = {**os.environ, 'HERMES_HOME': str(home)}
    steps = [('host', host), ('port', port), (None, None), ('enabled', True)]

    def snapshot():
        data = private_bytes(envfile)
        try:
            entries = gateway_env(data, host, port)
        except ValueError:
            raise SetupError('Cannot safely prepare Hermes .env; check duplicate or malformed keys and API overrides manually.') from None
        return digest(encoded(gateway_block(env))), data, entries

    config, data, entries = snapshot()
    private_dir(root)
    if os.path.lexists(journal):
        previous = private_bytes(journal)
        record = json.loads(previous)
    else:
        if action != 'prepare':
            raise SetupError('missing Gateway recovery record')
        block = gateway_block(env)
        if digest(encoded(block)) != config:
            raise SetupError('Gateway config changed during preflight')
        prefixes = [config]
        for key, value in steps:
            if key is not None:
                block[key] = value
            prefixes.append(digest(encoded(block)))
        record = dict(version=1, host=host, port=port, unit=unit_id, config=prefixes,
                      stage=0, env_before=digest(data), env_after=None)
        previous = encoded(record)
        atomic_file(journal, previous)
    if record['version'] != 1 or (record['host'], record['port']) != (host, port):
        raise SetupError('pending Gateway setup targets another address or port; no changes made')
    if record['unit'] != unit_id:
        raise SetupError('the Gateway systemd unit differs from the pending operation; no changes made')
    prefixes, stage = record['config'], record['stage']
    if (not isinstance(prefixes, list) or len(prefixes) != 5 or
            not isinstance(stage, int) or not 0 <= stage <= 4):
        raise SetupError('invalid Gateway recovery record')

    def save(**fields):
        nonlocal previous
        record.update(fields)
        current = encoded(record)
        atomic_file(journal, current, previous)
        previous = current

    def check(index):
        config, data, entries = snapshot()
        env_hash = digest(data)
        if (config not in prefixes[index:index + 2] or
                (index <= 2 and env_hash != record['env_before'] and
                 not (index == 2 and env_hash == record['env_after'])) or
                (index > 2 and env_hash != record['env_after'])):
            raise SetupError('Gateway files differ from the pending operation; no unowned changes will be overwritten')
        return config, data, entries

    if action == 'commit':
        if stage != len(steps):
            raise SetupError('Gateway changes are not complete')
        check(stage)
        journal.unlink()
        sync_directory(root)
        return

    for index in range(stage, len(steps)):
        config, data, entries = check(index)
        key, value = steps[index]
        if key is None:
            if digest(data) != record['env_after']:
                updated = data
                if 'API_SERVER_KEY' not in entries:
                    updated += (b'\n' if data and not data.endswith(b'\n') else b'')
                    updated += b'API_SERVER_KEY=' + secrets.token_hex(32).encode() + b'\n'
                # Record only fingerprints. A key is reusable after the rename;
                # before it, a key was never published and may be regenerated.
                save(env_after=digest(updated))
                if updated != data:
                    atomic_file(envfile, updated, data)
        elif config != prefixes[index + 1]:
            text = str(value).lower() if isinstance(value, bool) else str(value)
            subprocess.run(['hermes', 'config', 'set', '--force', f'gateway.api_server.{key}', text],
                           env=env, capture_output=True, timeout=8, check=True)
        actual, now, _ = check(index)
        if actual != prefixes[index + 1] or (index == 2 and digest(now) != record['env_after']):
            raise SetupError('Gateway write could not be verified')
        save(stage=index + 1)
    check(len(steps))


def verify_tailnet(tailscale, host):
    if (ipaddress.IPv4Address(host) not in ipaddress.IPv4Network('100.64.0.0/10') or
            checked(tailscale, 'ip', '-4', timeout=5).splitlines() != [host]):
        raise SetupError('the configured address is no longer the local Tailscale IPv4')
    for feature in ('serve', 'funnel'):
        if json.loads(checked(tailscale, feature, 'status', '--json', timeout=5)) not in (None, {}):
            raise SetupError('active Tailscale Serve/Funnel mapping; refusing to start')


def unit_properties(unit, timeout: float = 15):
    output = checked('systemctl', '--user', 'show', unit, '-p', 'LoadState', '-p', 'FragmentPath',
                     '-p', 'MainPID', '-p', 'DropInPaths', '-p', 'NeedDaemonReload', timeout=timeout)
    return dict(line.split('=', 1) for line in output.splitlines() if '=' in line)


def require_owned_unit(properties, unitfile):
    if (properties.get('LoadState') != 'loaded' or
            properties.get('FragmentPath') != str(unitfile) or
            properties.get('DropInPaths') != '' or properties.get('NeedDaemonReload') != 'no'):
        raise SetupError('systemd did not load the expected unmodified user unit')


def listeners(port, timeout: float = 15):
    return checked('ss', '-H', '-ltnp', f'sport = :{port}', timeout=timeout).splitlines()


def listening(pid, host, port, timeout: float = 15):
    rows = listeners(port, timeout)
    if not rows:
        return False
    fields = rows[0].split(maxsplit=5)
    if (len(rows) != 1 or pid < 2 or len(fields) != 6 or fields[3] != f'{host}:{port}' or
            set(re.findall(r'\bpid=(\d+)\b', fields[5])) != {str(pid)}):
        raise SetupError('port already in use or not bound solely to the expected address and unit')
    return True


def request(host, port, path, *, headers=None, data=None):
    conn = http.client.HTTPConnection(host, port, timeout=2)
    try:
        conn.request('POST' if data is not None else 'GET', path, data, headers or {})
        with conn.getresponse() as response:
            return response.status, response.headers
    finally:
        conn.close()


def dashboard_args(hermes, host, port):
    return [hermes, 'dashboard', '--host', host, '--port', str(port), '--no-open',
            '--skip-build', '--isolated']


def dashboard_supported(hermes):
    if not hermes or not Path(hermes).is_absolute():
        return False
    result = run(hermes, 'dashboard', '--help', timeout=8)
    help_text = ' '.join(result.stdout.lower().split())
    return (result.returncode == 0 and 'no longer disables authentication' in help_text and
            all(flag in help_text for flag in ('--isolated', '--skip-build', '--no-open')))


DASHBOARD_USER = 'daeroh'


def verify_dashboard(host, port, password):
    protected = '/api/sessions'
    if request(host, port, protected)[0] not in (401, 403):
        raise DashboardAuthError('Dashboard did not reject an unauthenticated API request')
    status, headers = request(host, port, '/')
    if status not in (302, 303, 307, 308) or not headers.get('Location', '').startswith(('/login', '/auth/login')):
        raise DashboardAuthError('Dashboard did not redirect unauthenticated visitors to sign in')

    def login(value):
        return request(host, port, '/auth/password-login', headers={'Content-Type': 'application/json'},
                       data=json.dumps({'provider': 'basic', 'username': DASHBOARD_USER,
                                        'password': value}).encode())

    if login('invalid-daeroh-setup-password')[0] not in (401, 403):
        raise DashboardAuthError('Dashboard did not reject an invalid password')
    status, headers = login(password)
    if status != 200:
        raise DashboardAuthError('native Dashboard sign-in unavailable or managed password was rejected')
    cookies = SimpleCookie()
    for raw in headers.get_all('Set-Cookie', []):
        cookies.load(raw)
    session_parts = {'hermes_session_at', 'hermes_session_rt', 'hermes_session_provider'}
    cookie = '; '.join(f'{name}={value.coded_value}' for name, value in cookies.items()
                       if name.removeprefix('__Host-').removeprefix('__Secure-') in session_parts)
    if not cookie or request(host, port, protected, headers={'Cookie': cookie})[0] != 200:
        raise DashboardAuthError('Dashboard session cookies did not authenticate an API request')
    status, headers = request(host, port, '/', headers={'Cookie': cookie})
    if status != 200 or not headers.get('Content-Type', '').startswith('text/html'):
        raise DashboardAuthError('authenticated Dashboard web UI is not available; prebuild the Dashboard assets')


def await_dashboard(unit, unitfile, host, port, token):
    deadline = time.monotonic() + 8

    def remaining():
        return max(0, deadline - time.monotonic())

    def timed_out(signum, frame):
        raise TimeoutError()

    handler = signal.signal(signal.SIGALRM, timed_out)
    try:
        while remaining() > 0:
            try:
                properties = unit_properties(unit, min(2, remaining()))
                require_owned_unit(properties, unitfile)
                pid = int(properties['MainPID'])
                if listening(pid, host, port, min(2, remaining())) and remaining() > 0:
                    # A socket timeout alone does not bound trickled headers.
                    signal.setitimer(signal.ITIMER_REAL, min(3, remaining()))
                    try:
                        verify_dashboard(host, port, token)
                    finally:
                        signal.setitimer(signal.ITIMER_REAL, 0)
                    properties = unit_properties(unit, min(2, remaining()))
                    require_owned_unit(properties, unitfile)
                    if int(properties['MainPID']) != pid or not listening(pid, host, port, min(2, remaining())):
                        raise SetupError('service changed during verification')
                    return
            except (ConnectionError, TimeoutError, subprocess.TimeoutExpired):
                pass
            except (CookieError, http.client.HTTPException) as error:
                raise DashboardAuthError('Dashboard returned an invalid authentication response') from error
            time.sleep(min(0.25, remaining()))
    finally:
        signal.signal(signal.SIGALRM, handler)
    raise SetupError('Dashboard readiness deadline expired; rerun --setup to resume')


def systemd_arg(text):
    # ExecStart syntax: quote one word, disable percent specifiers and $ expansion.
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in text):
        raise SetupError('unsupported character in a service path')
    return '"' + text.replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%') + '"'


def service_unit(name, args):
    # The ':' prefix disables systemd environment-variable substitution in arguments.
    return (f'[Unit]\nDescription=Daeroh {name} (Tailscale)\n'
            '[Service]\nType=exec\nUMask=0077\n'
            f'ExecStart=:{" ".join(systemd_arg(arg) for arg in args)}\n'
            '[Install]\nWantedBy=default.target\n').encode()


def require_web_dist(path):
    if not path.is_absolute() or not (path / 'index.html').is_file():
        raise SetupError('prebuilt Dashboard assets were not found; prebuild them separately or set HERMES_WEB_DIST')
    return path.resolve()


# Exact pre-journal launcher shipped in the original V1 bundle. The unit
# definition and current native authentication must also match before adoption.
LEGACY_DASHBOARD_V1 = '4354022d493da34e46d569fd8048a409cfc41f7a0dae4a65fe57ad1ebfd06c0b'


def provision_dashboard(home, host, port, source, interpreter, hermes, web_dist):
    root = home / 'daeroh-mobile-setup'
    directory = root / 'dashboard'
    state = root / 'dashboard-state-v1.json'
    credential = directory / 'credential'
    launcher = directory / 'launch.py'
    unit = 'daeroh-mobile-dashboard.service'
    config = Path(os.environ.get('XDG_CONFIG_HOME') or Path.home() / '.config')
    unitfile = config / 'systemd/user' / unit
    tailscale = shutil.which('tailscale')
    if not tailscale or not Path(tailscale).is_absolute():
        raise SetupError('Tailscale CLI has no absolute path')
    definition = service_unit('Hermes Dashboard', [str(interpreter), '-I', str(launcher), 'launch',
                                                   str(home), host, str(port), tailscale, hermes, str(web_dist)])
    if not unitfile.is_absolute() or unitfile.parent.resolve() != unitfile.parent:
        raise SetupError('systemd user directory is not a canonical path')
    properties = unit_properties(unit)
    binding = dict(version=1, host=host, port=port, unit=str(unitfile), definition=digest(definition))
    paths = (credential, directory / 'signing-key', launcher)
    known = set(path.name for path in paths)
    previous = None
    if os.path.lexists(state):
        private_dir(root)
        previous = private_bytes(state)
        record = json.loads(previous)
    elif not os.path.lexists(unitfile) and not os.path.lexists(directory):
        if (properties.get('LoadState') != 'not-found' or properties.get('FragmentPath') or
                properties.get('DropInPaths') or listeners(port)):
            raise SetupError('port or unit name already in use; no existing service changed')
        private_dir(root)
        record = dict(**binding, phase='pending', files={launcher.name: digest(source)})
        previous = encoded(record)
        atomic_file(state, previous)
    else:
        if not directory.is_dir() or not unitfile.is_file() or not launcher.is_file():
            raise SetupError('foreign or older partial Dashboard install exists; inspect it manually')
        private_dir(root)
        private_dir(directory)
        if digest(private_bytes(launcher)) != LEGACY_DASHBOARD_V1:
            raise SetupError('unrecognized Dashboard launcher; no changes made')
        record = dict(**binding, phase='committed', files={p.name: digest(private_bytes(p)) for p in paths})

    files = record.get('files')
    if (any(record.get(key) != value for key, value in binding.items()) or
            record.get('phase') not in ('pending', 'committed', 'rollback') or
            not isinstance(files, dict) or not files.keys() <= known):
        raise SetupError('Dashboard recovery record does not match the selected unit and address')
    pending = record['phase'] == 'pending'

    def save():
        nonlocal previous
        data = encoded(record)
        atomic_file(state, data, previous)
        previous = data

    def check_file(path, expected):
        if digest(private_bytes(path)) != expected:
            raise SetupError('managed Dashboard file changed; no unowned changes will be overwritten')

    def cleanup_pending(*, stop):
        # Journal the rollback before touching systemd. A later invocation can
        # finish deletions without treating missing files as a fresh install.
        try:
            check_file(state, digest(encoded(record)))
            if os.path.lexists(unitfile):
                check_file(unitfile, binding['definition'])
            if os.path.lexists(directory):
                private_dir(directory)
            for path in paths:
                if os.path.lexists(path):
                    check_file(path, files[path.name])
            if record['phase'] == 'pending':
                record.update(phase='rollback', stop=stop)
                save()
            if stop and os.path.lexists(unitfile):
                require_owned_unit(unit_properties(unit), unitfile)
                userctl('disable', '--now', unit)
            if stop and int(unit_properties(unit).get('MainPID', '-1')) != 0:
                raise SetupError('service still has a running process')
            unitfile.unlink(missing_ok=True)
            userctl('daemon-reload')
            for path in paths:
                path.unlink(missing_ok=True)
            if os.path.lexists(directory):
                directory.rmdir()
            state.unlink()
            sync_directory(root)
            return True
        except (ValueError, KeyError, OSError, SetupError, subprocess.SubprocessError):
            print(f'Dashboard recovery remains pending; inspect {unit} privately and rerun --setup.', file=sys.stderr)
            return False

    if record['phase'] == 'rollback':
        if not isinstance(record.get('stop'), bool):
            raise SetupError('invalid Dashboard rollback record')
        if cleanup_pending(stop=record['stop']):
            raise SetupError('completed the interrupted Dashboard rollback; rerun --setup to try again')
        raise SetupError('could not complete the interrupted Dashboard rollback')

    have_unit = os.path.lexists(unitfile)
    if have_unit:
        check_file(unitfile, binding['definition'])
        if not pending:
            require_owned_unit(properties, unitfile)
    elif not pending or (properties.get('LoadState') != 'not-found' or properties.get('FragmentPath') or
                         properties.get('DropInPaths') or listeners(port)):
        raise SetupError('port or unit name already in use; no existing service changed')

    if pending and not os.path.lexists(directory):
        directory.mkdir(mode=0o700)
        sync_directory(root)
    private_dir(directory)
    # Validate every published file before advancing this operation.
    for path in paths:
        if os.path.lexists(path):
            check_file(path, files.get(path.name))
        elif not pending or have_unit:
            raise SetupError('managed Dashboard files are missing; inspect them manually')
    for path in paths:
        if not os.path.lexists(path):
            if path == launcher:
                data = source
                if digest(data) != files.get(path.name):
                    raise SetupError('rerun the original setup payload to finish publishing the Dashboard launcher')
            else:
                data = (secrets.token_hex(32) + '\n').encode()
                files[path.name] = digest(data)
                save()
            atomic_file(path, data)
    token = secret(credential)
    secret(directory / 'signing-key')
    if not have_unit:
        unitfile.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        if unitfile.parent.resolve() != unitfile.parent:
            raise SetupError('systemd user directory is not a canonical path')
        atomic_file(unitfile, definition)
    if pending and (not have_unit or properties.get('NeedDaemonReload') == 'yes' or
                    properties.get('LoadState') == 'not-found'):
        userctl('daemon-reload')
    try:
        properties = unit_properties(unit)
        require_owned_unit(properties, unitfile)
    except SetupError:
        if not have_unit:
            cleanup_pending(stop=False)
        raise
    pid = int(properties['MainPID'])
    listening(pid, host, port)  # Foreign listeners fail immediately, before credentials are sent.
    if pid == 0:
        userctl('start', unit)
    try:
        await_dashboard(unit, unitfile, host, port, token)
    except DashboardAuthError:
        if pending:
            cleanup_pending(stop=True)
        raise
    enabled = run('systemctl', '--user', 'is-enabled', unit)
    if enabled.returncode != 0 or enabled.stdout.strip() != 'enabled':
        userctl('enable', unit)
        if userctl('is-enabled', unit).strip() != 'enabled':
            raise SetupError('service could not be verified as enabled; rerun --setup to resume')
    if pending or previous is None:
        record['phase'] = 'committed'
        save()
    return token


def launch(home, host, port, tailscale, hermes, web_dist):
    verify_tailnet(tailscale, host)
    require_web_dist(Path(web_dist))
    if not dashboard_supported(hermes):
        raise SetupError('Hermes does not advertise a fail-closed Dashboard')
    directory = Path(__file__).parent
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(('HERMES_DASHBOARD_', 'HERMES_DESKTOP', 'UVICORN_', 'PYTHON'))
           and key not in ('HERMES_PROFILE', 'HERMES_CONFIG_BACKEND')}
    env.update(HERMES_HOME=home, HERMES_WEB_DIST=web_dist,
               HERMES_DASHBOARD_BASIC_AUTH_USERNAME=DASHBOARD_USER,
               HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=secret(directory / 'credential'),
               HERMES_DASHBOARD_BASIC_AUTH_SECRET=secret(directory / 'signing-key'))
    os.execve(hermes, dashboard_args(hermes, host, port), env)


def main():
    if sys.argv[1] in ('gateway-prepare', 'gateway-commit'):
        try:
            require_setup_lock()
            gateway_transaction(sys.argv[1].split('-')[1], *sys.argv[2:])
        except SetupError as error:
            sys.exit(str(error))
        except (AttributeError, KeyError, TypeError, ValueError, OSError, subprocess.SubprocessError):
            sys.exit('Could not verify or save Gateway configuration or recovery state.')
        return
    if sys.argv[1] == 'launch':
        try:
            launch(*sys.argv[2:])
        except SetupError as error:
            sys.exit(str(error))
        except (ValueError, OSError, subprocess.SubprocessError):
            sys.exit('Cannot safely start the Daeroh service; check prerequisites and Tailscale.')
        return
    home, host, gateway_port, dashboard_port = sys.argv[2:]
    home = Path(home).resolve()
    query = dict(parse_qsl(urlsplit(sys.stdin.readline(16384)).query))
    if query.get('host') != host or query.get('port') != str(int(gateway_port)) or not query.get('token'):
        sys.exit('Could not read verified Gateway pairing data.')
    query.pop('dashboard', None)
    bundled_source = globals().get('BUNDLED_HELPER')
    source = bundled_source if bundled_source is not None else Path(__file__).read_bytes()
    interpreter = Path(sys.executable).resolve()

    try:
        require_setup_lock()
        port = int(dashboard_port or '9119')
        if not 1 <= port <= 65535 or port == int(gateway_port):
            raise SetupError('Dashboard needs its own valid port (default 9119)')
        hermes = shutil.which('hermes')
        if not hermes or not dashboard_supported(hermes):
            raise SetupError('this Hermes CLI does not advertise a fail-closed Dashboard with native sign-in; upgrade it separately')
        if os.environ.get('HERMES_CONFIG_BACKEND', 'file') != 'file':
            raise SetupError('non-file Hermes config backend; configure the Dashboard manually')
        verify_tailnet('tailscale', host)
        default_dist = Path.home() / '.hermes/hermes-agent/hermes_cli/web_dist'
        local_dist = home / 'hermes-agent/hermes_cli/web_dist'
        fallback = local_dist if (local_dist / 'index.html').is_file() else default_dist
        web_dist = require_web_dist(Path(os.environ.get('HERMES_WEB_DIST') or fallback))
        token = provision_dashboard(home, host, port, source, interpreter, hermes, web_dist)
    except SetupError as error:
        print(f'Dashboard: not paired — {error}. Gateway pairing is still available.', file=sys.stderr)
    except (AttributeError, TypeError, ValueError, KeyError, OSError, CookieError, http.client.HTTPException, subprocess.SubprocessError):
        print('Dashboard: not paired — systemd, prerequisite, or HTTP check failed. '
              'Gateway pairing is still available. Inspect the Daeroh systemd user unit privately and rerun --setup.',
              file=sys.stderr)
    else:
        print('Dashboard: authentication verified.', file=sys.stderr)
        query.update(dashboard=f'http://{host}:{port}', dashboard_user=DASHBOARD_USER,
                     dashboard_password=token)
    print('hermes://pair?' + urlencode(query))


if __name__ == '__main__':
    main()
