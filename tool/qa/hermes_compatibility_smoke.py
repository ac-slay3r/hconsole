#!/usr/bin/env python3
"""Run the disposable real-Hermes smoke; see hermes_compatibility_smoke.md."""

import argparse
import asyncio
from contextlib import asynccontextmanager, contextmanager
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import base64
import hashlib
from pathlib import Path
import re
import secrets
import signal
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

LOOPBACK = "127.0.0.1"
USER = "hconsole-smoke"
MODEL = "hconsole-fixture-model"
REPLY = "Disposable Hermes smoke reply."
SCRIPT = Path(__file__).resolve()
HERE = SCRIPT.parent
REPO = HERE.parent.parent


def fixture_secret():
    return "fixture-" + secrets.token_hex(32)


class Inference(BaseHTTPRequestHandler):
    """Only inference is fake; the actual Hermes agent consumes this response."""

    def log_message(self, format, *args):
        pass

    def do_GET(self):
        if self.path == "/v1/models":
            self.send_json({"object": "list", "data": [{"id": MODEL, "object": "model"}]})
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path != "/v1/chat/completions":
            self.send_error(404)
            return
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if request.get("model") != MODEL or not request.get("messages"):
            self.send_error(400)
            return
        common = {"id": "chatcmpl-fixture", "model": MODEL, "created": 1}
        if not request.get("stream"):
            self.send_json({**common, "object": "chat.completion", "choices": [
                {"index": 0, "message": {"role": "assistant", "content": REPLY}, "finish_reason": "stop"}
            ], "usage": {"prompt_tokens": 9, "completion_tokens": 5, "total_tokens": 14}})
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta, reason in (({"role": "assistant", "content": REPLY}, None), ({}, "stop")):
            chunk = {**common, "object": "chat.completion.chunk", "choices": [
                {"index": 0, "delta": delta, "finish_reason": reason}
            ]}
            self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")

    def send_json(self, value):
        payload = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def worker(mode, source, inference_port):
    # For trusted Hermes source only: prevent accidental outbound Python socket
    # access (including to other local services). This is not an OS sandbox.
    home = Path(os.environ['HERMES_HOME']).resolve()
    local_ports = {inference_port}

    def network_guard(event, args):
        if event in {"socket.bind", "socket.connect"} and mode in {"shared", "attach"}:
            address = args[1]
            if (isinstance(address, (str, bytes))
                    and Path(os.fsdecode(address)).resolve().is_relative_to(home)):
                return  # Disposable Gateway control socket, never the installed owner.
        if event == "socket.bind" and args[1] != (LOOPBACK, 0):
            raise PermissionError("fixture workers may only bind ephemeral IPv4 loopback")
        if event == "socket.connect" and args[1] not in [(LOOPBACK, port) for port in local_ports]:
            raise PermissionError("fixture workers may only connect to the inference fixture")
        if event in {"socket.getaddrinfo", "socket.gethostbyname", "socket.gethostbyname_ex", "socket.gethostbyaddr"}:
            if args[0] != LOOPBACK:
                raise PermissionError("fixture workers may not resolve external names")

    sys.addaudithook(network_guard)
    sys.path.insert(0, str(source))
    os.chdir(source)
    if mode == "gateway":
        from gateway.config import PlatformConfig
        from gateway.platforms.api_server import APIServerAdapter

        async def serve():
            adapter = APIServerAdapter(PlatformConfig(enabled=True, extra={"host": LOOPBACK, "port": 0}))
            if not await adapter.connect():
                raise RuntimeError("Hermes API Server adapter refused to start")
            runner = adapter._runner
            if runner is None:
                raise RuntimeError("Hermes API Server adapter has no listener")
            print(f"HCONSOLE_GATEWAY_READY port={runner.addresses[0][1]}", flush=True)
            stop = asyncio.Event()
            asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, stop.set)
            try:
                await stop.wait()
            finally:
                await adapter.disconnect()

        asyncio.run(serve())
    elif mode == "dashboard":
        from hermes_cli.plugins import discover_plugins

        discover_plugins()
        from hermes_cli.web_server import start_server

        start_server(host=LOOPBACK, port=0, open_browser=False, headless=True, isolated=True)
    elif mode == "shared":
        from gateway.run import start_gateway

        if not asyncio.run(start_gateway(force=True, idle_exit=True)):
            raise RuntimeError("disposable Gateway runner did not start")
    elif mode == "attach":
        from urllib.parse import urlsplit
        from hermes_cli.gateway_runtime_attach import attach_gateway

        attached = attach_gateway(home, start=False, timeout=2)
        endpoint = attached.receipt.endpoint
        if not attached.ticket or endpoint is None:
            raise SystemExit(75)
        origin = urlsplit(endpoint.api_origin)
        if origin.scheme != 'http' or origin.hostname != LOOPBACK or not origin.port:
            raise RuntimeError("unsafe shared Gateway origin")
        local_ports.add(origin.port)
        asyncio.run(probe_native_gateway(home, endpoint, attached.ticket))
        print(f"HCONSOLE_SHARED_READY port={origin.port}", flush=True)
    else:
        raise ValueError("unknown fixture worker")


async def probe_native_gateway(home, endpoint, ticket):
    import websockets
    from hermes_cli.gateway_client import GatewayClient, GATEWAY_WS_PROTOCOL, gateway_ws_target
    from hermes_cli.gateway_runtime_attach import mint_ticket


    @asynccontextmanager
    async def connect(ticket):
        url, protocols = gateway_ws_target(endpoint, ticket)
        async with websockets.connect(url, subprotocols=protocols, proxy=None) as ws:
            assert ws.subprotocol == GATEWAY_WS_PROTOCOL
            async with GatewayClient(ws) as client:
                yield client

    async with connect(ticket) as client:
        description = await client.rpc('runtime.describe')
        assert 'durable-admission-v1' in description['capabilities']
        session = await client.rpc('session.create', source='tui')
        sid = session['session_id']
        params = dict(session_id=sid, submission_id='hconsole-native-probe', text='Reply to the native fixture.')
        receipt = await client.rpc('prompt.submit', **params)
        assert receipt['status'] == 'queued' and receipt['ref']['session_id'] == sid
        assert receipt['admission_id']

    async with connect(mint_ticket(home, endpoint)) as client:
        for _ in range(100):
            status = await client.rpc('prompt.receipt', session_id=sid, admission_id=receipt['admission_id'])
            assert status['admission_id'] == receipt['admission_id'] and status['ref'] == receipt['ref']
            if status['status'] == 'terminal':
                assert status['outcome'] == 'completed', status['outcome']
                break
            await asyncio.sleep(0.2)
        else:
            raise RuntimeError('Native Gateway admission did not settle')
        # Deliberate duplicate on an already confirmed fixture admission, never
        # a strategy for retrying a lost or malformed acknowledgement.
        await client.rpc('session.resume', session_id=sid)
        replay = await client.rpc('prompt.submit', session_id=sid,
                                  input_id=params['submission_id'], text=params['text'])
        assert replay['admission_id'] == receipt['admission_id']
        assert replay['status'] == 'terminal'


def archive_source(source, revision, target, env):
    def git(*args):
        return subprocess.check_output(["git", "--no-replace-objects", "-C", str(source), *args], env=env)

    commit = git("rev-parse", "--verify", f"{revision}^{{commit}}").decode().strip()
    archive = target.parent / "hermes-source.tar"
    with archive.open("wb") as out:
        subprocess.run(["git", "--no-replace-objects", "-C", str(source), "archive", commit], check=True, env=env, stdout=out)
    with tarfile.open(archive) as tar:
        tar.extractall(target, filter="data")
    archive.unlink()
    return commit


@contextmanager
def managed_process(command, **kwargs):
    child = subprocess.Popen(command, start_new_session=True, **kwargs)
    try:
        yield child
    finally:
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(child.pid, sig)
            except ProcessLookupError:
                break
            if sig == signal.SIGTERM:
                try:
                    child.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    pass
        child.wait(timeout=8)


@contextmanager
def running_worker(mode, python, source, inference_port, env, root):
    logfile = root / f"{mode}.log"
    sentinel = b"HCONSOLE_GATEWAY_READY" if mode == "gateway" else b"HERMES_DASHBOARD_READY"
    command = [str(python), "-IBu", str(SCRIPT), "--worker", mode, str(source), str(inference_port)]
    with logfile.open("wb") as log, managed_process(
        command, cwd=source, env=env, stdout=log, stderr=subprocess.STDOUT,
    ) as child:
        deadline = time.monotonic() + 35
        while time.monotonic() < deadline:
            output = logfile.read_bytes()
            if mode == 'shared' and child.poll() is None:
                probe = subprocess.run([str(python), '-IBu', str(SCRIPT), '--worker', 'attach',
                                        str(source), str(inference_port)], cwd=source, env=env,
                                       capture_output=True, timeout=60)
                if probe.returncode not in (0, 75):
                    raise RuntimeError(f'Shared Gateway native ticket/receipt probe failed (exit={probe.returncode})')
                output, sentinel = probe.stdout, b'HCONSOLE_SHARED_READY'
            match = re.search(rb"^" + sentinel + rb" port=([0-9]+)$", output, re.MULTILINE)
            if match and child.poll() is None:
                yield int(match.group(1))
                return
            if child.poll() is not None:
                break
            time.sleep(0.1)
        # Never dump raw upstream logs (e.g. a server could log a token).
        diagnostics = logfile.read_text(errors="replace")
        missing = re.findall(r"ModuleNotFoundError: No module named '([\w.]+)'", diagnostics)
        details = f"; missing dependency: {missing[-1]}" if missing else ""
        raise RuntimeError(f"{mode} failed to become ready (exit={child.poll()}){details}")


def warm_gateway(port, key):
    # Allow time for cold imports/SQLite initialization before the Dart client's
    # normal 10-second health deadline. The Dart probe still verifies both reads.
    for endpoint in ("/health", "/api/sessions?limit=0"):
        conn = HTTPConnection(LOOPBACK, port, timeout=35)
        try:
            conn.request("GET", endpoint, headers={"Authorization": f"Bearer {key}"})
            response = conn.getresponse()
            if response.status != 200:
                raise RuntimeError(f"Gateway readiness {endpoint}: HTTP {response.status}")
            response.read()
        finally:
            conn.close()


def run_smoke(args):
    with tempfile.TemporaryDirectory(prefix="hconsole-hermes-smoke-") as tmp:
        root = Path(tmp)
        home = root / "home"
        hermes_home = home / ".hermes"
        hermes_home.mkdir(parents=True, mode=0o700)
        scratch = root / "tmp"
        scratch.mkdir()
        # Intentionally do not inherit tokens, profile selectors, proxies, or git config.
        env = {
            "PATH": os.defpath, "HOME": str(home), "HERMES_HOME": str(hermes_home),
            "HERMES_GATEWAY_LOCK_DIR": str(root / "locks"),
            "TMPDIR": str(scratch), "XDG_CONFIG_HOME": str(home / ".config"),
            "XDG_CACHE_HOME": str(home / ".cache"), "XDG_DATA_HOME": str(home / ".local/share"),
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
            "NO_PROXY": LOOPBACK, "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1",
        }
        source = root / "source"
        commit = archive_source(args.source, args.revision, source, env)
        print(f"Hermes server revision: {commit} (Git archive; dirty changes excluded)", flush=True)
        with ThreadingHTTPServer((LOOPBACK, 0), Inference) as inference:
            inference_port = inference.server_port
            thread = threading.Thread(target=inference.serve_forever, daemon=True)
            thread.start()
            try:
                run_cases(args, root, hermes_home, source, inference_port, env)
            finally:
                inference.shutdown()
                thread.join()


def run_cases(args, root, hermes_home, source, inference_port, env):
    gateway_key, password = fixture_secret(), fixture_secret()
    if args.with_legacy_image_cache:
        # An empty directory does not activate Hermes's legacy-path resolver.
        legacy = hermes_home / 'image_cache'
        legacy.mkdir(mode=0o700)
        (legacy / 'legacy-cache-fixture').write_bytes(b'fixture')
    (hermes_home / "config.yaml").write_text(json.dumps({
        "model": {"default": MODEL, "provider": "custom", "base_url": f"http://{LOOPBACK}:{inference_port}/v1", "context_length": 65536},
        "memory": {"memory_enabled": False, "user_profile_enabled": False},
        "dashboard": {"public_url": "https://hconsole-smoke.invalid"},
        "plugins": {"enabled": ["dashboard-auth-basic", "kanban"]},
    }))
    server_env = {
        **env, "API_SERVER_KEY": gateway_key, "OPENAI_API_KEY": fixture_secret(),
        "HERMES_DASHBOARD_BASIC_AUTH_USERNAME": USER,
        "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD": password,
        "HERMES_DASHBOARD_BASIC_AUTH_SECRET": fixture_secret(),
    }
    client_env = {**env, "CI": "true", "PUB_CACHE": str(args.pub_cache),
                  "FLUTTER_SUPPRESS_ANALYTICS": "true", "DART_SUPPRESS_ANALYTICS": "true"}
    if args.android_serial:
        client_env["HCONSOLE_QA_ANDROID_SERIAL"] = args.android_serial
        client_env["HCONSOLE_QA_ANDROID_HOME"] = str(Path.home())
    command = [str(args.flutter), "--no-version-check", "test", "--no-pub", "--reporter", "expanded",
               "tool/qa/hermes_compatibility_smoke_test.dart"]
    failures = []
    for mode in args.surface or ('gateway', 'dashboard', 'shared'):
        # Each surface gets a separate ephemeral listener.
        try:
            with running_worker(mode, args.python, source, inference_port, server_env, root) as port:
                if mode == "gateway":
                    warm_gateway(port, gateway_key)
                    credential = {"HCONSOLE_QA_GATEWAY_KEY": gateway_key}
                else:
                    credential = {"HCONSOLE_QA_DASHBOARD_PASSWORD": password}
                    if args.require_dashboard_idempotency and mode == 'dashboard':
                        credential["HCONSOLE_QA_REQUIRE_IDEMPOTENCY"] = "1"
                    if mode == 'shared':
                        credential['HCONSOLE_QA_SHARED_DASHBOARD'] = '1'
                        if args.require_shared_image_admission:
                            credential['HCONSOLE_QA_REQUIRE_SHARED_IMAGE_ADMISSION'] = '1'
                            credential['HCONSOLE_QA_LOST_IMAGE_ACK_EVIDENCE'] = str(root / 'lost-image-ack.json')
                        if args.with_legacy_image_cache:
                            credential['HCONSOLE_QA_WITH_LEGACY_IMAGE_CACHE'] = '1'
                        if args.require_activity_history:
                            credential['HCONSOLE_QA_REQUIRE_ACTIVITY_HISTORY'] = '1'
                client_mode = 'dashboard' if mode == 'shared' else mode
                with managed_process(
                    [*command, "--name", '^Dashboard: authenticated' if mode == 'shared' else f"^{mode.title()}"], cwd=REPO,
                    env={**client_env, **credential, f"HCONSOLE_QA_{client_mode.upper()}_PORT": str(port)},
                ) as flutter:
                    if (status := flutter.wait(timeout=150)) != 0:
                        raise RuntimeError(f"Flutter tests exited {status}")
                if mode == 'shared' and args.require_shared_image_admission:
                    verify_image_admissions(hermes_home, args.with_legacy_image_cache)
                    verify_lost_image_ack(hermes_home, root / 'lost-image-ack.json')
        except (RuntimeError, OSError, subprocess.SubprocessError) as exc:
            failures.append(f"{mode}: {exc}")
    if failures:
        raise RuntimeError("\n".join(failures))


def verify_image_admissions(home, legacy_cache):
    # Read only the disposable authority's ledger; fixture inference does not
    # imply that an image actually made it into durable turn identity.
    ids = ('hconsole-real-app-screenshot', 'hconsole-image-contract-fixture',
           'hconsole-image-contract-follower')
    with sqlite3.connect(f'{(home / "state.db").as_uri()}?mode=ro', uri=True) as db:
        rows = db.execute('SELECT request_id, payload_json, status FROM session_admissions '
                          'WHERE request_id IN (?, ?, ?)', ids).fetchall()
    by_id = {identifier: (json.loads(payload), status) for identifier, payload, status in rows}
    if len(rows) != (1 if legacy_cache else 3) or len(by_id) != len(rows):
        raise RuntimeError('Unexpected number of committed image/follower fixture admissions')
    app, status = by_id[ids[0]]
    png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42'
                           'mP8/x8AAusB9Wl2nL8AAAAASUVORK5CYII=')
    expected = [hashlib.sha256(value).hexdigest() for value in (png, png + b'\x00')]
    images = app.get('attachments_v1', {})
    if (status != 'terminal' or images.get('media_types') != ['image/png', 'image/png']
            or [image['sha256'] for image in images.get('media', [])] != expected):
        raise RuntimeError('App terminal admission did not retain the ordered image bytes')
    if not legacy_cache and 'attachments_v1' in by_id[ids[2]][0]:
        raise RuntimeError('Unconsumed stage contaminated the text-only follower')
    print('Shared image ledger: ordered app bytes, exactly one terminal app admission'
          + ('' if legacy_cache else ', no images in text-only follower'), flush=True)


def verify_lost_image_ack(home, evidence_path):
    evidence = json.loads(evidence_path.read_text())
    with sqlite3.connect(f'{(home / "state.db").as_uri()}?mode=ro', uri=True) as db:
        # Count all admissions for this new session, not just matching request
        # IDs. This also catches a replay that minted a fresh submission ID.
        rows = db.execute('SELECT request_id, admission_id, payload_json, status '
                          'FROM session_admissions WHERE target_session_id = ?',
                          (evidence['session_id'],)).fetchall()
    if len(rows) != 1:
        raise RuntimeError(f'Lost image ACK: expected one admission, found {len(rows)}')
    request_id, admission_id, payload, status = rows[0]
    if (request_id != 'hconsole-app-screenshot-lost-ack'
            or admission_id != evidence['admission_id'] or status != 'terminal'):
        raise RuntimeError('Lost image ACK: ledger does not match the withheld terminal admission')
    png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42'
                           'mP8/x8AAusB9Wl2nL8AAAAASUVORK5CYII=')
    images = json.loads(payload).get('attachments_v1', {})
    if (images.get('media_types') != ['image/png']
            or [item['sha256'] for item in images.get('media', [])]
            != [hashlib.sha256(png).hexdigest()]):
        raise RuntimeError('Lost image ACK: admission did not preserve the original PNG bytes')
    print('Lost image ACK ledger: 1 matching terminal admission, original PNG digest, 0 followers',
          flush=True)


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "--worker":
        _, _, mode, source, port = sys.argv
        worker(mode, Path(source), int(port))
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=Path.home() / ".hermes/hermes-agent")
    parser.add_argument("--revision", default="HEAD")
    parser.add_argument("--python", type=Path, required=True, help="Hermes dependency interpreter, not a Hermes CLI launcher")
    parser.add_argument("--flutter", type=Path, required=True, help="Flutter executable (run flutter pub get first)")
    parser.add_argument("--android-serial", help="Disposable emulator serial for the --flutter Android probe adapter (Shared surface only)")
    parser.add_argument("--pub-cache", type=Path, default=Path.home() / ".pub-cache")
    parser.add_argument('--surface', action='append', choices=('gateway', 'dashboard', 'shared'),
                        help='Run only this surface (repeatable; defaults to all)')
    parser.add_argument("--require-dashboard-idempotency", action="store_true",
                        help="Require client_turn_id submission instead of the compatibility turn")
    parser.add_argument('--require-activity-history', action='store_true',
                        help='Read the shared Dashboard turn from its durable activity journal')
    parser.add_argument('--require-shared-image-admission', action='store_true',
                        help='Exercise staged images and explicit attachment admission on the shared owner')
    parser.add_argument('--with-legacy-image-cache', action='store_true',
                        help='Exercise an upgraded profile with a populated legacy image cache')
    args = parser.parse_args()
    if args.android_serial and (args.surface != ['shared'] or not re.fullmatch(r'emulator-[0-9]+', args.android_serial)):
        parser.error('--android-serial requires an emulator serial and --surface shared')
    if args.require_dashboard_idempotency and args.surface and 'dashboard' not in args.surface:
        parser.error('--require-dashboard-idempotency requires the standalone Dashboard surface')
    if args.require_shared_image_admission and args.surface and 'shared' not in args.surface:
        parser.error('--require-shared-image-admission requires the shared surface')
    if args.with_legacy_image_cache and (not args.require_shared_image_admission or args.surface != ['shared']):
        parser.error('--with-legacy-image-cache requires --surface shared --require-shared-image-admission')
    # Do not resolve symlinks on a venv interpreter: bin/python may point out of its venv.
    for name in ("source", "python", "flutter", "pub_cache"):
        setattr(args, name, getattr(args, name).expanduser().absolute())

    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, terminate)
    try:
        run_smoke(args)
    except (RuntimeError, OSError, subprocess.SubprocessError) as exc:
        parser.exit(1, f"Hermes compatibility smoke failed: {exc}\n")


if __name__ == "__main__":
    main()
