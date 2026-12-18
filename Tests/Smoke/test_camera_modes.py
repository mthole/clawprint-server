"""Check unattended camera policy against a disposable idle, busy and paused H2C.

Run this file directly alongside test_viewers.py. The state and connection
checks do not request video. Only inspect a playlist after a whole idle window.
"""
import secrets
import sys
import time
from urllib.parse import urljoin

from test_accounting import report, until
from test_stack import ENV, authorize, code, compose, request, state


def counts():
    raw = compose("exec", "-T", "fixture", "sh", "-ec",
                  "if test -s /tmp/connection-counts; then cat /tmp/connection-counts; else echo 0 0 0; fi")
    active, peak, opened = map(int, raw.split())
    assert peak <= 1, "Overlapping printer camera sessions"
    return active, opened


def check():
    pin, invite = code()
    phone = authorize(pin, invite)

    def phase(expected):
        return until(lambda: state(pin, phone),
                     lambda s: s["online"] and s["printer"]["gcodeState"] == expected,
                     expected)["cameraPath"]

    def warm_playlist():
        playlist = request(pin, master, 200).decode().strip().splitlines()[-1]
        assert playlist.startswith("hls/playlist.m3u8?")
        path = urljoin(master, playlist)
        chunks = [x for x in request(pin, path, 200).decode().splitlines() if x.startswith("segment.ts?")]
        # Several *already available* keyframes distinguish prewarming from a cold open.
        assert len(chunks) > 1
        data = request(pin, urljoin(path, chunks[-1]), 200)
        assert len(data) >= 188 and len(data) % 188 == 0 and data[0] == 0x47
        return path

    master = phase("IDLE")
    until(counts, lambda n: n[0] == 1, "idle prewarm")
    time.sleep(14)
    first = counts()
    assert first[0] == 1
    old = warm_playlist()
    assert first == counts()
    print("PASS • always keeps video ready on an idle printer without a viewer", flush=True)

    # Break only the disposable camera. Leave MQTT and the server up throughout.
    compose("stop", "--timeout", "2", "camera")
    until(counts, lambda n: n[0] == 0, "release after camera loss")
    phase("IDLE")
    time.sleep(9)
    compose("start", "camera")
    until(counts, lambda n: n[0] == 1 and n[1] > first[1], "unattended video recovery")
    time.sleep(14)
    recovered = counts()
    assert recovered[0] == 1
    current = warm_playlist()
    assert current != old and recovered == counts()
    print("PASS • camera returns to a fresh buffered stream after an outage without a viewer", flush=True)

    ENV["CLAWPRINT_CAMERA_MODE"] = "printing"
    compose("up", "-d", "--wait", "--wait-timeout", "90")
    master = phase("IDLE")
    until(counts, lambda n: n[0] == 0, "idle shutdown")
    idle = counts()
    time.sleep(10)
    assert idle == counts()
    report("RUNNING", 72, "Practice")
    phase("RUNNING")
    until(counts, lambda n: n[0] == 1, "printing prewarm")
    time.sleep(7)
    playing = counts()
    assert playing[0] == 1
    report("PAUSE", 72, "Practice")
    phase("PAUSE")
    time.sleep(16)
    assert counts() == playing
    warm_playlist()
    assert counts() == playing
    report("RUNNING", 72, "Practice")
    phase("RUNNING")
    report("FINISH", 72, "Practice")
    phase("FINISH")
    until(counts, lambda n: n[0] == 0, "release after completion")
    time.sleep(5)
    assert counts()[0] == 0
    print("PASS • printing mode opens for a job, stays ready while paused and releases after finish", flush=True)


if __name__ == "__main__":
    if not __debug__:
        sys.exit("This test requires Python assertions")
    ENV.update(CLAWPRINT_CAMERA_MODE="always", CLAWPRINT_TEST_STORAGE="1", CLAWPRINT_RELAY="0")
    try:
        compose("run", "--rm", "--no-deps", "-T", "server", "init", data=secrets.token_hex(4).encode())
        compose("up", "-d", "--wait", "--wait-timeout", "90")
        check()
    finally:
        compose("down", "--volumes", "--timeout", "5")
