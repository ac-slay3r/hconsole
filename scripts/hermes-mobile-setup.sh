#!/bin/sh
# Daeroh GPL-3.0-only: prepare and pair an existing Hermes installation.
# Tailnet is selected by default. LAN pairing is allowed only with an explicit
# HERMES_PAIR_HOST canonical RFC1918/CGNAT IPv4 literal. Set
# HERMES_DASHBOARD_PORT to opt in to a separately confirmed Dashboard URL.
set -eu
set +x  # Pairing data must not appear in shell traces.

show_link=0
mode=pair
for arg do
  case "$arg" in
    --show-link) show_link=1 ;;
    --setup) [ "$mode" = pair ] || exit 2; mode=setup ;;
    --guide) [ "$mode" = pair ] || exit 2; mode=guide ;;
    *) echo "Usage: $0 [--setup | --guide] [--show-link]" >&2; exit 2 ;;
  esac
done

guide() {
  cat >&2 <<'GUIDE'
Manual setup (nothing is changed by these instructions):
1. On the Linux host, check `systemctl --user status hermes-gateway.service`.
   If it is installed but stopped, start it with `hermes gateway start`.
   If Hermes or the service is missing, install it separately before pairing.
2. Run `tailscale ip -4` on the host. Connect Android to the same tailnet.
3. Configure the API bind address and port, substituting your Tailscale IPv4:
     hermes config set --force gateway.api_server.host <TAILSCALE_IPV4>
     hermes config set --force gateway.api_server.port 8642
   If API_SERVER_HOST or API_SERVER_PORT is set in Hermes's environment,
   reconcile it with the above first; do not bind to a public or wildcard address.
4. In the Hermes .env (${HERMES_HOME:-$HOME/.hermes}/.env), keep one existing
   API_SERVER_KEY, or generate one with `openssl rand -hex 32` in a private
   terminal and add it as API_SERVER_KEY= followed by the generated value.
   Keep the file owner-only (chmod 600). Do not paste the key into chat.
5. Enable the API and restart the existing gateway to load the key:
     hermes config set --force gateway.api_server.enabled true
     hermes gateway restart
6. In your own terminal, run the pairing script with --show-link (without
   --setup). Scan the QR or import the private link in Daeroh, then test the
   connection from Android. Dashboard and Mobile Bridge are optional.
GUIDE
}

if [ "$mode" = guide ]; then guide; exit 0; fi

pairing_error() {
  printf '%s\n' "$1" >&2
  if [ "$mode" = setup ]; then guide; fi
  exit 1
}

[ "$(uname -s)" = Linux ] || pairing_error 'Daeroh pairing supports Linux systemd user services only.'
command -v systemctl >/dev/null 2>&1 || pairing_error 'systemctl is required.'
command -v python3 >/dev/null 2>&1 || pairing_error 'python3 is required for pairing checks.'
HH=${HERMES_HOME:-"$HOME/.hermes"}
[ -r "$HH/.env" ] || pairing_error 'No readable Hermes environment at HERMES_HOME.'
systemctl --user is-active --quiet hermes-gateway.service || pairing_error 'hermes-gateway.service is not active.'

is_private_ipv4() {
  value=$1
  case "$value" in *[!0-9.]*|.*|*..*|*.) return 1 ;; esac
  old_ifs=$IFS
  IFS=.
  # shellcheck disable=SC2086 # intentional split into the four validated octets
  set -- $value
  IFS=$old_ifs
  [ "$#" -eq 4 ] || return 1
  for octet in "$@"; do
    case "$octet" in 0|[1-9]|[1-9][0-9]|1[0-9][0-9]|2[0-4][0-9]|25[0-5]) ;; *) return 1 ;; esac
  done
  first=$1 second=$2
  [ "$first" -eq 10 ] && return 0
  [ "$first" -eq 172 ] && [ "$second" -ge 16 ] && [ "$second" -le 31 ] && return 0
  [ "$first" -eq 192 ] && [ "$second" -eq 168 ] && return 0
  [ "$first" -eq 100 ] && [ "$second" -ge 64 ] && [ "$second" -le 127 ] && return 0
  return 1
}

TAILNET_IP=
if { [ "$mode" = setup ] || [ -z "${HERMES_PAIR_HOST:-}" ]; } && command -v tailscale >/dev/null 2>&1; then
  TAILNET_IP=$(tailscale ip -4 2>/dev/null | sed -n '1p' || true)
fi
HOST=${HERMES_PAIR_HOST:-$TAILNET_IP}
[ -n "$HOST" ] || pairing_error 'No tailnet address found; set HERMES_PAIR_HOST to a literal private address.'
is_private_ipv4 "$HOST" || pairing_error 'Refusing pairing host: require canonical 10/8, 172.16/12, 192.168/16, or 100.64/10 IPv4; loopback and 0.0.0.0 are not reachable from a phone.'
if [ "$mode" = setup ]; then
  second=${HOST#*.}; second=${second%%.*}
  if [ "$HOST" != "$TAILNET_IP" ] || [ "${HOST%%.*}" != 100 ] ||
     [ "$second" -lt 64 ] || [ "$second" -gt 127 ]; then
    pairing_error "Automatic setup requires the host's own Tailscale IPv4."
  fi
fi
PORT=${HERMES_PAIR_PORT:-8642}
case "$PORT" in ''|*[!0-9]*) pairing_error 'Invalid pairing port.' ;; esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || pairing_error 'Invalid pairing port.'
DASHBOARD_PORT=${HERMES_DASHBOARD_PORT:-}
case "$DASHBOARD_PORT" in ''|*[!0-9]*) ;; *) [ "$DASHBOARD_PORT" -ge 1 ] && [ "$DASHBOARD_PORT" -le 65535 ] || { echo "Invalid HERMES_DASHBOARD_PORT." >&2; exit 1; } ;; esac

# Setup is deliberately narrower than the existing read-only pairing mode.
# Status 10 means that a verified local unit has no listener on this port yet.
inspect_setup_target() {
  python3 - "$1" "$HH" "$HOST" "$PORT" <<'PY'
import json
import os
import re
import stat
import subprocess
import sys
from pathlib import Path

phase, directory, host, port = sys.argv[1:]
home = Path(directory).resolve()

def run(*args):
    return subprocess.run(args, env={**os.environ, 'HERMES_HOME': str(home)},
                          capture_output=True, text=True, timeout=8)

def config_block(key):
    result = run('hermes', 'config', 'get', '--json', key)
    if result.returncode == 1 and result.stderr.strip() == f'Config key not set: {key}':
        return {}
    result.check_returncode()
    block = json.loads(result.stdout)
    if not isinstance(block, dict):
        raise ValueError()
    return block

try:
    result = run('systemctl', '--user', 'show', 'hermes-gateway.service',
                 '-p', 'MainPID', '-p', 'DropInPaths', '-p', 'EnvironmentFiles', '-p', 'NeedDaemonReload')
    result.check_returncode()
    unit = dict(line.split('=', 1) for line in result.stdout.splitlines() if '=' in line)
    pid = int(unit['MainPID'])
    if pid < 2 or unit.get('DropInPaths') or unit.get('EnvironmentFiles') or unit.get('NeedDaemonReload') == 'yes':
        raise ValueError()
    process = Path('/proc') / str(pid)
    environment = dict(os.fsdecode(entry).split('=', 1) for entry in
                       (process / 'environ').read_bytes().split(b'\0') if b'=' in entry)
    args = (process / 'cmdline').read_bytes().split(b'\0')
    if (not environment.get('HOME') or environment.get('HERMES_PROFILE') or
            any(arg == b'-p' or arg.startswith((b'--profile', b'--config')) for arg in args)):
        raise ValueError()
    service_home = Path(environment.get('HERMES_HOME') or str(Path(environment['HOME']) / '.hermes'))
    if not service_home.is_absolute() or service_home.resolve() != home:
        raise ValueError()
    info = (home / '.env').lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
            info.st_nlink != 1 or info.st_mode & 0o077):
        raise ValueError()

    listeners = run('ss', '-H', '-ltnp', f'sport = :{int(port)}')
    listeners.check_returncode()
    rows = listeners.stdout.splitlines()
    if phase == 'listen':
        if not rows:
            sys.exit(10)
        fields = rows[0].split(maxsplit=5)
        if (len(rows) != 1 or len(fields) != 6 or fields[3] != f'{host}:{int(port)}' or
                set(re.findall(r'\bpid=(\d+)\b', fields[5])) != {str(pid)}):
            raise ValueError()
    else:
        if phase == 'config' and rows:
            raise ValueError()
        if any(env.get('HERMES_CONFIG_BACKEND', 'file') != 'file' for env in (os.environ, environment)):
            raise ValueError()
        manager = run('systemctl', '--user', 'show-environment')
        manager.check_returncode()
        manager_names = {line.partition('=')[0] for line in manager.stdout.splitlines()}
        overrides = {'API_SERVER_HOST', 'API_SERVER_PORT', 'API_SERVER_KEY'}
        if overrides & (environment.keys() | manager_names):
            raise ValueError()
        if (home / 'gateway.json').exists():
            raise ValueError()
        for key in ('gateway.platforms.api_server', 'platforms.api_server'):
            if config_block(key):
                raise ValueError()
        block = config_block('gateway.api_server')
        extra = block.get('extra', {})
        if not isinstance(extra, dict) or 'key' in block or {'key', 'host', 'port'} & extra.keys():
            raise ValueError()
        if phase == 'configured' and (block.get('host') != host or str(block.get('port')) != str(int(port))):
            raise ValueError()
except (OSError, ValueError, KeyError, subprocess.SubprocessError):
    sys.exit('Could not verify a private .env, the expected Hermes systemd unit, or a safe API bind/configuration. Use the manual steps.')
PY
}

# The Python child reads API_SERVER_KEY itself, retaining it only in process memory.
# It is never in argv, environment, a header argument, or a persistent file.
# Each probe has a two-second monotonic deadline; all network checks together
# are capped at six seconds, including connect, response headers, and 4096 body bytes.
probe_pairing() {
if [ "$mode" = setup ]; then inspect_setup_target listen || return "$?"; fi
LINK=$(python3 - "$HH/.env" "$HOST" "$PORT" "$DASHBOARD_PORT" <<'PY'
import re
import socket
import sys
import time
import urllib.parse

env_path, host, port_text, dashboard_port = sys.argv[1:]
keys = []
try:
    with open(env_path, encoding="utf-8", newline="") as source:
        for raw in source:
            line = raw[:-2] if raw.endswith("\r\n") else raw[:-1] if raw.endswith("\n") else raw
            match = re.fullmatch(r"[ \t]*(?:export[ \t]+)?API_SERVER_KEY[ \t]*=[ \t]*(.*?)[ \t]*", line)
            if match:
                value = match.group(1)
                if len(value) >= 2 and value[0] in "\"'" and value[-1] == value[0]:
                    value = value[1:-1]
                elif value.startswith(("\"", "'")) or value.endswith(("\"", "'")):
                    raise ValueError()
                if not value or "\r" in value or "\n" in value:
                    raise ValueError()
                keys.append(value)
except (OSError, UnicodeError, ValueError):
    sys.exit(20)
if len(keys) != 1:
    sys.exit(20)
token = keys[0]
network_deadline = time.monotonic() + 6.0

def status(target_port, path, bearer=None):
    deadline = min(network_deadline, time.monotonic() + 2.0)
    def remaining():
        value = deadline - time.monotonic()
        if value <= 0:
            raise TimeoutError()
        return value
    request = "GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n" % (path, host)
    if bearer is not None:
        request += "Authorization: Bearer %s\r\n" % bearer
    request += "\r\n"
    try:
        with socket.create_connection((host, target_port), timeout=remaining()) as connection:
            connection.settimeout(remaining())
            connection.sendall(request.encode("ascii"))
            response = bytearray()
            while b"\r\n\r\n" not in response:
                if len(response) >= 16384:
                    return None
                connection.settimeout(remaining())
                chunk = connection.recv(1)
                if not chunk:
                    return None
                response.extend(chunk)
            head, body = bytes(response).split(b"\r\n\r\n", 1)
            first = head.split(b"\r\n", 1)[0].split()
            if len(first) < 2 or not first[1].isdigit():
                return None
            content_length = 0
            for header in head.split(b"\r\n")[1:]:
                if header.lower().startswith(b"content-length:"):
                    content_length = int(header.split(b":", 1)[1].strip())
                    break
            wanted = min(content_length, 4096)
            while len(body) < wanted:
                connection.settimeout(remaining())
                chunk = connection.recv(min(256, wanted - len(body)))
                if not chunk:
                    return None
                body += chunk
            return int(first[1])
    except (OSError, ValueError, TimeoutError):
        return None

port = int(port_text)
wrong = status(port, "/api/sessions", "daeroh-pairing-wrong-bearer")
if wrong not in (401, 403):
    sys.exit(21)
right = status(port, "/api/sessions", token)
if right is None or not 200 <= right < 300:
    sys.exit(21)
query = {"host": host, "port": str(port), "token": token, "label": "Daeroh"}
dashboard_state = "not requested"
# Dashboard needs an explicit configured port and a live endpoint; Bridge fields
# are deliberately omitted because this script never resolves a Bridge token.
if dashboard_port:
    dashboard_status = status(int(dashboard_port), "/api/health")
    if dashboard_status is not None and 200 <= dashboard_status < 300:
        query["dashboard"] = "http://%s:%s" % (host, dashboard_port)
        dashboard_state = "confirmed"
    else:
        dashboard_state = "not confirmed"
print("hermes://pair?" + urllib.parse.urlencode(query))
print(dashboard_state)
PY
) || return "$?"
}

set_gateway_config() {
  HERMES_HOME="$HH" hermes config set --force "$1" "$2" >/dev/null 2>&1 || {
    printf 'Could not set %s; earlier approved changes may have been applied.\n' "$1" >&2
    return 1
  }
}

setup_gateway() {
  command -v hermes >/dev/null 2>&1 || { echo 'Hermes CLI is not available on PATH.' >&2; return 1; }
  [ -t 0 ] && [ -t 1 ] && [ -t 2 ] || { echo 'Automatic setup requires an interactive terminal.' >&2; return 1; }
  printf '%s\n' "Automatic setup will configure the existing Hermes API on $HOST:$PORT (Tailscale only)," \
    'keep an existing key or create one, enable the API, and restart the gateway if needed.' \
    'Restarting may briefly interrupt other gateway connections. Dashboard and Bridge will not be changed.' >&2
  printf 'Apply these changes? Type yes to approve [no]: ' >&2
  IFS= read -r answer && [ "$answer" = yes ] || { echo 'Automatic setup not approved; no changes made.' >&2; return 1; }
  inspect_setup_target config || return 1

  # Inspect .env before any configuration changes. Never source it or expose a
  # key in a command argument. Refuse ambiguous entries and existing overrides.
  for action in check create; do
    if [ "$action" = create ]; then
      for setting in "gateway.api_server.host=$HOST" "gateway.api_server.port=$PORT"; do
        set_gateway_config "${setting%%=*}" "${setting#*=}" || return 1
      done
    fi
    python3 - "$action" "$HH/.env" "$HOST" "$PORT" <<'PY' || return 1
import os
import re
import secrets
import stat
import sys
import tempfile
from pathlib import Path

action, filename, host, port = sys.argv[1:]
path = Path(filename)
temporary = None
try:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1 or info.st_mode & 0o077:
        raise ValueError()
    data = path.read_bytes()
    entries = {}
    for line in data.decode('utf-8').splitlines():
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
    for name, expected in (('API_SERVER_HOST', host), ('API_SERVER_PORT', port)):
        if entries.get(name, expected) != expected or os.environ.get(name, expected) != expected:
            raise ValueError()
    if 'API_SERVER_KEY' in os.environ and os.environ['API_SERVER_KEY'] != entries.get('API_SERVER_KEY'):
        raise ValueError()
    if action == 'create' and 'API_SERVER_KEY' not in entries:
        fd, temporary = tempfile.mkstemp(prefix='.daeroh-env-', dir=path.parent)
        with os.fdopen(fd, 'wb') as dest:
            dest.write(data)
            if data and not data.endswith(b'\n'):
                dest.write(b'\n')
            dest.write(b'API_SERVER_KEY=' + secrets.token_hex(32).encode('ascii') + b'\n')
        if path.lstat() != info or path.read_bytes() != data:
            raise ValueError()
        os.replace(temporary, path)
        temporary = None
except (OSError, ValueError):
    sys.exit('Cannot safely prepare Hermes .env; check ownership, duplicate or malformed keys, and API overrides manually.')
finally:
    if temporary is not None:
        os.unlink(temporary)
PY
  done
  inspect_setup_target configured || return 1
  set_gateway_config gateway.api_server.enabled true || return 1
  if probe_pairing; then return 0; else code=$?; fi
  if [ "$code" -ne 10 ]; then
    echo 'Gateway verification failed after configuration; approved changes may have been applied.' >&2
    return 1
  fi
  systemctl --user restart hermes-gateway.service || return 1
  for attempt in 1 2 3 4 5; do
    if probe_pairing; then return 0; fi
    sleep 1
  done
  echo 'The gateway did not pass the pairing check after setup. Approved changes may have been applied.' >&2
  return 1
}

if probe_pairing; then
  :
else
  code=$?
  case "$code" in
    10) echo "No gateway API is listening on the selected port yet." >&2 ;;
    20) echo "API_SERVER_KEY is missing, duplicated, or has unsupported quoting in .env." >&2 ;;
    *) echo "Gateway pairing endpoint did not prove bearer authentication." >&2 ;;
  esac
  if [ "$mode" != setup ]; then
    echo 'For initial setup, run the setup script with --setup in a trusted terminal, or use --guide.' >&2
    exit 1
  fi
  if [ "$code" -ne 10 ]; then guide; exit 1; fi
  if ! setup_gateway; then guide; exit 1; fi
fi

DASHBOARD_STATE=$(printf '%s\n' "$LINK" | tail -n 1)
LINK=$(printf '%s\n' "$LINK" | sed '$d')
if [ -t 1 ]; then
  if [ "$mode" = setup ]; then
    echo 'Gateway authentication verified. Import the pairing data in Daeroh and test from your phone.' >&2
  fi
  if command -v qrencode >/dev/null 2>&1; then
    printf '%s' "$LINK" | qrencode -t ANSIUTF8
  else
    echo "Pairing QR renderer is unavailable; install qrencode or run with --show-link in a private terminal." >&2
  fi
  if [ "$show_link" -eq 1 ]; then printf '%s\n' "$LINK"; fi
else
  echo "Gateway authentication was checked; dashboard was $DASHBOARD_STATE." >&2
fi
