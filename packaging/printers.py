"""Local multi-printer administration. Only the operator can designate setup owners."""
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import socket
import ssl
import struct
import sys
import tempfile
import time
import uuid

DATA = Path(os.environ.get("CLAWPRINT_DATA", "/data"))
KEYS = Path(os.environ.get("PRINTER_ACCESS_CODE_FILE", "/printer/code")).parent
CATALOG = DATA / "printers.json"


def require(ok, reason="Invalid printer settings. Check the server data volume."):
    if not ok:
        raise SystemExit(reason)


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def uid():
    return str(uuid.uuid4())


def atomic(path, content):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as stream:
        stream.write(content)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(stream.name, path)


def validate_address(host):
    ip = ipaddress.IPv4Address(host)
    require(any(ip in ipaddress.ip_network(net) for net in
                ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10")),
            "Use a private LAN IPv4 address.")
    require(host != os.environ.get("CLAWPRINT_HOST"), "Enter the printer address, not the server address.")


def load():
    require(CATALOG.is_file(), "Start the current Clawprint server to finish the upgrade first.")
    catalog = json.loads(CATALOG.read_text())
    require(catalog["schema"] == 1)
    ids = set()
    for record in catalog["printers"]:
        key = record["id"]
        require(str(uuid.UUID(key)) == key and key not in ids)
        ids.add(key)
        if key != catalog["legacyPrinterID"] and not record["removed"]:
            validate_address(record["host"])
    require(catalog["legacyPrinterID"] in ids)
    return catalog


def pick(catalog, value):
    require(re.fullmatch(r"[0-9a-f-]{8,36}", value), "Use the ID from ./clawprint printers.")
    items = [p for p in catalog["printers"] if not p["removed"] and p["id"].startswith(value)]
    require(len(items) == 1, "No unique printer with that ID.")
    return items[0]


def key_for_client(client, *, require_current=False):
    files = []
    for pattern in ("pairing/device-*", "viewers/web-*", "viewers/editor-*",
                    "viewers/ha-*", "viewers/camera-*"):
        files.extend(DATA.glob(pattern))
    found = []
    for path in files:
        kind, suffix = path.name.split("-", 1)
        if kind in ("ha", "camera"):
            if client == path.name:
                found.append((kind, path.read_text().strip()))
        elif client == kind + "-" + suffix[:12] or (kind == "device" and client == suffix[:12]):
            if require_current and kind in ("web", "editor"):
                expires = path.read_text().strip()
                require(re.fullmatch(r"[0-9]{1,12}", expires) and int(expires) > time.time(),
                        "This browser pairing has expired. Pair the browser again first.")
            found.append((kind, suffix))
    if client == "proxy" and os.environ.get("CLAWPRINT_PAIRING") != "1":
        key = os.environ.get("CLAWPRINT_API_TOKEN_FILE")
        token = Path(key).read_text().strip() if key else os.environ.get("CLAWPRINT_API_TOKEN", "").strip()
        require(len(token) >= 32, "No shared API token configured.")
        found.append(("proxy", digest(token)))
    require(len(found) == 1, "Choose a unique ID from ./clawprint devices or ./clawprint viewers.")
    kind, token_hash = found[0]
    require(re.fullmatch("[0-9a-f]{64}", token_hash))
    return digest(kind + "-" + token_hash), kind in ("editor", "device", "proxy")


def camera_sources():
    """Only aliases and LAN endpoints. The camera container reads codes locally."""
    if not CATALOG.exists():
        return
    catalog = load()
    rows = []
    original = next(p for p in catalog["printers"] if p["id"] == catalog["legacyPrinterID"])
    marker = KEYS / "original-off"
    if not original["enabled"] or original["removed"]:
        atomic(marker, "off\n")
    elif marker.exists():
        marker.unlink()
    for record in catalog["printers"]:
        if record["id"] == catalog["legacyPrinterID"] or not record["enabled"] or record["removed"]:
            continue
        key = record["id"]
        rows.append(f"{key} {record['host']}\n")
    if rows or (KEYS / "sources").exists():
        atomic(KEYS / "sources", "".join(rows))


def check_printer(host, serial, code):
    """A short MQTT 3.1.1 subscription. Require a status on the exact serial's topic."""
    require(re.fullmatch("[a-zA-Z0-9]{8,32}", serial) and re.fullmatch("[a-zA-Z0-9]{8,32}", code),
            "Check the serial and the LAN access code.")
    validate_address(host)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    topic = f"device/{serial}/report".encode()
    until = time.monotonic() + 18

    def field(raw):
        return struct.pack(">H", len(raw)) + raw

    def publish(op, data):
        n = len(data)
        frame = bytearray([op])
        while n >= 128:
            frame.append(128 | (n & 127))
            n >>= 7
        frame.append(n)
        conn.sendall(bytes(frame) + data)

    def exact(n):
        data = bytearray()
        while len(data) < n:
            remaining = until - time.monotonic()
            require(remaining > 0, "No matching printer report. Check the serial.")
            conn.settimeout(remaining)
            chunk = conn.recv(n - len(data))
            require(chunk, "The printer closed the connection.")
            data.extend(chunk)
        return bytes(data)

    def receive():
        header = exact(1)[0]
        count = 0
        for i in range(4):
            b = exact(1)[0]
            count |= (b & 127) << (7 * i)
            if not b & 128:
                require(count <= 1024 * 1024, "Unexpected printer response.")
                return header, exact(count)
        raise ValueError("bad frame")

    with socket.create_connection((host, 8883), timeout=6) as raw, context.wrap_socket(raw, server_hostname=serial) as conn:
        publish(0x10, field(b"MQTT") + b"\x04\xc2\x00\x1e" + field(("clawprint-" + uid()[:8]).encode())
                + field(b"bblp") + field(code.encode()))
        require(receive() == (0x20, b"\0\0"), "Printer refused login. Check LAN access and the code.")
        publish(0x82, b"\0\1" + field(topic) + b"\0")
        require(receive() == (0x90, b"\0\1\0"), "Printer refused the report subscription.")
        publish(0x30, field(f"device/{serial}/request".encode()) + b'{"pushing":{"sequence_id":"1","command":"pushall"}}')
        for _ in range(32):
            head, body = receive()
            if head >> 4 != 3 or head & 7:
                continue
            require(body.startswith(field(topic)), "Unexpected report topic. Check the serial.")
            msg = json.loads(body[len(topic)+2:])
            report = msg.get("print", {})
            for section in (msg, report):
                for key in ("sn", "printer_serial"):
                    require(not section.get(key) or section[key].upper() == serial.upper(), "Printer identity mismatch.")
            if report.get("command") == "push_status" and report.get("gcode_state"):
                return
    raise SystemExit("No matching status. Check the printer serial.")


def address_available(catalog, host, skip=None):
    if any(p["id"] == catalog["legacyPrinterID"] and not p["removed"] for p in catalog["printers"]):
        require(host != os.environ["PRINTER_HOST"], "That address belongs to the original printer.")
        # A DNS name and a numeric address may identify the same printer.
        try:
            require(socket.gethostbyname(os.environ["PRINTER_HOST"]) != host, "That address is already in use.")
        except socket.gaierror:
            pass
    for record in catalog["printers"]:
        if not record["removed"] and record["id"] != skip:
            require(host != record.get("host"), "That address is already in use.")


def name_for(text):
    require(re.fullmatch(r"[a-zA-Z0-9 _.-]{1,40}", text) and text.strip(),
            "Use a name with 1–40 letters, digits, spaces, dots, dashes or underscores.")
    return text.strip()


def setup_client(client):
    # Never use a shared proxy identity, camera or HA reader for the guided flow.
    require(re.fullmatch(r"(?:(?:editor|web)-)?[0-9a-f]{12}", client),
            "Copy the command from Add printer on the paired phone or browser.")
    return key_for_client(client, require_current=True)[0]


def choices(catalog, client):
    key = setup_client(client)
    label = "iPhone" if "-" not in client else "browser"
    print(f"Connecting this {label} ({client}). Check that the ID matches the device you want to authorize.")
    for record in catalog["printers"]:
        if record["removed"]:
            continue
        short = record["id"][:8]
        name = record.get("name") or os.environ.get("PRINTER_NAME", "Bambu Lab")
        if not record["enabled"]:
            note = f"disabled · to restore, run ./clawprint printers enable {short}"
        elif record["id"] == catalog["legacyPrinterID"] or key in record["grants"]:
            note = "already accessible"
        else:
            note = "available to share"
        print(f"  {short}  {name} · {note}")


def share(catalog, printer, client):
    target = pick(catalog, printer)
    require(target["enabled"], "This printer is disabled. Enable it before sharing.")
    key = setup_client(client)
    if target["id"] == catalog["legacyPrinterID"] or key in target["grants"]:
        return "This device already has access. Nothing changed."
    target["grants"][key] = dict(nonce=uid(), edit=False)
    return f"Shared {target['name']} with {client} for viewing. Return to Clawprint."


def add(catalog, client=None):
    recipient = setup_client(client) if client is not None else None
    records = [r for r in catalog["printers"] if not r["removed"]]
    require(len(records) < 4, "This release supports up to four printers per installation.")
    name, host, serial, code = (sys.stdin.readline(129).strip() for _ in range(4))
    name = name_for(name)
    fingerprint = digest(serial.upper())
    require(all(p["serialDigest"] != fingerprint for p in records), "This printer is already registered.")
    address_available(catalog, host)
    check_printer(host, serial, code)
    # The device may have been unpaired or expired during the network check.
    if client is not None:
        require(recipient == setup_client(client), "The pairing changed. Reopen Add printer.")
    key = uid()
    target = DATA / "printers" / key
    target.mkdir(mode=0o700)
    atomic(target / ".identity", key + "\n" + fingerprint + "\n")
    atomic(KEYS / (key + ".code"), code)
    catalog["printers"].append(dict(id=key, generation=uid(), name=name, serial=serial,
        serialDigest=fingerprint, host=host, enabled=True, removed=False, controls=False,
        usage=False, cameraMode="on-demand", grants={} if recipient is None else {
            recipient: dict(nonce=uid(), edit=False)}))
    if recipient is not None:
        return f"Added {name} ({key[:8]}) for {client} to view. Controls and file accounting are off."
    return f"Added {name} ({key[:8]}). No client has access yet. Controls and file accounting are off."


def show(catalog, full=False):
    for p in catalog["printers"]:
        if p["removed"]:
            continue
        primary = p["id"] == catalog["legacyPrinterID"]
        name = p.get("name") or os.environ.get("PRINTER_NAME", "Bambu Lab")
        state = "active" if p["enabled"] else "disabled"
        grants = "original clients" if primary else f"{len(p['grants'])} grants"
        controls = os.environ.get("CLAWPRINT_CONTROLS") == "1" and (primary or p["controls"])
        usage = os.environ.get("CLAWPRINT_USAGE") == "1" and (primary or p["usage"])
        mode = p.get("cameraMode") or os.environ.get("CLAWPRINT_CAMERA_MODE", "on-demand")
        print(p["id"] if full else p["id"][:8], name, "·", state, "·", grants, "·", "controls" if controls else "monitor",
              "·", "usage on" if usage else "usage off", "· camera", mode)


def change(catalog, args):
    command, key, *rest = args
    p = pick(catalog, key)
    primary = p["id"] == catalog["legacyPrinterID"]
    if command in ("grant", "revoke"):
        require(not primary, "Original access is managed by the pairing and viewer commands.")
        require(len(rest) == 1 or (command == "grant" and len(rest) == 2 and rest[1] == "--edit"),
                "Use printers grant ID CLIENT [--edit] or printers revoke ID CLIENT.")
        client, editable = key_for_client(rest[0])
        if command == "grant":
            require(len(rest) == 1 or editable, "This credential cannot be granted editing access.")
            if p["grants"].get(client, {}).get("edit") == (len(rest) > 1):
                return "That access is already in place."
            p["grants"][client] = dict(nonce=uid(), edit=len(rest) > 1)
            return "Editing granted within printer policy." if len(rest) > 1 else "Read-only access granted."
        # A setup-approved browser can also inherit read-only access. A
        # per-printer revoke must close both paths immediately. An explicit
        # subsequent grant can still open this printer for the same browser.
        inherited = p.get("setupOwner") and rest[0].startswith(("web-", "editor-"))
        if inherited:
            excluded = set(p.get("excludedBrowsers", []))
            excluded.add(client)
            p["excludedBrowsers"] = sorted(excluded)
        require(inherited or client in p["grants"], "That client does not have an additional grant.")
        p["grants"].pop(client, None)
        return "Printer access revoked."
    if command == "rename" and len(rest) == 1:
        p["name"] = name_for(rest[0])
    elif command in ("enable", "disable", "remove") and not rest:
        if command == "remove":
            p["removed"] = True
            p["grants"] = {}
        if command == "disable":
            # Preserve visibility on re-enable, but require fresh consent for sends.
            for grant in p["grants"].values():
                grant["nonce"] = uid()
        p["enabled"] = command == "enable"
    elif command == "update" and not primary and not rest:
        new_host, code = (sys.stdin.readline(129).strip() for _ in range(2))
        address_available(catalog, new_host, p["id"])
        check_printer(new_host, p["serial"], code)
        p["host"] = new_host
        atomic(KEYS / (p["id"] + ".code"), code)
    elif command in ("controls", "usage") and not primary and rest in (["on"], ["off"]):
        require(rest == ["off"] or os.environ.get("CLAWPRINT_" + command.upper()) == "1",
                f"Enable the installation's {command} policy first. This also affects the original printer.")
        p[command] = rest == ["on"]
    elif command == "camera-mode" and not primary and len(rest) == 1 and rest[0] in ("always", "on-demand", "printing"):
        p["cameraMode"] = rest[0]
    else:
        raise SystemExit("Check the arguments. Use setup and the top-level settings for the original printer.")
    # Cosmetic changes never invalidate a verified, already imported job.
    # The runtime still retires on a changed record and refreshes its label.
    if command not in ("rename", "camera-mode"):
        p["generation"] = uid()
    return "Updated. No physical stop command was sent."


def operate(args):
    with (DATA / ".printers.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        catalog = load()
        if not args or args in (["list"], ["list", "--full"]):
            return show(catalog, full=args == ["list", "--full"])
        if args[:1] == ["choices"] and len(args) == 2:
            return choices(catalog, args[1])
        if len(args) == 3 and args[0] == "admin" and args[2] in ("on", "off"):
            client = args[1]
            require(client == "proxy" or re.fullmatch("[a-f0-9]{12}", client),
                    "Choose a paired phone ID or an installed shared login.")
            key, _ = key_for_client(client, require_current=True)
            folder = DATA / "setup"
            folder.mkdir(mode=0o700, exist_ok=True)
            owner = folder / ("owner-" + key)
            if args[2] == "on":
                if not owner.exists():
                    atomic(owner, uid())
                return print("This phone login can add printers and approve browser setup.")
            owner.unlink(missing_ok=True)
            return print("Printer setup disabled for this login and its browsers.")
        if args == ["add"]:
            result = add(catalog)
        elif args[:2] == ["add", "--for"] and len(args) == 3:
            result = add(catalog, args[2])
        elif args[:1] == ["share"] and len(args) == 3:
            result = share(catalog, args[1], args[2])
        elif len(args) >= 2:
            result = change(catalog, args)
        else:
            raise SystemExit("Use ./clawprint printers to list printers.")
        encoded = json.dumps(catalog, separators=(",", ":"))
        require(len(encoded) < 1_048_576, "Too many printer records.")
        atomic(CATALOG, encoded)
        # Retain the ledger and immutable tombstone, never an additional
        # machine's access code. Use UUIDs from the committed registry only.
        if args[0] == "remove":
            for p in catalog["printers"]:
                if not p["removed"]:
                    continue
                if p["id"] != catalog["legacyPrinterID"]:
                    (KEYS / (p["id"] + ".code")).unlink(missing_ok=True)
                elif os.environ.get("PRINTER_ACCESS_CODE_FILE") == "/printer/code" and os.environ.get("CLAWPRINT_PAIRING") == "1":
                    # Only the public installer owns this file. Never delete an external secret.
                    (KEYS / "code").unlink(missing_ok=True)
        print(result)
