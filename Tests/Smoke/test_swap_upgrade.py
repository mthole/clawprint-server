"""Upgrade a simulated server mid-print and confirm a split through its web editor.

Needs the previous and current images. The test uses an invented extrusion
curve, a local mock printer and disposable volumes. No physical commands.
"""
import hashlib
import json
from test_stack import pending_request
import secrets
import time

import test_editors as browser
import test_stack as stack
from test_accounting import BAY, until


def check():
    env, compose = stack.ENV, stack.compose
    current = env.get("CLAWPRINT_IMAGE_TAG", "0.7.0-dev")
    env.update(CLAWPRINT_IMAGE_TAG="0.4.0", CLAWPRINT_TEST_STORAGE="1", CLAWPRINT_USAGE="1", CLAWPRINT_RELAY="0")
    compose("run", "--rm", "--no-deps", "-T", "server", "init", data=secrets.token_hex(4).encode())
    compose("up", "-d", "--wait", "--wait-timeout", "90")
    pin, invitation = stack.code()
    phone = stack.authorize(pin, invitation)
    browser.viewers.pin = pin
    title = "Storage bin"

    def inventory():
        return stack.state(pin, phone).get("filament", {})

    def edit(action, **fields):
        data = dict(action=action, revision=inventory()["revision"], **fields)
        return json.loads(stack.request(pin,"/v1/filament",200,phone,data))

    def report(state, layer):
        browser.update(gcode_state=state, stg_cur=6 if state=="PAUSE" else 0,
                       task_id="87", subtask_name=title, plate_idx=1, mapping=[128 << 8],
                       layer_num=layer, total_layer_num=523, mc_percent=100 if state=="FINISH" else 51,
                       print_error=0, hms=[])

    def upload(receipt):
        outcome = compose("exec","-T","server","/app/entrypoint","usage",data=json.dumps([receipt]).encode())
        assert b"Verified" in outcome

    until(inventory,lambda f:f.get("trackingReady"),"fresh roll estimates")
    edit("deduct", enabled=True)
    details = dict(material="PETG",color="DEE2E5FF",capacity=1000)
    first = edit("save",bay=BAY,name="First roll",grams=310,**details)["rolls"][BAY]["id"]
    # A viewer paired with an old build must remain a viewer.
    session = stack.operator("web","--code").decode()
    cookie = browser.fetch("/watch/login",browser.origin,204,{"code":session})[1].getheader("Set-Cookie")
    reader = {"Cookie":cookie.split(";")[0]}
    report("RUNNING",1)
    q = until(lambda:pending_request(),
              lambda r:r and r.get("task")=="87","initial receipt request")
    receipt = dict(jobHash=hashlib.sha256(title.encode()).hexdigest(), plate=1,
                   sliced=q["start"], layers=523, total=447.95, filaments={"1":447.95})
    upload(receipt)
    browser.wait(reader,lambda s:s.get("supply",{}).get("status")=="short")
    report("PAUSE",183)
    until(inventory,lambda f:BAY not in f["rolls"],"outgoing roll in storage")
    report("RUNNING",184)
    until(lambda:stack.state(pin, phone),lambda s:s["printer"]["gcodeState"]=="RUNNING","resume")
    new = edit("save",bay=BAY,name="Refill",grams=350,**details)["rolls"][BAY]["id"]
    assert first != new
    # Recreate the relay and its camera sidecar. Keep the printer running.
    env.update(CLAWPRINT_IMAGE_TAG=current)
    compose("up","-d","--wait","--wait-timeout","90","--no-deps","server","camera")
    view = browser.wait(reader,lambda s:s.get("online"))
    assert view["printer"]["state"]=="RUNNING"
    assert view["access"]=="viewer" and "editor" not in view
    until(inventory,lambda f:f["trackingReady"],"upgraded inventory")
    reobserved = until(pending_request, lambda r: r and r.get("ticket"),
                       "re-observed original job bound to a printer")
    ticket = reobserved.pop("ticket")
    assert reobserved == q
    assert all(ticket.get(k) for k in ("printer", "generation", "requestID"))
    assert inventory()["rolls"][BAY]["grams"] == 350 and "replacement" not in inventory()
    print("PASS • previous viewer, phone and uncharged replacement survive mid-print upgrade",flush=True)

    curve = [round(i*248.2818/182,4) for i in range(183)]
    curve += [round(249.0068+(447.95-249.0068)*i/340,4) for i in range(341)]
    upload(dict(receipt,cumulative=curve))
    expected = 350 - (447.95 - (curve[182]+curve[183])/2)
    split = until(inventory,lambda f:"replacement" in f,"layer estimate")["replacement"]
    assert split["bay"]==BAY and split["layer"]==183 and not split["applied"]
    assert abs(split["remaining"]-(350-expected)) < 0.001
    editor = browser.sign_in(True)
    proposal = browser.prepare(editor,"save",unit=128,slot=1,name="Refill",
                               capacity=1000,grams=350,fromRunoutLayer=183)
    assert not inventory()["replacement"]["applied"]
    headers = {**browser.origin, **browser.marker, **editor}
    browser.fetch("/watch/edit/confirm",headers,200,proposal)
    browser.fetch("/watch/edit/confirm",headers,409,proposal)
    saved = inventory()
    assert saved["replacement"]["applied"] and saved["rolls"][BAY]["grams"]==350
    assert [(r["id"],r["grams"]) for r in saved["stored"]] == [(first,0)]
    print("PASS • editor confirmation binds the correct new roll and closes the spent roll",flush=True)

    compose("restart","server")
    compose("up","-d","--wait","--wait-timeout","90","--no-deps","server","camera")
    browser.wait(editor,lambda s:s.get("editor",{}).get("replacement",{}).get("applied"))
    report("FINISH",523)
    until(inventory,lambda f:abs(f["rolls"][BAY]["grams"]-expected)<0.001,"tail debit")
    time.sleep(4)
    final = inventory()
    assert final["rolls"][BAY]["id"] == new and "replacement" not in final
    assert abs(final["rolls"][BAY]["grams"]-expected)<0.001
    debits = [r for r in final["history"] if r.get("roll")==new and r.get("delta",0)<0]
    assert len(debits)==1 and not any(r.get("review") for r in final["history"])
    assert browser.status(reader)["printer"]["units"][1]["trays"][0]["percent"]==15
    print("PASS • restart and repeated finish debit only the post-swap portion once",flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions are required")
    try:
        check()
    finally:
        stack.compose("down","--volumes","--timeout","5")
