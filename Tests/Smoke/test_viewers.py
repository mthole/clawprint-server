"""Exercise one shared camera with phones, browsers and a camera-only client."""
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.client
import json
import secrets
import ssl
import time
import urllib.parse
from test_stack import BASE, HOST, PORT, authorize, code, compose, operator, request, state


def fetch(path, headers, expected=200, payload=None):
    c = http.client.HTTPSConnection(HOST, PORT, context=ssl._create_unverified_context(), timeout=16)
    try:
        c.connect()
        assert hashlib.sha256(c.sock.getpeercert(True)).hexdigest() == pin
        c.request("GET" if payload is None else "POST", path,
                  None if payload is None else json.dumps(payload), headers)
        r = c.getresponse()
        assert r.status == expected, (path.split("?")[0].split("/")[1], expected, r.status)
        return r.read(), r
    finally:
        c.close()


def counts():
    return list(map(int, compose("exec", "-T", "fixture", "cat", "/tmp/connection-counts").split()))


def check():
    global pin
    pin, invitation = code()
    phone = authorize(pin, invitation)
    original = state(pin, phone)
    page = fetch("/", {})[0]
    assert b"Clawprint" in page
    # The sign-in page and signed-in masthead share the iPhone artwork.
    assert page.count(b'src="/apple-touch-icon.png"') == 2
    assert b'rel="apple-touch-icon"' in page and b'href="/favicon.ico"' in page
    icon, png = fetch("/apple-touch-icon.png", {})
    assert png.getheader("Content-Type") == "image/png"
    assert icon.startswith(b"\x89PNG\r\n\x1a\n") and icon[16:24] == b"\x00\x00\x00\xb4" * 2
    favicon, ico = fetch("/favicon.ico", {})
    assert ico.getheader("Content-Type") == "image/vnd.microsoft.icon"
    assert favicon[:4] == b"\x00\x00\x01\x00"
    entries = int.from_bytes(favicon[4:6], "little")
    assert {favicon[6+16*i] for i in range(entries)} >= {16, 32}
    print("PASS • dashboard artwork, home screen and browser icons", flush=True)
    assert len(fetch("/hls.light.min.js", {})[0]) > 100000
    fetch("/watch/status", {}, 401)
    login = {"Content-Type": "application/json", "Origin": BASE}
    browser_code = operator("web","--code").decode()
    assert len(browser_code) == 12
    request(pin, "/pair", 401, payload={"invite":browser_code})
    payload = {"code":browser_code}
    fetch("/watch/login",dict(login,Origin="https://wrong.invalid"),403,payload)
    _, response = fetch("/watch/login",login,204,payload)
    fetch("/watch/login",login,401,payload)
    cookie = response.getheader("Set-Cookie")
    assert all(flag in cookie for flag in ["Secure","HttpOnly","SameSite=Strict","Path=/","Max-Age=2592000"])
    web = {"Cookie":cookie.split(";")[0]}
    session = web["Cookie"].split("=")[1]
    request(pin, "/v1/state", 401, session)
    data = json.loads(fetch("/watch/status",web)[0])
    assert data["printer"]["job"]=="Window planter"
    assert [len(u["trays"]) for u in data["printer"]["units"]] == [4,1]
    assert not any(k in str(data) for k in ["cameraPath","taskID","jobFile","accessCode","activityChannel"])
    edit_code = operator("web","--edit","--code").decode()
    editor_cookie = fetch("/watch/login",login,204,{"role":"editor","code":edit_code})[1].getheader("Set-Cookie")
    editor = {"Cookie":editor_cookie.split(";")[0]}
    details = json.loads(fetch("/watch/status",editor)[0])
    assert details["access"] == "editor" and not details["editor"]["controls"]
    proposal = {k: details["editor"][k] for k in ("version","revision")}
    reason = fetch("/watch/edit/prepare",{**login,**editor,"X-Clawprint-Editor":"1"},409,
                   {**proposal,"operation":"pause"})[0]
    assert b"controls are disabled" in reason
    fetch("/watch/logout",dict(login,**editor),204,{})
    fetch("/watch/status",editor,401)
    print("PASS • pairing an editor preserves the server’s printer control opt-in", flush=True)
    password = operator("camera","lab","--password").decode()
    assert len(password)==64 and password not in operator("viewers").decode()
    camera = {"Authorization":"Basic "+base64.b64encode(("lab:"+password).encode()).decode()}
    fetch("/watch/status", camera, 401)
    fetch("/live/stream.m3u8", web, 401)
    fetch("/live/stream.ts", web, 401)
    fetch("/watch/camera/stream.ts", web, 404)
    request(pin, "/v1/state", 401, password)
    credential = operator("homeassistant","test").decode().strip()
    assert credential.startswith("clawprint:ha1:")
    info = json.loads(base64.urlsafe_b64decode(credential.split(":")[-1]))
    assert info["pin"] == pin and info["origin"] == BASE and info["name"] == "test"
    assert info["key"] not in operator("viewers").decode()
    ha = {"Authorization": "Bearer ha.test." + info["key"]}
    status = json.loads(fetch("/ha/status",ha)[0])
    assert status["schema"] == 1 and status["online"] and status["camera"]
    assert [len(u["spools"]) for u in status["units"]] == [4,1]
    assert not any(k in str(status) for k in ["Window planter","cameraPath","jobName","taskID","activityChannel"])
    for other in (camera,web,{}):
        fetch("/ha/status",other,401)
    for h in (camera, web, ha):
        fetch("/v1/state",h,401)
        for path in ("/v1/filament","/v1/commands","/v1/relay/test"):
            fetch(path,h,401,{})
    fetch("/live/api/streams", camera,404)
    print("PASS • browser, camera and phone permissions are separate",flush=True)

    readers=[(original["cameraPath"],{}),("/watch/camera/stream.m3u8",web),
             ("/live/stream.m3u8",camera),("/live/stream.m3u8",ha)]
    def start(reader):
        path, h = reader
        uri = fetch(path,h)[0].decode().strip().splitlines()[-1]
        assert uri.startswith("hls/playlist.m3u8?")
        return urllib.parse.urljoin(path,uri), h

    def segment(reader):
        path,h = reader
        manifest = fetch(path,h)[0].decode()
        line = next(item for item in manifest.splitlines() if item.startswith("segment.ts?"))
        data = fetch(urllib.parse.urljoin(path,line),h)[0]
        assert len(data)>376 and len(data)%188==0 and data[0]==0x47
        return line, data

    with ThreadPoolExecutor(6) as jobs:
        playlists = list(jobs.map(start, readers))
        base = playlists[0][0].split("?")[-1]
        assert all(p.endswith("?"+base) for p,_ in playlists), "Each client created a private upstream playlist"
        first = list(jobs.map(segment,playlists))
        assert all(f==first[0] for f in first), "Different data for the same segment"
        line,video = first[0]
        snaps=list(jobs.map(lambda _:fetch("/live/frame.jpeg",camera)[0],range(3)))
        assert all(item==snaps[0] and item.startswith(b"\xff\xd8") for item in snaps)
        assert counts()==[1,1,1], "Expected one H2C connection"
        time.sleep(1.5)
        for path,h in playlists:
            lines=fetch(path,h)[0].decode().strip().splitlines()
            assert lines[-1]!=line and len(lines)>6
            assert fetch(urllib.parse.urljoin(path,line),h)[0]==video
    assert counts()==[1,1,1]
    print("PASS • one H2C connection, one advancing playlist, identical retryable segments and stills",flush=True)

    # A continuous MPEG-TS client should get exactly the same bytes as HLS
    # and lose access mid-response when an operator revokes its account.
    c = http.client.HTTPSConnection(HOST, PORT, context=ssl._create_unverified_context(), timeout=10)
    try:
        c.connect()
        assert hashlib.sha256(c.sock.getpeercert(True)).hexdigest() == pin
        password2 = operator("camera","decoder","--password").decode()
        decoder = {"Authorization":"Basic "+base64.b64encode(("decoder:"+password2).encode()).decode()}
        c.request("GET", "/live/stream.ts",headers=decoder)
        response = c.getresponse()
        assert response.status == 200 and response.getheader("Content-Type")=="video/mp2t"
        # Compare one complete video segment without relying on HTTP chunk boundaries.
        prefix = response.read(188*10)
        assert prefix.startswith(b"\x47") and len(prefix)==1880
        path, h = playlists[0]
        sources = [row for row in fetch(path,h)[0].decode().splitlines() if row.startswith("segment.ts?")]
        candidates = (fetch(urllib.parse.urljoin(path,row),h)[0] for row in reversed(sources))
        chunk = next(part for part in candidates if part.startswith(prefix))
        assert prefix+response.read(len(chunk)-len(prefix))==chunk
        assert response.read(188)[0]==0x47
        assert counts()==[1,1,1]
        operator("viewers","revoke","camera-decoder")
        start = time.monotonic()
        while response.read(4096):
            assert time.monotonic()-start < 5, "Camera stream was not revoked"
        fetch("/live/stream.ts",decoder,401)
    finally:
        c.close()
    print("PASS • continuous camera response shares HLS bytes and ends on revocation",flush=True)
    for _ in range(40):
        if counts()[0]==0: break
        time.sleep(.5)
    assert counts()==[0,1,1], "An idle feed kept the H2C busy"
    print("PASS • last viewer leaving releases the upstream camera",flush=True)

    compose("restart","server")
    compose("up","-d","--wait","--wait-timeout","60")
    fetch("/watch/status",web)
    fetch("/live/frame.jpeg",camera)
    assert json.loads(fetch("/ha/status",ha)[0])["instance"] == status["instance"]
    assert fetch("/live/frame.jpeg",ha)[0].startswith(b"\xff\xd8")
    operator("viewers","revoke","ha-test")
    fetch("/ha/status",ha,401)
    fetch("/live/frame.jpeg",ha,401)
    fetch("/watch/logout",dict(login,**web),204,{})
    fetch("/watch/status",web,401)
    operator("viewers","revoke","camera-lab")
    fetch("/live/frame.jpeg",camera,401)
    fetch(urllib.parse.urljoin(playlists[2][0],line),camera,401)
    assert state(pin,phone)["cameraPath"]==original["cameraPath"]
    code2 = operator("web","--code").decode()
    res = fetch("/watch/login",login,204,{"code":code2})[1]
    other = {"Cookie":res.getheader("Set-Cookie").split(";")[0]}
    viewer_id = operator("viewers").decode().split()[0]
    assert viewer_id.startswith("web-")
    operator("viewers","revoke",viewer_id)
    fetch("/watch/status",other,401)
    fetch("/watch/camera/stream.m3u8",other,401)
    assert len(operator("devices").splitlines())==1
    print("PASS • restart, sign out, viewer revocation and phone continuity",flush=True)


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("Assertions are required")
    try:
        compose("run","--rm","--no-deps","-T","server","init",data=secrets.token_hex(4).encode())
        compose("up","-d","--wait","--wait-timeout","90")
        check()
    finally:
        compose("down","--volumes","--timeout","5")
