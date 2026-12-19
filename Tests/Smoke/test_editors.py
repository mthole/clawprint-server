"""Exercise actual browser endpoints over TLS, only against a disposable printer."""
import json
import secrets
import time
import test_stack as stack
import test_viewers as viewers

fetch = viewers.fetch
compose = stack.compose
operator = stack.operator
origin = {"Content-Type":"application/json", "Origin":stack.BASE}
marker = {"X-Clawprint-Editor":"1"}


def status(headers):
    return json.loads(fetch("/watch/status",headers)[0])


def sign_in(edit=False):
    code = operator("web", *(["--edit"] if edit else []), "--code").decode()
    payload = {"code":code,"role":"editor" if edit else "viewer"}
    wrong = dict(payload, role="viewer" if edit else "editor")
    fetch("/watch/login",origin,401,wrong)
    cookie = fetch("/watch/login",origin,204,payload)[1].getheader("Set-Cookie")
    fetch("/watch/login",origin,401,payload)
    return {"Cookie":cookie.split(";")[0]}


def update(**values):
    data = dict(gcode_state="RUNNING",lights_report=[dict(node="chamber_light",mode="off")],
                hms=[dict(attr=402691840,code=196609)])
    data.update(values)
    compose("exec","-T","fixture","python3","-c",
            'from pathlib import Path;import sys;p=Path("/tmp/update");'
            'p.write_bytes(sys.stdin.buffer.read());p.replace("/tmp/report-override.json")',
            data=json.dumps(data).encode())


def wait(headers, condition):
    for _ in range(60):
        current = status(headers)
        if condition(current):
            return current
        time.sleep(.25)
    raise AssertionError("Expected a new simulated printer report")


def prepare(headers, operation, want=200, **changes):
    write = {**headers,**origin,**marker}
    settings = status(headers)["editor"]
    body = dict(operation=operation,version=settings["version"],revision=settings["revision"])
    data = fetch("/watch/edit/prepare",write,want,{**body,**changes})[0]
    return {"id":json.loads(data)["id"]} if want==200 else None


def check():
    viewers.pin, invitation = stack.code()
    phone = stack.authorize(viewers.pin,invitation)
    reader, editor, other = sign_in(), sign_in(True), sign_in(True)
    update()
    wait(editor,lambda d:d.get("alerts") and d.get("editor"))
    v = status(reader)
    assert v["access"]=="viewer" and "editor" not in v
    assert "edit" not in v["printer"]["units"][1]["trays"][0]
    assert status(editor)["editor"]["controls"]
    assert not any(f in str(status(editor)) for f in ["apiToken","jobFile","taskID","cameraPath","history"])
    for h in [reader,editor,other]:
        fetch("/v1/state",h,401)
        for path in ["/v1/commands","/v1/filament","/v1/alerts"]:
            fetch(path,h,401,{})
    write = {**editor,**origin,**marker}
    for path in ["prepare","confirm","alerts"]:
        for wrong in [{**origin,**marker}, {**origin,**reader,**marker}, {**editor,**origin},
                      {**editor,**marker}, dict(write,Origin="https://example.invalid"),
                      {**write,"Content-Type":"text/plain"}]:
            fetch("/watch/edit/"+path,wrong,403,{})
    for operation in ["pushAll","deduct","drying","queueProfile","setMaterial"]:
        prepare(editor,operation,400)
    print("PASS • only scoped HTTPS editor requests can reach the command allowlist",flush=True)

    item = status(editor)["alerts"][0]
    assert not item["dismissed"]
    fetch("/watch/edit/alerts",write,204,{"id":item["id"],"dismissed":True})
    assert status(reader)["alerts"][0]["dismissed"]
    assert stack.state(viewers.pin,phone)["printerAlerts"][0]["dismissed"]
    stack.request(viewers.pin,"/v1/alerts",204,phone,{"id":item["id"],"dismissed":False})
    assert not status(other)["alerts"][0]["dismissed"]
    update(hms=[])
    wait(reader,lambda d:not d["alerts"])
    update()
    assert wait(reader,lambda d:d["alerts"])["alerts"][0]["id"]!=item["id"]
    fetch("/watch/edit/alerts",write,409,{"id":item["id"],"dismissed":True})
    print("PASS • shared dismissal, phone restore, recurrence and stale alert refusal",flush=True)

    pause = prepare(editor,"pause")
    fetch("/watch/edit/confirm",{**other,**origin,**marker},409,pause)
    version = status(editor)["editor"]["version"]
    update(task_id="43")
    wait(editor,lambda d:d["editor"]["version"]!=version)
    fetch("/watch/edit/confirm",write,409,pause)
    prepare(editor,"resume",409)
    prepare(editor,"startDrying",409,temperature=85,hours=3,unit=0)
    prepare(editor,"startDrying",409,temperature=55,hours=3,unit=129)
    prepare(editor,"stopDrying",409,unit=128)
    prepare(editor,"save",409,unit=0,slot=1,name="Tagged",capacity=1000,grams=900)
    prepare(editor,"save",409,unit=128,slot=1,name="Too much",capacity=750,grams=800)
    change = dict(unit=128,slot=1,name="Black PETG",capacity=1000,grams=350)
    save = prepare(editor,"save",**change)
    simultaneous = prepare(other,"save",**change)
    fetch("/watch/edit/confirm",write,200,save)
    fetch("/watch/edit/confirm",{**origin,**other,**marker},409,simultaneous)
    assert status(reader)["printer"]["units"][1]["trays"][0]["grams"]==350
    print("PASS • stale job, tray validation, concurrent edit and AMS limits",flush=True)

    def send(action,**values):
        ticket = prepare(editor,action,**values)
        fetch("/watch/edit/confirm",write,202,ticket)
        fetch("/watch/edit/confirm",write,409,ticket)
        time.sleep(3.1)

    send("pause")
    update(gcode_state="PAUSE")
    wait(editor,lambda d:d["printer"]["state"]=="PAUSE")
    send("resume")
    send("stop")
    send("light",on=True)
    send("startDrying",unit=128,temperature=65,hours=4)
    update(ams={"tray_exist_bits":"10000","ams":[{"id":128,"dry_time":240,
        "dry_setting":{"dry_temperature":65,"dry_duration":4},"tray":[
        {"id":0,"tray_type":"PETG","tray_color":"DEE2E5FF","remain":-1,"tag_uid":"0"*16,"tray_uuid":"0"*32}]}]})
    wait(editor,lambda d:any(u.get("drying") for u in d["printer"]["units"]))
    send("stopDrying",unit=128)
    update(gcode_state="IDLE")
    wait(editor,lambda d:d["editor"]["profiles"])
    profile = status(editor)["editor"]["profiles"][0]["code"]
    send("material",unit=128,slot=1,profile=profile,color="aa22ff")
    # Idle AMS 2 Pro without a saved cycle. A hardware change after
    # preview must revoke the ticket, even if all the trays stay the same.
    def idle_ams(model):
        update(gcode_state="IDLE", hms=[], fun2="20", ams={
            "tray_exist_bits":"1", "ams":[{
                "id":"0", "info":model, "dry_time":0, "dry_sf_reason":[],
                "dry_setting":{"dry_temperature":-1,"dry_duration":-1},
                "humidity_raw":25, "tray":[{"id":0,"tray_type":"PLA","tray_color":"0F9085FF"}],
            }],
        })
    idle_ams("11001E03")
    wait(editor, lambda d: len(d["printer"]["units"]) == 1 and d["printer"]["units"][0]["canDry"])
    assert stack.state(viewers.pin, phone)["printer"]["ams"][0]["supportsDrying"]
    ticket = prepare(editor, "startDrying", unit=0, temperature=45, hours=4)
    idle_ams("11001E02")
    wait(editor, lambda d: not d["printer"]["units"][0]["canDry"])
    fetch("/watch/edit/confirm", write, 409, ticket)
    prepare(editor, "startDrying", 409, unit=0, temperature=45, hours=4)
    print("PASS • switching an idle Pro to AMS Lite revokes the heating confirmation", flush=True)

    sent = [json.loads(line) for line in compose("exec","-T","fixture","cat","/tmp/test-commands.jsonl").splitlines()]
    assert [c["command"] for c in sent] == ["pause","resume","stop","ledctrl","ams_filament_drying",
                                            "ams_filament_drying","ams_filament_setting"]
    assert sent[3]["led_mode"]=="on" and sent[4]["temp"]==65 and sent[4]["duration"]==4
    assert sent[4]["ams_id"]==sent[5]["ams_id"]==128 and sent[5]["mode"]==0
    assert sent[6]["tray_color"]=="AA22FFFF" and sent[6]["ams_id"]==128
    print("PASS • each confirmed action reached the fixture once with the right units and values",flush=True)

    fetch("/watch/logout",{**other,**origin},204,{})
    fetch("/watch/status",other,401)
    ticket = prepare(editor,"light",on=True)
    who = [s.split()[0] for s in operator("viewers").decode().splitlines() if s.startswith("editor-")]
    assert len(who)==1
    operator("viewers","revoke",who[0])
    fetch("/watch/status",editor,401)
    fetch("/watch/edit/confirm",write,403,ticket)
    assert status(reader)["access"]=="viewer"
    print("PASS • editor revocation cancels pending changes and leaves viewers connected",flush=True)


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("Assertions are required")
    stack.ENV.update(CLAWPRINT_CONTROLS="1",CLAWPRINT_TEST_COMMANDS="1",CLAWPRINT_TEST_STORAGE="1")
    try:
        compose("run","--rm","--no-deps","-T","server","init",data=secrets.token_hex(4).encode())
        compose("up","-d","--wait","--wait-timeout","90")
        check()
    finally:
        compose("down","--volumes","--timeout","5")
