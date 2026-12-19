"""Exercise both setup clients on a disposable, private two-printer installation."""
import json
import secrets
import time
from concurrent.futures import ThreadPoolExecutor

import test_stack as stack
import test_viewers as web
import test_editors as editors
from test_multiple import get, PHONE, BROWSER, hash_id
from test_accounting import until


def start():
    assert stack.PROJECT.startswith("clawprint-test-") and stack.HOST == "127.0.0.1"
    stack.ENV.update(COMPOSE_PROFILES="twin", CLAWPRINT_RELAY="0")
    code = secrets.token_hex(4)
    stack.compose("run", "--rm", "--no-deps", "-T", "server", "init", data=secrets.token_hex(4).encode())
    stack.compose("run", "--rm", "--no-deps", "-T", "--entrypoint", "/app/entrypoint",
                  "fixture-b", "init", data=code.encode())
    stack.compose("up", "-d", "--wait", "--wait-timeout", "90")
    web.pin, invite = stack.code()
    token = stack.authorize(web.pin, invite)
    phone = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
    listing = get(PHONE, phone)
    assert listing["setupAccess"] == "operatorOnly"
    stack.operator("printers", "admin", hash_id(token), "on")
    assert get(PHONE, phone)["setupAccess"] == "owner"
    addr = stack.compose("exec", "-T", "fixture-b", "python3", "-c",
                         "import socket;print(socket.gethostbyname('fixture-b'))").decode().strip()
    return phone, listing["instance"], dict(name="Studio H2C", host=addr, serial="EXAMPLEH2C00002", code=code)


def confirm(phone, browser, instance):
    body = {"X-Clawprint-Setup": instance}
    owner, target = {**phone, **body}, {**browser, **body}
    request = BROWSER + "/setup/request"
    target["X-Clawprint-Setup-Session"] = get(BROWSER, browser)["setupSession"]
    web.fetch(request, {**target, "Origin": "https://wrong.invalid"}, 403, {})
    web.fetch(request, {**target, "X-Clawprint-Setup": "0" * 36}, 409, {})
    code = json.loads(web.fetch(request, target, 200, {})[0])["code"]
    assert len(code) == 8
    web.fetch(BROWSER + "/setup/approve", target, 403, {"code": code})
    web.fetch(PHONE + "/setup/approve", owner, 200, {"code": code})
    web.fetch(PHONE + "/setup/approve", owner, 409, {"code": code})
    assert get(BROWSER, browser)["setupAccess"] == "approved"
    stale = target["X-Clawprint-Setup-Session"]
    target["X-Clawprint-Setup-Session"] = get(BROWSER, browser)["setupSession"]
    assert stale != target["X-Clawprint-Setup-Session"]
    web.fetch(BROWSER + "/setup/add", {**target, "X-Clawprint-Setup-Session": stale}, 409, {})
    return owner, target


def check(via):
    phone, instance, printer = start()
    browser = {**editors.origin, **editors.sign_in()}
    unrelated = {**editors.origin, **editors.sign_in(True)}
    assert get(BROWSER, browser)["setupAccess"] == "request"
    untrusted = {**unrelated, "X-Clawprint-Setup": instance}
    untrusted["X-Clawprint-Setup-Session"] = get(BROWSER, unrelated)["setupSession"]
    web.fetch(BROWSER + "/setup/add", untrusted, 403, printer)
    owner, approved = confirm(phone, browser, instance)
    add, headers = (BROWSER, approved) if via == "browser" else (PHONE, owner)
    add += "/setup/add"
    for host in ["127.0.0.1", "8.8.8.8", "192.168.1.1:8443"]:
        web.fetch(add, headers, 400, dict(printer, host=host))
    web.fetch(add, headers, 409, dict(printer, serial="EXAMPLEH2C00001"))
    web.fetch(add, headers, 502, dict(printer, code="WRONG123"))
    assert len(get(PHONE, phone)["printers"]) == 1
    previous = stack.compose("ps", "-q", "server")
    with ThreadPoolExecutor(max_workers=2) as pool:
        future = pool.submit(web.fetch, add, headers, 201, printer)
        assert get(PHONE, phone)["printers"][0]["legacy"]
        response = future.result()[0]
    assert stack.compose("ps", "-q", "server") == previous
    uid = json.loads(response)["id"]
    assert list(json.loads(response)) == ["id"]
    result = until(lambda: get(PHONE, phone), lambda r: len(r["printers"]) == 2 and
                   all(p["online"] for p in r["printers"]), "live registration")
    assert uid == result["printers"][1]["id"]
    assert not any(result["printers"][1][k] for k in ("writable","controls","usage"))
    assert all(printer[k] not in str(result) for k in ("code","host","serial"))
    web.fetch(add, headers, 409, printer)
    assert get(BROWSER, browser)["printers"][1]["id"] == uid
    assert len(get(BROWSER, unrelated)["printers"]) == 1
    web.fetch(f"{BROWSER}/{uid}/status", unrelated, 404)
    web.fetch(f"{PHONE}/{uid}/commands", owner, 403, {})
    # Changing the shared display needs setup authority and a current grant.
    # The printer itself stays view-only, including when offline.
    path, view = f"{PHONE}/{uid}/personality", f"{BROWSER}/{uid}/personality"
    old = get(path, phone)
    target = {**phone, "X-Clawprint-Target": old["target"]}
    pack = dict(name="Sprout", welcome="Hi", adhesion="Hello", camera="Oh", finished="Hooray")
    select = {"quiet":False, "pack":pack}
    assert "pack" not in old and "target" not in get(view, browser)
    web.fetch(view, unrelated, 404)
    web.fetch(path, {}, 401)
    web.fetch(path, phone, 409, select)
    web.fetch(path, {**target, **editors.origin}, 403, select)
    web.fetch(path, target, 400, {})
    web.fetch(path, target, 400, dict(select, quiet=True))
    web.fetch(path, target, 400, dict(select, pack=dict(pack, rgba="AAAA")))
    primary = result["printers"][0]["id"]
    web.fetch(f"{PHONE}/{primary}/personality", target, 409, select)
    web.fetch(path, target, 200, select)
    web.fetch(path, target, 409, {"quiet":True})
    saved = get(view, browser)
    assert saved["pack"] == pack and "target" not in saved and saved["revision"] != old["revision"]
    assert "pack" not in get(f"{PHONE}/{primary}/personality", phone)
    updated = get(PHONE, phone)["printers"][1]
    assert updated["personality"] == dict(name=pack["name"], revision=saved["revision"])
    assert "finished" not in str(updated["personality"])
    assert not any(updated[k] for k in ("writable","controls","usage"))
    time.sleep(4)
    for route, auth in ((PHONE, phone), (BROWSER, browser)):
        frame = web.fetch(f"{route}/{uid}/camera/frame.jpeg", auth)[0]
        assert frame.startswith(b"\xff\xd8") and len(frame) > 1000
    stack.compose("restart", "server")
    stack.compose("up", "-d", "--wait", "--wait-timeout", "90")
    assert get(BROWSER, browser)["setupAccess"] == "approved"
    assert get(PHONE, phone)["printers"][1]["id"] == uid
    assert get(view, browser) == saved
    viewer = get(BROWSER, browser)["setupClient"]
    stack.operator("printers", "grant", uid, viewer)
    stack.operator("printers", "revoke", uid, viewer)
    web.fetch(view, browser, 404)
    latest = get(path, phone)
    current = {**phone, "X-Clawprint-Target": latest["target"]}
    web.fetch(path, current, 200, {"quiet":True})
    assert "pack" not in get(path, phone)
    web.fetch(f"{BROWSER}/{uid}/status", browser, 404)
    assert get(BROWSER, browser)["setupAccess"] == "approved"
    assert len(get(PHONE, phone)["printers"]) == 2
    stack.operator("printers", "admin", get(PHONE, phone)["setupClient"], "off")
    assert get(BROWSER, browser)["setupAccess"] == "request"
    web.fetch(f"{BROWSER}/{uid}/status", browser, 404)
    web.fetch(path, current, 403, select)
    assert "target" not in get(path, phone)
    web.fetch(add, headers, 409 if via == "browser" else 403, dict(printer, serial="EXAMPLEH2C00003"))
    print("PASS", via, "live registration, read-only camera, approval, restart and revocation", flush=True)


if __name__ == "__main__":
    for source in ("browser", "phone"):
        try:
            check(source)
        finally:
            stack.compose("down", "--volumes", "--remove-orphans")
