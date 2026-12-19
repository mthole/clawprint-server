"""Simulate a P1S on its own, then an H-series and an A1 on the same server."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import patch
import hashlib
import secrets
import subprocess
import tempfile
import time

import test_editors as editors
import test_viewers as web
import test_multiple as twin
import test_stack as t
from test_accounting import until
from test_multiple import PHONE, BROWSER, HOME, LIVE, get
from test_viewers import fetch


def fixture(*args, data=None):
    return t.compose("exec", "-T", "fixture-b", *args, data=data)


def counts():
    return list(map(int, fixture("cat", "/tmp/connection-counts").split()))


def seed_frame(suffix):
    jpeg = t.compose("exec", "-T", "test-video" + suffix, "ffmpeg", "-loglevel", "error", "-f", "lavfi",
                     "-i", "testsrc2=size=640x360:rate=1", "-frames:v", "1", "-c:v", "mjpeg",
                     "-threads", "1", "-f", "image2pipe", "pipe:1")
    assert jpeg.startswith(b"\xff\xd8") and jpeg.endswith(b"\xff\xd9")
    t.compose("exec", "-T", "fixture" + suffix, "python3", "-c",
              "import sys,pathlib;pathlib.Path('/tmp/test.jpeg').write_bytes(sys.stdin.buffer.read())", data=jpeg)
    return jpeg


def first_printer():
    """A fresh installation must not depend on an H-series machine as the original."""
    assert t.PROJECT.startswith("clawprint-test-") and t.HOST == "127.0.0.1"
    with tempfile.TemporaryDirectory() as bundle, patch.dict(t.ENV, {
        "PRINTER_SERIAL": "01PSYNTHETIC001", "PRINTER_NAME": "Studio P1S",
        "CLAWPRINT_TEST_BUNDLE": bundle, "CLAWPRINT_TEST_ORIGINAL_FRAMES": "1",
        "CLAWPRINT_RELAY": "0", "COMPOSE_PROFILES": "",
    }):
        try:
            t.compose("run", "--rm", "--no-deps", "-T", "server", "init", data=secrets.token_hex(4).encode())
            t.compose("up", "-d", "--wait", "--wait-timeout", "90")
            roots = t.compose("exec", "-T", "fixture", "cat", "/tmp/right.pem")
            Path(bundle, "PrinterRoots.pem").write_bytes(roots)
            jpeg = seed_frame("")
            web.pin, invite = t.code()
            key = t.authorize(web.pin, invite)
            viewer = editors.sign_in()
            status = until(lambda: t.state(web.pin, key), lambda s: s.get("online"), "first printer")
            printer, = get(BROWSER, viewer)["printers"]
            assert printer["legacy"] and printer["name"] == "Studio P1S"
            assert not status["cameraPath"] and "cameraJPEG" in status["serverFeatures"]
            assert "controls" not in status["serverFeatures"]
            assert b"JPEG received" in t.operator("doctor", "--camera")
            assert t.request(web.pin, status["framePath"], 200) == jpeg
            url = f"{BROWSER}/{printer['id']}/camera/frame.jpeg"
            assert fetch(url, viewer)[0] == jpeg
            assert t.compose("exec", "-T", "fixture", "cat", "/tmp/connection-counts").split() == [b"1"] * 3
            twin.restart()
            until(lambda: t.state(web.pin, key), lambda s: s.get("online"), "first printer reconnect")
            assert fetch(url, viewer)[0] == jpeg
            assert b"JPEG received" in t.operator("doctor", "--camera")
            print("PASS • a single P1S keeps paired phone, browser and snapshot checks across restart", flush=True)
        finally:
            t.compose("down", "--volumes", "--timeout", "5")


@contextmanager
def mixed(test_tls=False):
    assert t.PROJECT.startswith("clawprint-test-") and t.HOST == "127.0.0.1"
    # Verify the release image before mounting any simulated certificates.
    tag = t.ENV.get("CLAWPRINT_IMAGE_TAG", "0.7.0-dev")
    digest = subprocess.check_output([
        "docker", "run", "--rm", "--pull=never", "--network=none", "--entrypoint", "/usr/bin/sha256sum",
        f"clawprint-server:{tag}", "/app/ClawprintServer_ClawprintService.resources/PrinterRoots.pem"
    ], text=True, timeout=30).split()[0]
    packaged = (t.ROOT / "Sources/ClawprintService/PrinterRoots.pem").read_bytes()
    assert digest == hashlib.sha256(packaged).hexdigest() and packaged.count(b"BEGIN CERTIFICATE") == 5
    with tempfile.TemporaryDirectory() as bundle:
        roots = Path(bundle, "PrinterRoots.pem")
        roots.write_bytes(packaged)
        t.ENV["CLAWPRINT_TEST_BUNDLE"] = bundle
        try:
            devices = twin.boot(mixed=True)
            _, b, _, _, _, ha, *_ = devices
            still = f"{LIVE}/{b}/frame.jpeg"
            # The keyed login must never reach an unknown camera.
            if test_tls:
                fetch(still, ha, 502)
                fixture("test", "!", "-e", "/tmp/authenticated")
            # Trust the two synthetic public certs in this test container only.
            roots.write_bytes(fixture("cat", "/tmp/right.pem", "/tmp/wrong.pem"))
            if test_tls:
                fixture("touch", "/tmp/mismatch")
                time.sleep(2.25)
                fetch(still, ha, 502)
                fixture("test", "!", "-e", "/tmp/authenticated")
                assert get(f"{HOME}/{b}/status", ha)["online"]
                fixture("unlink", "/tmp/mismatch")
                print("PASS • unknown issuer and wrong serial cannot authenticate the camera, telemetry stays online", flush=True)
            seed_frame("-b")
            if test_tls:
                time.sleep(2.25)
            yield devices
        finally:
            t.compose("down", "--volumes", "--timeout", "5")
            t.ENV.pop("CLAWPRINT_TEST_BUNDLE", None)


def check(a, b, phone, editor, viewer, ha, camera, principals, _):
    other = get(f"{PHONE}/{a}/state", phone)["status"]
    status = get(f"{PHONE}/{b}/state", phone)["status"]
    assert other["cameraPath"].endswith(".m3u8") and "cameraJPEG" not in other["serverFeatures"]
    assert status["online"] and not status["cameraPath"] and "cameraJPEG" in status["serverFeatures"]
    web = get(f"{BROWSER}/{b}/status", editor)
    assert web["framesOnly"] and web["online"] and web["editor"].get("light") is None
    p = web["printer"]
    assert p["right"]["current"] == 204.5 and p["bed"]["current"] == 55
    assert all(p.get(k) is None for k in ("left", "chamber", "doorOpen"))
    unit, = p["units"]
    assert not unit["canDry"] and unit["humidityLevel"] == 3 and "humidity" not in unit
    assert unit["trays"][0]["loaded"]
    home = get(f"{HOME}/{b}/status", ha)
    assert home["framesOnly"] and home["units"][0]["humidityLevel"] == 3
    assert not get(f"{HOME}/{a}/status", ha)["framesOnly"]
    print("PASS • flat single nozzle, one unheated AMS, ordinal humidity and no invented sensors alongside H-series", flush=True)
    for base, headers in [(f"{PHONE}/{b}/camera", phone), (f"{BROWSER}/{b}/camera", viewer),
                          (f"{LIVE}/{b}", ha), (f"{LIVE}/{b}", camera)]:
        fetch(base + "/stream.m3u8", headers, 404)
    fetch(f"{LIVE}/{b}/stream.ts", ha, 404)
    paths = [(status["framePath"], phone), (f"{PHONE}/{b}/snapshot.jpg", phone),
             (f"{BROWSER}/{b}/camera/frame.jpeg", viewer), (f"{BROWSER}/{b}/camera/frame.jpeg", editor),
             (f"{LIVE}/{b}/frame.jpeg", ha), (f"{LIVE}/{b}/frame.jpeg", camera)]
    with ThreadPoolExecutor(12) as pool:
        results = list(pool.map(lambda args: fetch(*args)[0], paths * 2))
    assert len(set(results)) == 1 and results[0].startswith(b"\xff\xd8")
    assert counts() == [1, 1, 1]
    assert fetch(f"{LIVE}/{a}/frame.jpeg", camera)[0] != results[0]
    t.operator("printers", "revoke", b, principals[2])
    fetch(f"{BROWSER}/{b}/camera/frame.jpeg", viewer, 404)
    assert fetch(f"{LIVE}/{b}/frame.jpeg", camera)[0] == results[0]
    print("PASS • twelve scoped readers, one TLS/JPEG session, revocation and an independent RTSP sibling", flush=True)
    until(counts, lambda c: c[0] == 0, "idle JPEG shutdown")
    assert fetch(f"{LIVE}/{b}/frame.jpeg", camera)[0] == results[0]
    assert counts() == [1, 1, 2]
    twin.update("fixture-b", "RUNNING", lights_report=[], mapping=[], ams={"ams": [], "tray_now": "254"})
    until(lambda: get(f"{HOME}/{b}/status", ha), lambda r: r["online"] and r["units"] == [], "no AMS")
    assert not get(f"{BROWSER}/{b}/status", editor)["printer"]["units"]
    assert get(f"{HOME}/{a}/status", ha)["units"]
    print("PASS • removing an AMS keeps the single nozzle online and preserves its neighbor's bays", flush=True)
    print("PASS • frame-only feed retires when idle and reconnects on demand", flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions required")
    first_printer()
    with mixed(test_tls=True) as devices:
        check(*devices)
