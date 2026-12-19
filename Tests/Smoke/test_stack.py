"""Full disposable integration test against a simulated printer and test pattern.

Run from the repository root after building the server image. All test ports
are loopback-only. Never call operator commands on an existing project.
"""
import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import time
import urllib.parse

ROOT = Path(__file__).resolve().parents[2]
HOST = "127.0.0.1"
PROJECT = "clawprint-test-" + secrets.token_hex(6)
with socket.socket() as sock:
    sock.bind((HOST, 0))
    PORT = sock.getsockname()[1]
BASE = f"https://{HOST}:{PORT}"
ENV = dict(os.environ, CLAWPRINT_HOST=HOST, CLAWPRINT_PORT=str(PORT),
           CLAWPRINT_CONTROLS="0", CLAWPRINT_USAGE="0", PRINTER_HOST="fixture",
           PRINTER_SERIAL="EXAMPLEH2C00001", PRINTER_NAME="Lab H2C",
           COMPOSE_PROJECT_NAME=PROJECT)


def compose(*args, data=None):
    frames = ["-f", "Tests/Smoke/frames.yaml"] if ENV.get("CLAWPRINT_TEST_BUNDLE") else []
    return subprocess.check_output(["docker", "compose", "--env-file", "/dev/null", "-p", PROJECT,
            "-f", "compose.yaml", "-f", "Tests/Smoke/compose.yaml", *frames, *args],
            env=ENV, cwd=ROOT, input=data, timeout=240)


def operator(*args):
    return compose("exec", "-T", "server", "/app/entrypoint", *args)


def code():
    prefix, version, endpoint, pin, secret = operator("pair", "--text").decode().split(":")
    assert (prefix, version) == ("clawprint", "v1")
    assert base64.b64decode(endpoint).decode() == BASE
    assert len(pin) == len(secret) == 64
    return pin, secret


def request(pin, path, expected, token=None, payload=None, method=None):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    conn = http.client.HTTPSConnection(HOST, PORT, context=context, timeout=16)
    try:
        conn.connect()
        if hashlib.sha256(conn.sock.getpeercert(True)).hexdigest() != pin:
            raise ssl.CertificateError("Pinned server identity mismatch")
        headers = {"Authorization": "Bearer " + token} if token else {}
        if payload is not None:
            headers["Content-Type"] = "application/json"
        conn.request(method or ("POST" if payload is not None else "GET"), path,
                     headers=headers, body=json.dumps(payload) if payload is not None else None)
        reply = conn.getresponse()
        assert reply.status == expected, f"Expected {expected}, received {reply.status}"
        return reply.read()
    finally:
        conn.close()


def pending_request():
    return json.loads(compose("exec", "-T", "server", "python3", "-c",
        "import json,pathlib; d=pathlib.Path('/data'); m=d/'printers.json';"
        "p=d/'printers'/json.loads(m.read_text())['legacyPrinterID'] if m.exists() else d;"
        "print((p/'request.json').read_text())"))


def state(pin, token):
    return json.loads(request(pin, "/v1/state", 200, token))


def authorize(pin, invite):
    raw = request(pin, "/pair", 200, payload={"invite": invite})
    return json.loads(raw)["token"]


def check_stack():
    pin, first = code()
    _, second = code()
    try:
        request("0"*64, "/pair", 200, payload={"invite": second})
        raise AssertionError("Missing identity check")
    except ssl.CertificateError:
        pass
    request(pin, "/pair", 401, payload={"invite": first})
    device = authorize(pin, second)
    request(pin, "/pair", 401, payload={"invite": second})
    request(pin, "/v1/state", 401)
    request(pin, "/v1/state", 401, second)
    request(pin, "/v1/commands", 403, device, {})
    for _ in range(30):
        incoming = state(pin, device)
        if incoming["online"] and incoming.get("filament", {}).get("trackingReady"):
            break
        time.sleep(1)
    assert incoming["printerName"] == "Lab H2C"
    assert sorted(incoming["serverFeatures"]) == ["camera", "inventory", "notificationRelay:clawprint-push.crashprone.com"]
    options = "/v1/notification-options"
    assert incoming["supportsAlertOptions"]
    request(pin, options, 401, payload={})
    assert json.loads(request(pin, options, 200, device, {})) == {"muted": []}
    mute = {"muted": ["firstLayer"]}
    assert json.loads(request(pin, options, 200, device, {"options": mute})) == mute
    request(pin, options, 400, device, {"deviceToken": "other"})
    request(pin, "/v1/relay", 401)
    info = json.loads(request(pin, "/v1/relay", 200, device))
    assert not info["enabled"] and len(info["route"]) == 64 and "push" not in incoming["serverFeatures"]
    request(pin, "/v1/relay/test", 409, device, {})
    assert incoming["online"] and incoming["printer"]["jobName"] == "Window planter"
    assert [(u["id"], len(u["trays"])) for u in incoming["printer"]["ams"]] == [(0, 4), (128, 1)]
    assert not incoming["filament"]["autoDry"] and not incoming["filament"]["deduct"]
    assert incoming["filament"]["trackingReady"]
    assert "cameraURL" not in incoming["printer"]
    assert "jobFile" not in incoming["printer"]
    print("PASS • pinned HTTPS, single-use invites, authorization, H2C with four trays plus one HT", flush=True)

    assert b"JPEG received" in operator("doctor", "--camera")
    frame = incoming["framePath"]
    assert request(pin, frame, 200).startswith(b"\xff\xd8")
    master = incoming["cameraPath"]
    base = request(pin, master, 200).decode().strip().splitlines()[-1]
    assert base.startswith("hls/playlist.m3u8?")
    playlist = urllib.parse.urljoin(master, base)
    manifest = request(pin, playlist, 200).decode()
    first_segment = next(line for line in manifest.splitlines() if line.startswith("segment.ts?"))
    segment = request(pin, urllib.parse.urljoin(playlist, first_segment), 200)
    assert len(segment) >= 188 and segment[0] == 0x47
    request(pin, frame.replace("frame.jpeg", "api/config"), 404)
    print("PASS • RTSPS, saved access code, JPEG, HLS playlist and video bytes", flush=True)

    other = authorize(*code())
    assert len(operator("devices").splitlines()) == 2
    assert state(pin, other)["cameraPath"] != master
    compose("restart", "server")
    compose("up", "-d", "--wait", "--wait-timeout", "60")
    assert state(pin, device)["cameraPath"] == master
    assert json.loads(request(pin, options, 200, device, {})) == mute
    assert json.loads(request(pin, options, 200, other, {})) == {"muted": []}
    print("PASS • local alert choices persist per phone without enrolling for pushes", flush=True)
    request(pin, "/v1/pairing", 204, other, method="DELETE")
    request(pin, "/v1/state", 401, other)
    request(pin, options, 401, other, {"options": mute})
    assert len(operator("devices").splitlines()) == 1
    operator("revoke", hashlib.sha256(device.encode()).hexdigest()[:12])
    request(pin, "/v1/state", 401, device)
    request(pin, frame, 401)
    assert b"No paired devices" in operator("devices")
    print("PASS • persistent pairing, independent phone revocation and camera revocation", flush=True)

    ENV.update(CLAWPRINT_CONTROLS="1", CLAWPRINT_USAGE="1")
    compose("up", "-d", "--wait", "--wait-timeout", "60")
    third = authorize(*code())
    ready = state(pin, third)
    assert "controls" in ready["serverFeatures"] and "usage" in ready["serverFeatures"]
    assert not ready["filament"]["autoDry"] and not ready["filament"]["deduct"]
    request(pin, "/v1/commands", 400 if ready["online"] else 409, third, {})
    print("PASS • opt-ins remain independent, malformed commands blocked", flush=True)


if __name__ == "__main__":
    if not __debug__:
        sys.exit("This test requires Python assertions")
    try:
        compose("run", "--rm", "--no-deps", "-T", "server", "init", data=secrets.token_hex(4).encode())
        compose("up", "-d", "--wait", "--wait-timeout", "90")
        check_stack()
    finally:
        compose("down", "--volumes", "--timeout", "5")
