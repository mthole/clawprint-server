"""Two H2Cs, one installation. Synthetic MQTT, FTPS and camera endpoints only.

Both printers use the same display name, job, task, bay and layer numbers.
All actions, including drying, go only to disposable emulators.
"""
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.client
import json
import secrets
import ssl
import subprocess
import time
import urllib.parse

import test_stack as t
import test_editors as editors
import test_viewers as web
from test_accounting import until, BAY

PHONE = "/v2/printers"
BROWSER = "/watch/printers"
HOME = "/ha/printers"
LIVE = "/live/printers"


def get(path, headers):
    return json.loads(web.fetch(path, headers)[0])


def hash_id(value):
    return hashlib.sha256(value.encode()).hexdigest()[:12]


def rejected(*cmd, data=None):
    try:
        t.compose("exec", "-T", "server", "/app/entrypoint", *cmd, data=data)
    except subprocess.CalledProcessError:
        return
    raise AssertionError("Operator should have refused this operation")


def update(endpoint, state, **extra):
    change = dict(gcode_state=state, stage=0, stg_cur=0, task_id="42",
                  subtask_name="Offline sample", plate_idx=1, mapping=[128 << 8],
                  layer_num=154 if state == "FINISH" else 1, total_layer_num=154,
                  mc_percent=100 if state == "FINISH" else 1, print_error=0, hms=[],
                  lights_report=[dict(node="chamber_light", mode="off")])
    change.update(extra)
    t.compose("exec", "-T", endpoint, "python3", "-c",
              "import sys,pathlib; p=pathlib.Path('/tmp/override.next'); "
              "p.write_bytes(sys.stdin.buffer.read()); p.replace('/tmp/report-override.json')",
              data=json.dumps(change).encode())


def deliveries(endpoint):
    lines = t.compose("exec", "-T", endpoint, "python3", "-c",
                      "from pathlib import Path; p=Path('/tmp/test-commands.jsonl'); "
                      "print(p.read_text() if p.exists() else '')")
    return [json.loads(line)["command"] for line in lines.splitlines() if line]


def restart():
    t.compose("up", "-d", "--no-deps", "--wait", "--wait-timeout", "90",
              "--force-recreate", "server", "camera")


def boot(mixed=False):
    assert t.PROJECT.startswith("clawprint-test-") and t.HOST == "127.0.0.1"
    t.ENV.update(COMPOSE_PROFILES="twin", CLAWPRINT_TEST_STORAGE="1", CLAWPRINT_TEST_COMMANDS="1",
                 CLAWPRINT_CONTROLS="1", CLAWPRINT_USAGE="1", CLAWPRINT_RELAY="0")
    second = secrets.token_hex(4)
    t.compose("run", "--rm", "--no-deps", "-T", "server", "init", data=secrets.token_hex(4).encode())
    t.compose("run", "--rm", "--no-deps", "-T", "--entrypoint", "/app/entrypoint",
              "fixture-b", "init", data=second.encode())
    t.compose("up", "-d", "--wait", "--wait-timeout", "90")
    web.pin, invitation = t.code()
    key = t.authorize(web.pin, invitation)
    phone = {"Authorization": "Bearer " + key, "Content-Type": "application/json"}
    editor, viewer = editors.sign_in(True), editors.sign_in()
    ha_key = json.loads(base64.urlsafe_b64decode(t.operator("homeassistant", "lab").decode().split(":")[2]))["key"]
    ha = {"Authorization": "Bearer ha.lab." + ha_key}
    pw = t.operator("camera", "eyes", "--password")
    camera = {"Authorization": "Basic " + base64.b64encode(b"eyes:" + pw).decode()}
    principals = [hash_id(key), "editor-" + hash_id(editor["Cookie"].split("=", 1)[1]),
                  "web-" + hash_id(viewer["Cookie"].split("=", 1)[1]), "ha-lab", "camera-eyes"]
    old = get(PHONE, phone)
    assert len(old["printers"]) == 1 and old["printers"][0]["legacy"]
    assert old["setupClient"] == principals[0]
    assert get(BROWSER, editor)["setupClient"] == principals[1]
    assert get(BROWSER, viewer)["setupClient"] == principals[2]
    assert "setupClient" not in get(HOME, ha)
    rejected("printers", "choices", principals[3])
    rejected("printers", "choices", principals[4])
    t.operator("printers", "choices", principals[0])
    a = old["printers"][0]["id"]
    addr = t.compose("exec", "-T", "fixture-b", "python3", "-c",
                     "import socket;print(socket.gethostbyname('fixture-b'))").decode().strip()
    serial = "039MOCKBAMBU002" if mixed else "EXAMPLEH2C00002"
    name = "Studio A1" if mixed else "Lab H2C"
    extra = f"{name}\n{addr}\n{serial}\n{second}\n".encode()
    rejected("printers", "add", data=extra.replace(serial.encode(), b"EXAMPLEH2C00001"))
    t.compose("exec", "-T", "server", "/app/entrypoint", "printers", "add", data=extra)
    rejected("printers", "add", data=extra)
    b = t.operator("printers", "list").decode().splitlines()[1].split()[0]
    restart()
    assert [p["id"] for p in get(PHONE, phone)["printers"]] == [a]
    assert [p["id"] for p in get(HOME, ha)["printers"]] == [a]
    assert [p["id"] for p in get(BROWSER, editor)["printers"]] == [a]
    rejected("printers", "grant", b, principals[3], "--edit")
    rejected("printers", "grant", b, principals[2], "--edit")
    t.operator("printers", "share", b, old["setupClient"])
    catalog = get(PHONE, phone)
    assert old["instance"] == catalog["instance"] and len(catalog["printers"]) == 2
    one, two = catalog["printers"]
    assert one["id"] == a and two["id"].startswith(b)
    b = two["id"]
    listing = t.operator("printers", "list", "--full").decode()
    assert [row.split()[0] for row in listing.splitlines()] == [a, b]
    assert all(private not in listing for private in (second, addr, "EXAMPLEH2C"))
    rejected("printers", "list", "--typo")
    assert one["label"] != two["label"] and one["name"] == "Lab H2C" and two["name"] == name
    assert not any(two[k] for k in ("legacy", "writable", "controls", "usage", "notifications"))
    assert not any(s in str(catalog) for s in (second, addr, "EXAMPLEH2C", serial, "grant", "serial"))
    web.fetch(f"{PHONE}/{b}/commands", phone, 403, {})
    web.fetch(f"{BROWSER}/{b}/status", editor, 404)
    web.fetch(f"{HOME}/{b}/status", ha, 404)
    web.fetch(f"{LIVE}/{b}/frame.jpeg", camera, 404)
    web.fetch(f"{PHONE}/{b}/state", ha, 401)
    t.operator("printers", "grant", b, principals[0], "--edit")
    t.operator("printers", "share", b, old["setupClient"])
    assert get(PHONE, phone)["printers"][1]["writable"]
    assert not get(PHONE, phone)["printers"][1]["controls"]
    for client in principals[1:]:
        t.operator("printers", "grant", b, client, *(["--edit"] if client.startswith("editor-") else []))
    t.operator("printers", "controls", b, "on")
    t.operator("printers", "usage", b, "on")
    restart()
    catalog = until(lambda: get(PHONE, phone), lambda c: len(c["printers"]) == 2 and
                    all(p["online"] and p["controls"] and p["usage"] for p in c["printers"]),
                    "both explicitly authorized devices")
    assert len(get(HOME, ha)["printers"]) == 2 and len(get(BROWSER, viewer)["printers"]) == 2
    assert not any(p["writable"] for p in get(BROWSER, viewer)["printers"])
    assert not any(p["writable"] for p in get(HOME, ha)["printers"])
    assert all(get(f"{HOME}/{p}/status", ha)["printerID"] == p for p in (a, b))
    assert get(f"{BROWSER}/{b}/status", viewer)["access"] == "viewer"
    assert get(f"{BROWSER}/{b}/status", editor)["access"] == "editor"
    for service in ("server", "camera"):
        assert len(t.compose("ps", "-q", service).strip().splitlines()) == 1
    if not mixed:
        print("PASS • one stack, two identical names, original credentials and explicit per-client grants", flush=True)
    return a, b, phone, editor, viewer, ha, camera, principals, extra


def cameras(a, b, phone, viewer, ha, camera):
    def start(pair):
        path, headers = pair
        playlist = web.fetch(path, headers)[0].decode().strip().splitlines()[-1]
        assert playlist.startswith("hls/playlist.m3u8?")
        playlist_url = urllib.parse.urljoin(path, playlist)
        manifest = web.fetch(playlist_url, headers)[0].decode()
        line = next(item for item in manifest.splitlines() if item.startswith("segment.ts?"))
        video = web.fetch(urllib.parse.urljoin(playlist_url, line), headers)[0]
        assert len(video) > 376 and len(video) % 188 == 0 and video[0] == 0x47
        return playlist, video

    paths = [(root + "/" + p + suffix + "/stream.m3u8", headers)
             for p in (a, b)
             for root, suffix, headers in [(PHONE, "/camera", phone), (BROWSER, "/camera", viewer),
                                           (LIVE, "", ha), (LIVE, "", camera)]]
    paths += [(get("/v1/state", phone)["cameraPath"], {}), ("/watch/camera/stream.m3u8", viewer),
              ("/live/stream.m3u8", camera)]
    with ThreadPoolExecutor(12) as pool:
        responses = list(pool.map(start, paths))
    assert len({p for p, _ in responses[:4] + responses[8:]}) == 1
    assert len({p for p, _ in responses[4:8]}) == 1
    assert responses[0][0] != responses[4][0] and responses[0][1] != responses[4][1]
    web.fetch(f"{LIVE}/{a}/" + responses[4][0], ha, 404)
    web.fetch(f"{LIVE}/{b}/" + responses[0][0], camera, 404)
    for p, endpoint, size in [(a, "fixture", (640, 360)), (b, "fixture-b", (352, 288))]:
        image = web.fetch(f"{LIVE}/{p}/frame.jpeg", camera)[0]
        assert image.startswith(b"\xff\xd8")
        k = image.index(b"\xff\xc0") + 5
        dimensions = int.from_bytes(image[k+2:k+4], "big"), int.from_bytes(image[k:k+2], "big")
        assert dimensions == size, dimensions
        count = t.compose("exec", "-T", endpoint, "cat", "/tmp/connection-counts")
        assert list(map(int, count.split())) == [1, 1, 1], "Each H2C must see only one camera session"
    print("PASS • eleven readers, two independent playlists, one upstream per printer and distinct frames", flush=True)


def identity(a, b, phone, viewer, ha, camera):
    source = f"{LIVE}/{a}/"
    playlist = web.fetch(source + "stream.m3u8", camera)[0].decode().strip().splitlines()[-1]
    # Leave RTSP available while the report claims the other serial.
    update("fixture", "IDLE", sn="EXAMPLEH2C00002")
    until(lambda: get(f"{HOME}/{a}/status", ha), lambda r: not r["online"], "serial mismatch")
    web.fetch(source + playlist, camera, 404)
    for path, who in [(source + "stream.m3u8", ha), ("/watch/camera/frame.jpeg", viewer),
                      ("/v1/snapshot.jpg", phone), (f"{PHONE}/{a}/camera/frame.jpeg", phone)]:
        web.fetch(path, who, 502)
    assert web.fetch(f"{LIVE}/{b}/frame.jpeg", ha)[0].startswith(b"\xff\xd8")
    update("fixture", "IDLE")
    until(lambda: get(f"{HOME}/{a}/status", ha), lambda r: r["online"], "identified reconnect")
    new = web.fetch(source + "stream.m3u8", camera)[0].decode().strip().splitlines()[-1]
    assert new != playlist
    web.fetch(source + playlist, camera, 404)
    print("PASS • wrong serial blocks all live readers, reconnect invalidates the old HLS window", flush=True)


def jobs(a, b, phone, editor, viewer, ha, camera, principals):
    def state(p):
        data = get(f"{PHONE}/{p}/state", phone)
        assert data["id"] == p and data["status"]["framePath"] == f"{PHONE}/{p}/camera/frame.jpeg"
        return data

    def inventory(p):
        return state(p)["status"].get("filament", {})

    def balance(p):
        return inventory(p)["rolls"][BAY]["grams"]

    def edit(p, action, **fields):
        status = state(p)
        change = dict(action=action, revision=status["status"]["filament"]["revision"], **fields)
        headers = {**phone, "X-Clawprint-Target": status["target"]}
        return json.loads(web.fetch(f"{PHONE}/{p}/filament", headers, 200, change)[0])

    def home(p):
        return get(f"{HOME}/{p}/status", ha)

    def status(p):
        return get(f"{BROWSER}/{p}/status", editor)

    def plan(p, operation, **params):
        current = status(p)
        headers = {**editor, **editors.origin, **editors.marker, "X-Clawprint-Target": current["target"]}
        details = current["editor"]
        action = dict(operation=operation, version=details["version"], revision=details["revision"], **params)
        ticket = json.loads(web.fetch(f"{BROWSER}/{p}/edit/prepare", headers, 200, action)[0])
        assert p[:6].upper() in ticket["printer"]
        return headers, {"id": ticket["id"]}

    def confirm(p, headers, ticket, expected):
        web.fetch(f"{BROWSER}/{p}/edit/confirm", headers, expected, ticket)

    for p, grams, color in [(a, 300, "DEE2E5FF"), (b, 400, "2211A0FF")]:
        until(lambda: inventory(p), lambda i: i.get("trackingReady"), "scoped inventory")
        edit(p, "save", bay=BAY, name="Roll " + p[:6], grams=grams, capacity=1000, material="PETG", color=color)
        edit(p, "deduct", enabled=True)
    assert inventory(a)["rolls"][BAY]["id"] != inventory(b)["rolls"][BAY]["id"]
    edit(b, "drying", enabled=True, units=[0], threshold=45)
    assert not inventory(a)["autoDry"] and inventory(b)["autoDry"]
    assert get("/v1/state", phone)["filament"]["rolls"][BAY]["grams"] == 300
    for endpoint in ("fixture", "fixture-b"):
        update(endpoint, "RUNNING")
    for p, expected in [(a, 35), (b, 49)]:
        actual = until(lambda: home(p), lambda s: s.get("supply", {}).get("status") == "enough",
                       "independent FTPS estimates")["supply"]["bays"][0]
        assert actual["required"] == expected and actual["available"] == balance(p)
    assert not any("job" in p for p in get(HOME, ha)["printers"])
    print("PASS • identical jobs and trays, independent roll IDs, dry policies and slice estimates", flush=True)
    bad_headers = {**phone, "X-Clawprint-Target": state(a)["target"]}
    for path in ("commands", "alerts", "filament"):
        web.fetch(f"{PHONE}/{b}/" + path, bad_headers, 409, {"pause": {}})
        web.fetch(f"/v1/" + path, bad_headers, 409, {"pause": {}})
        web.fetch(f"{PHONE}/{b}/" + path, phone, 409, {})
    # A clean target from the other tab still cannot authorize a foreign ticket.
    headers, ticket = plan(b, "pause")
    confirm(a, headers, ticket, 409)
    confirm(a, {**headers, "X-Clawprint-Target": status(a)["target"]}, ticket, 409)
    headers, ticket = plan(b, "pause")
    t.operator("printers", "revoke", b, principals[1])
    confirm(b, headers, ticket, 404)
    t.operator("printers", "grant", b, principals[1], "--edit")
    confirm(b, headers, ticket, 409)
    confirm(b, {**headers, "X-Clawprint-Target": status(b)["target"]}, ticket, 409)
    assert not deliveries("fixture") and not deliveries("fixture-b")
    headers, ticket = plan(b, "pause")
    # Reapplying the same grant must not silently break alert consent or a reviewed action.
    assert b"already in place" in t.operator("printers", "grant", b, principals[1], "--edit")
    confirm(b, headers, ticket, 202)
    confirm(b, headers, ticket, 409)
    until(lambda: deliveries("fixture-b"), lambda ds: ds == ["pause"], "pause on B only")
    assert not deliveries("fixture")
    dry, command = plan(a, "startDrying", unit=128, temperature=65, hours=4)
    confirm(a, dry, command, 202)
    until(lambda: deliveries("fixture"), lambda ds: ds == ["ams_filament_drying"], "A drying only")
    assert deliveries("fixture-b") == ["pause"]
    print("PASS • wrong tabs, missing targets, revoke/regrant and replay refused, correct MQTT publishes", flush=True)
    update("fixture", "FINISH")
    until(lambda: balance(a), lambda g: g == 265, "debit for A")
    assert balance(b) == 400 and home(b)["phase"] == "RUNNING"
    saved = state(a)["target"]
    t.compose("stop", "--timeout", "2", "fixture")
    until(lambda: home(a), lambda s: not s["online"], "A goes offline")
    assert home(b)["online"]
    web.fetch(f"{PHONE}/{a}/commands", {**phone, "X-Clawprint-Target": saved}, 409, {"pause": {}})
    assert web.fetch(f"{LIVE}/{b}/frame.jpeg", ha)[0].startswith(b"\xff\xd8")
    update("fixture-b", "FINISH")
    until(lambda: balance(b), lambda g: g == 351, "independent debit for B")
    assert balance(a) == 265
    assert not get("/ha/status", ha)["online"]
    print("PASS • A drops off the network, B keeps video and finishes while legacy access stays on A", flush=True)
    t.compose("up", "-d", "--no-deps", "fixture", "test-video")
    restart()
    for p in (a, b):
        until(lambda: home(p), lambda s: s["online"], "reconnect after independent finish")
    time.sleep(4)
    assert balance(a) == 265 and balance(b) == 351
    assert not inventory(a)["autoDry"] and inventory(b)["autoDry"]
    for p, expected in [(a, -35), (b, -49)]:
        deltas = [r["delta"] for r in inventory(p)["history"] if r.get("delta", 0) < 0]
        assert deltas == [expected]
    assert get("/v1/state", phone)["filament"]["rolls"][BAY]["grams"] == 265
    print("PASS • replay after restart keeps each ledger's single debit and isolated dry policy", flush=True)


def revoke_legacy_during_request():
    # Send only the first half of a v1 command. The authenticated phone then
    # loses access before the request can be decoded or reach the MQTT writer.
    pin, invite = t.code()
    token = t.authorize(pin, invite)
    client = http.client.HTTPSConnection(t.HOST, t.PORT, context=ssl._create_unverified_context(), timeout=12)
    try:
        client.connect()
        assert hashlib.sha256(client.sock.getpeercert(True)).hexdigest() == pin
        body = b'{"pause":{}}'
        client.putrequest("POST", "/v1/commands")
        client.putheader("Authorization", "Bearer " + token)
        client.putheader("Content-Length", str(len(body)))
        client.putheader("Content-Type", "application/json")
        client.endheaders(body[:6])
        time.sleep(0.25)
        t.operator("revoke", hash_id(token))
        client.send(body[6:])
        answer = client.getresponse()
        assert answer.status in (401, 404, 409)
        answer.read()
        time.sleep(0.25)
        assert not deliveries("fixture")
    finally:
        client.close()
    print("PASS • revoking an original phone while it sends a command prevents dispatch", flush=True)


def lifecycle(a, b, phone, editor, viewer, ha, camera, principals, extra):
    first_path = get("/v1/state", phone)["cameraPath"]
    t.operator("printers", "rename", b, "Studio")
    web.fetch(f"{PHONE}/{b}/state", phone, 404)
    t.operator("printers", "disable", a)
    restart()
    assert [p["id"] for p in get(PHONE, phone)["printers"]] == [b]
    assert get(PHONE, phone)["printers"][0]["name"] == "Studio"
    for path, who in [("/v1/state", phone), (first_path, {}), ("/watch/status", viewer),
                      ("/ha/status", ha), ("/live/frame.jpeg", camera), (f"{BROWSER}/{a}/status", editor)]:
        web.fetch(path, who, 404)
    assert get(f"{PHONE}/{b}/state", phone)["status"]["filament"]["rolls"][BAY]["grams"] == 351
    assert t.compose("exec", "-T", "camera", "test", "-f", "/printer/original-off") == b""
    print("PASS • original disabled, old URLs refuse access while renamed B keeps its identity", flush=True)
    t.operator("printers", "enable", a)
    t.operator("printers", "remove", b)
    web.fetch(f"{PHONE}/{b}/state", phone, 404)
    rejected("printers", "grant", b, principals[0])
    assert t.compose("exec", "-T", "server", "test", "!", "-f", f"/printer/{b}.code") == b""
    t.compose("exec", "-T", "server", "/app/entrypoint", "printers", "add", data=extra)
    c = t.operator("printers", "list").decode().splitlines()[1].split()[0]
    assert not b.startswith(c)
    restart()
    assert [p["id"] for p in get(PHONE, phone)["printers"]] == [a]
    assert get("/v1/state", phone)["cameraPath"] == first_path
    assert get("/v1/state", phone)["filament"]["rolls"][BAY]["grams"] == 265
    for path, who in [(PHONE, phone), (BROWSER, viewer), (BROWSER, editor), (HOME, ha)]:
        assert [p["id"] for p in get(path, who)["printers"]] == [a]
    t.operator("printers", "grant", c, principals[0])
    other = get(PHONE, phone)["printers"][1]
    assert other["id"].startswith(c) and not other["writable"]
    status = get(PHONE + "/" + other["id"] + "/state", phone)["status"]
    assert not status["filament"]["rolls"] and not status["filament"]["autoDry"]
    web.fetch(f"{LIVE}/{b}/frame.jpeg", camera, 404)
    web.fetch(f"{LIVE}/{other['id']}/frame.jpeg", camera, 404)
    web.fetch(f"{PHONE}/{b}/state", phone, 404)
    print("PASS • re-adding a removed serial creates a private, uncharged identity with no inherited grants", flush=True)
    t.operator("printers", "remove", a)
    restart()
    assert t.compose("exec", "-T", "server", "test", "!", "-f", "/printer/code") == b""
    assert t.compose("exec", "-T", "camera", "test", "-f", "/printer/original-off") == b""
    assert [p["id"] for p in get(PHONE, phone)["printers"]] == [other["id"]]
    web.fetch("/v1/state", phone, 404)
    web.fetch(first_path, {}, 404)
    current = PHONE + "/" + other["id"]
    until(lambda: get(current + "/state", phone)["status"], lambda x: x["online"], "surviving device")
    rejected("printers", "enable", a)
    rejected("usage", a, other["id"], data=b"[]")
    print("PASS • retiring the original erases its managed code and cannot retarget an old URL", flush=True)
    t.operator("printers", "remove", c)
    restart()
    empty = get(PHONE, phone)
    assert not empty["printers"] and empty["setupClient"] == principals[0]
    t.compose("exec", "-T", "server", "/app/entrypoint", "printers", "add",
              "--for", empty["setupClient"], data=extra)
    restart()
    added, = get(PHONE, phone)["printers"]
    assert added["id"] not in (a, b, other["id"]) and not added["writable"]
    until(lambda: get(f"{PHONE}/{added['id']}/state", phone)["status"],
          lambda x: x["online"], "guided first device")
    for path, who in [(BROWSER, viewer), (BROWSER, editor), (HOME, ha)]:
        assert not get(path, who)["printers"]
    web.fetch("/v1/state", phone, 404)
    web.fetch(current + "/state", phone, 404)
    print("PASS • a paired phone at zero adds its first printer without granting any other client access", flush=True)


def check(a, b, phone, editor, viewer, ha, camera, principals, extra):
    cameras(a, b, phone, viewer, ha, camera)
    identity(a, b, phone, viewer, ha, camera)
    revoke_legacy_during_request()
    jobs(a, b, phone, editor, viewer, ha, camera, principals)
    lifecycle(a, b, phone, editor, viewer, ha, camera, principals, extra)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions required")
    try:
        check(*boot())
    finally:
        t.compose("down", "--volumes", "--timeout", "5")
