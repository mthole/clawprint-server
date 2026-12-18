"""End-to-end slice, runout, replacement and settlement on a simulated H2C.

No real printer, outbound push, published printer ports or thermal controls.
The operator commands use the randomly named test project in test_stack.
"""

import base64
import hashlib
import json
import secrets
import subprocess
import sys
import time

from test_stack import ENV, authorize, code, compose, operator, request, state

BAY = "128:0"


def report(phase, task, job, stage=0):
    change = dict(task_id=str(task), subtask_name=job, plate_idx=1, mapping=[128 << 8],
                  stg_cur=stage, print_error=0, gcode_state=phase,
                  layer_num=1, total_layer_num=154, mc_percent=100 if phase == "FINISH" else 1)
    compose("exec", "-T", "fixture", "python3", "-c",
            "import sys,pathlib; p=pathlib.Path('/tmp/override.next'); "
            "p.write_bytes(sys.stdin.buffer.read()); p.replace('/tmp/report-override.json')",
            data=json.dumps(change).encode())


def until(get, condition, label):
    for _ in range(65):
        result = get()
        if condition(result):
            return result
        time.sleep(0.5)
    raise AssertionError("Timed out waiting for " + label)


def check():
    pin, invitation = code()
    phone = authorize(pin, invitation)
    viewer = operator("homeassistant", "accounting").decode().split(":")[2]
    ha = "ha.accounting." + json.loads(base64.urlsafe_b64decode(viewer))["key"]

    def home():
        return json.loads(request(pin, "/ha/status", 200, ha))

    def inventory():
        return state(pin, phone).get("filament", {})

    def edit(action, **params):
        payload = dict(action=action, revision=inventory()["revision"], **params)
        return json.loads(request(pin, "/v1/filament", 200, phone, payload))

    def load(label, grams):
        result = edit("save", bay=BAY, name=label, material="PETG", color="DEE2E5FF",
                      grams=grams, capacity=1000)
        return result["rolls"][BAY]["id"]

    def events():
        return json.loads(request(pin, "/v1/events?extended=1", 200, phone))

    def receipt(grams):
        return json.dumps([dict(jobHash=hashlib.sha256(b"Internal sample").hexdigest(),
                                plate=1, sliced=int(time.time()), layers=154, total=grams,
                                filaments={"1": grams})]).encode()

    def upload(grams):
        return compose("exec", "-T", "server", "/app/entrypoint", "usage", data=receipt(grams))

    until(inventory, lambda f: f.get("trackingReady"), "fresh inventory")
    assert "controls" not in state(pin, phone)["serverFeatures"]
    assert home()["phase"] == "IDLE"
    old = load("Original", 310)
    edit("deduct", enabled=True)

    report("RUNNING", 40, "Offline sample")
    verify = until(home, lambda s: s.get("supply", {}).get("status") == "enough", "FTPS estimate")
    first = verify["supply"]["bays"][0]
    assert first["key"] == BAY and first["required"] == 35 and first["available"] == 310
    assert inventory()["rolls"][BAY]["grams"] == 310
    report("FINISH", 40, "Offline sample")
    until(inventory, lambda f: f["rolls"][BAY]["grams"] == 275, "successful debit")
    time.sleep(3)
    assert inventory()["rolls"][BAY]["grams"] == 275
    print("PASS • implicit FTPS over TLS, in-memory 3MF and one debit at successful finish", flush=True)

    report("RUNNING", 41, "Internal sample")
    until(home, lambda s: s.get("phase") == "RUNNING", "new job")
    # MQTT status updates immediately. Accounting intentionally processes a
    # sample every three seconds and may not have published the new request yet.
    def pending():
        return json.loads(compose("exec", "-T", "server", "cat", "/data/request.json"))

    q = until(pending, lambda r: r and r.get("task") == "41", "accounting sample")
    assert q["job"] == "Internal sample" and q["layers"] == 154 and q["slots"] == [BAY], q
    assert b"Verified" in upload(350)
    until(home, lambda s: s.get("supply", {}).get("status") == "short", "warning")
    assert b"Verified" in upload(350)
    try:
        upload(360)
        raise AssertionError("a conflicting slice changed an active estimate")
    except subprocess.CalledProcessError:
        pass
    until(events, lambda es: any(e["kind"] == "filamentShortage" for e in es), "one event")
    compose("restart", "server")
    compose("up", "-d", "--wait", "--wait-timeout", "75")
    verified = until(home, lambda s: s.get("supply", {}).get("status") == "short", "saved estimate")
    assert verified["supply"]["bays"][0]["available"] == 275
    assert sum(e["kind"] == "filamentShortage" for e in events()) == 1
    print("PASS • internal slice, conflicting estimate refusal and no duplicate on restart", flush=True)

    report("PAUSE", 41, "Internal sample", stage=6)
    paused = until(inventory, lambda f: BAY not in f["rolls"], "runout protection")
    assert [r["id"] for r in paused["stored"]] == [old]
    new = load("Replacement", 1000)
    assert old != new
    report("RUNNING", 41, "Internal sample")
    until(events, lambda es: any(e["kind"] == "resumed" for e in es), "same job resumed")
    report("FINISH", 41, "Internal sample")
    until(home, lambda s: s.get("phase") == "FINISH", "final finish")
    time.sleep(3)
    result = inventory()
    assert result["rolls"][BAY]["grams"] == 1000 and result["rolls"][BAY]["id"] == new
    assert any(row.get("review") for row in result["history"])
    types = [e["type"] for e in home()["events"]]
    for kind in ["filamentShortage", "filamentRunout", "resumed"]:
        assert types.count(kind) == 1, (kind, types)
    legacy = json.loads(request(pin, "/v1/events", 200, phone))
    assert all(e["kind"] not in ("filamentShortage", "resumed") for e in legacy)
    print("PASS • stage-only HT runout, same-color replacement, resume and protected balance", flush=True)


if __name__ == "__main__":
    if not __debug__:
        sys.exit("This test requires Python assertions")
    ENV.update(CLAWPRINT_TEST_STORAGE="1", CLAWPRINT_USAGE="1", CLAWPRINT_RELAY="0")
    try:
        compose("run", "--rm", "--no-deps", "-T", "server", "init", data=secrets.token_hex(4).encode())
        compose("up", "-d", "--wait", "--wait-timeout", "90")
        check()
    finally:
        compose("down", "--volumes", "--timeout", "5")
