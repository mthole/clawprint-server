"""Optional Docker upgrade test. Uses a fresh Compose project and throwaway volumes."""
import argparse
import json
import secrets
from test_stack import ENV, authorize, code, compose, request, state


def check_upgrade(previous):
    current_image = ENV.get("CLAWPRINT_IMAGE_TAG", "0.7.1")
    ENV.update(CLAWPRINT_IMAGE_TAG=previous, CLAWPRINT_RELAY="1")
    compose("run", "--rm", "--no-deps", "-T", "server", "init", data=secrets.token_hex(4).encode())
    compose("up", "-d", "--wait", "--wait-timeout", "90")
    pin, invitation = code()
    token = authorize(pin, invitation)
    before = state(pin, token)
    assert ("notificationRelay" in before["serverFeatures"]) == (previous == "0.2.0")
    assert ("notificationRelay:clawprint-push.crashprone.com" in before["serverFeatures"]) == (previous in ("0.2.1", "0.3.0", "0.3.1", "0.4.0", "0.5.0", "0.6.0", "0.7.0"))
    path = before["cameraPath"]
    # This is the same down (no -v) and start performed in the upgrade guide.
    compose("down", "--timeout", "5")
    ENV.update(CLAWPRINT_IMAGE_TAG=current_image, CLAWPRINT_RELAY="1")
    compose("up", "-d", "--wait", "--wait-timeout", "90")
    current = state(pin, token)
    assert "notificationRelay" not in current["serverFeatures"]
    assert "notificationRelay:clawprint-push.crashprone.com" in current["serverFeatures"] and "push" not in current["serverFeatures"]
    assert current["cameraPath"] == path
    assert bool(before.get("supportsAlertOptions")) == (previous in ("0.6.0", "0.7.0"))
    assert current["supportsAlertOptions"]
    assert json.loads(request(pin, "/v1/notification-options", 200, token, {})) == {"muted": []}
    config = json.loads(request(pin, "/v1/relay", 200, token))
    assert not config["enabled"]
    request(pin, "/v1/relay/test", 409, token, {})
    print("PASS • old phone and TLS identity survive upgrade. Notifications remain off", flush=True)
    ENV.update(CLAWPRINT_RELAY="0")
    compose("up", "-d", "--wait", "--wait-timeout", "90", "--force-recreate")
    assert "notificationRelay:clawprint-push.crashprone.com" not in state(pin, token)["serverFeatures"]
    request(pin, "/v1/relay", 404, token)
    assert not state(pin, token).get("supportsAlertOptions")
    request(pin, "/v1/notification-options", 404, token, {})
    print("PASS • host-wide local-only setting removes the opt-in endpoint", flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("This test requires assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--from-version", choices=["0.1.0", "0.2.0", "0.2.1", "0.3.0", "0.3.1", "0.4.0", "0.5.0", "0.6.0", "0.7.0"], default="0.1.0")
    args = parser.parse_args()
    try:
        check_upgrade(args.from_version)
    finally:
        compose("down", "--volumes", "--timeout", "5")
