"""Optional Docker upgrade test. Uses a fresh Compose project and throwaway volumes."""
import json
import secrets
from test_stack import ENV, authorize, code, compose, request, state


def check_upgrade():
    ENV.update(CLAWPRINT_IMAGE_TAG="0.1.0", CLAWPRINT_RELAY="0")
    compose("run", "--rm", "--no-deps", "-T", "server", "init", data=secrets.token_hex(4).encode())
    compose("up", "-d", "--wait", "--wait-timeout", "90")
    pin, invitation = code()
    token = authorize(pin, invitation)
    before = state(pin, token)
    assert "notificationRelay" not in before["serverFeatures"]
    path = before["cameraPath"]
    # This is the same down (no -v) and start performed in the upgrade guide.
    compose("down", "--timeout", "5")
    ENV.update(CLAWPRINT_IMAGE_TAG="0.2.0", CLAWPRINT_RELAY="1")
    compose("up", "-d", "--wait", "--wait-timeout", "90")
    current = state(pin, token)
    assert "notificationRelay" in current["serverFeatures"] and "push" not in current["serverFeatures"]
    assert current["cameraPath"] == path
    config = json.loads(request(pin, "/v1/relay", 200, token))
    assert not config["enabled"]
    request(pin, "/v1/relay/test", 409, token, {})
    print("PASS • old phone and TLS identity survive upgrade. Notifications remain off", flush=True)
    ENV.update(CLAWPRINT_RELAY="0")
    compose("up", "-d", "--wait", "--wait-timeout", "90", "--force-recreate")
    assert "notificationRelay" not in state(pin, token)["serverFeatures"]
    request(pin, "/v1/relay", 404, token)
    print("PASS • host-wide local-only setting removes the opt-in endpoint", flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("This test requires assertions")
    try:
        check_upgrade()
    finally:
        compose("down", "--volumes", "--timeout", "5")
