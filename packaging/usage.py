"""Optional offline accounting for new local Bambu Lab print jobs.

Read one unambiguous file over implicit FTPS. Never upload, delete or extract
models. Refuse missing per-plate metadata, skipped objects, stale cache entries
and uncertain tray assignments. The Swift ledger independently validates the
answer against the job still running and manages settlement and deduplication.
"""
import datetime as dt
import ftplib
import fcntl
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import socket
import ssl
import tempfile
import time
import xml.etree.ElementTree as ET
import zipfile

from studio import cumulative

MAX_MODEL = 64 * 1024 * 1024
MAX_XML = 1024 * 1024
META = "Metadata/slice_info.config"


def require(condition):
    if not condition:
        raise ValueError("Unverified estimate")


def estimate(archive, request):
    with zipfile.ZipFile(archive) as z:
        require(len(z.infolist()) <= 4096 and z.namelist().count(META) == 1)
        entry = z.getinfo(META)
        require(0 < entry.file_size <= MAX_XML and
                entry.compress_type in (zipfile.ZIP_DEFLATED, zipfile.ZIP_STORED))
        with z.open(entry) as f:
            raw = f.read(MAX_XML + 1)
    require(len(raw) <= MAX_XML and b"<!" not in raw and b"\0" not in raw)
    root = ET.fromstring(raw.decode("utf-8-sig"))
    plates = [p for p in root.findall("plate")
              if [m.get("value") for m in p.findall("metadata") if m.get("key") == "index"]
              == [str(request["plate"])]]
    require(len(plates) == 1)
    plate = plates[0]
    require(all(el.get("skipped", "false") == "false" for el in plate.findall("object")))
    weights = [float(m.attrib["value"]) for m in plate.findall("metadata") if m.get("key") == "weight"]
    require(len(weights) == 1 and 0 < weights[0] <= 50000)
    slots, seen, grams = request["slots"], set(), {}
    amounts = {}
    for element in plate.findall("filament"):
        index = int(element.attrib["id"]) - 1
        used = float(element.attrib["used_g"])
        require(index not in seen and math.isfinite(used) and used >= 0)
        seen.add(index)
        amounts[index+1] = used
        if used == 0:
            continue
        require(0 <= index < len(slots) and isinstance(slots[index], str))
        bay = slots[index]
        require(re.fullmatch(r"(?:[0-3]:[0-3]|(?:12[89]|13[0-5]):0)", bay))
        grams[bay] = grams.get(bay, 0.0) + used
    require(grams and abs(sum(grams.values()) - weights[0]) <= 0.1)
    result = {"request": request, "grams": grams, "total": weights[0], "at": int(time.time())}
    with zipfile.ZipFile(archive) as z:
        path = cumulative(z, request["plate"], request.get("layers"), amounts)
    if path is not None:
        result["layerGrams"] = {next(iter(grams)): path}
    return result


class PrinterFTP(ftplib.FTP_TLS):
    """TLS before banner on port 990 and reuse the TLS session for passive data."""
    def open_printer(self, host, password):
        self.host = host
        self.sock = socket.create_connection((host, 990), timeout=self.timeout)
        self.af = self.sock.family
        self.sock = self.context.wrap_socket(self.sock, server_hostname=host)
        self.file = self.sock.makefile("r", encoding=self.encoding)
        self.welcome = self.getresp()
        self.login("bblp", password)
        self.prot_p()
        self.voidcmd("TYPE I")

    def ntransfercmd(self, cmd, rest=None):
        require(self._prot_p)
        data, size = ftplib.FTP.ntransfercmd(self, cmd, rest)
        return self.context.wrap_socket(data, server_hostname=self.host, session=self.sock.session), size


def target(ftp, request):
    job = request["job"]
    require(0 < len(job.encode()) <= 200 and job not in (".", "..") and job == job.strip())
    require(not re.search(r"[/\\\x00-\x1f\x7f*?\[\]]", job))
    candidates = []
    for prefix, suffix in (("/cache/", ".gcode.3mf"), ("/cache/", ".3mf"),
                           ("/", ".gcode.3mf"), ("/", ".3mf")):
        path = prefix + job + suffix
        try:
            size = ftp.size(path)
        except ftplib.error_perm as error:
            if str(error).startswith("550"):
                continue
            raise
        require(size is not None and 0 < size <= MAX_MODEL)
        stamp = ftp.sendcmd("MDTM " + path)
        require(re.fullmatch(r"213 \d{14}(?:\.\d+)?", stamp))
        when = dt.datetime.strptime(stamp[4:18], "%Y%m%d%H%M%S").replace(tzinfo=dt.timezone.utc)
        require(request["start"] - 1800 <= when.timestamp() <= request["start"] + 120)
        candidates.append((path, size, stamp))
    require(len(candidates) == 1)
    return candidates[0]


def fetch(request, target_host=None, code_file=None):
    # Like the printer's MQTT endpoint, this uses a printer-issued certificate.
    # Use only on a trusted LAN. The camera and FTPS never leave that network.
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    ftp = PrinterFTP(context=context, timeout=10)
    try:
        ftp.open_printer(target_host or os.environ["PRINTER_HOST"], Path(code_file).read_text().strip() if code_file else credential())
        path, size, stamp = target(ftp, request)
        buffer = io.BytesIO()
        deadline = time.monotonic() + 90

        def chunk(data):
            require(buffer.tell() + len(data) <= size and time.monotonic() < deadline)
            buffer.write(data)

        ftp.retrbinary("RETR " + path, chunk, blocksize=65536)
        require(buffer.tell() == size and target(ftp, request) == (path, size, stamp))
        return estimate(buffer, request)
    finally:
        ftp.close()


def credential():
    key = os.environ.get("PRINTER_ACCESS_CODE_FILE")
    return Path(key).read_text().strip() if key else os.environ["PRINTER_ACCESS_CODE"].strip()


def match_receipt(receipts, request):
    """An operator can supply only a provably matching Bambu Studio slice."""
    require(isinstance(receipts, list) and 0 < len(receipts) <= 12)
    digest = hashlib.sha256(request["job"].encode()).hexdigest()
    matches = [r for r in receipts
               if isinstance(r, dict) and r.get("jobHash") == digest
               and r.get("plate") == request["plate"]
               and isinstance(r.get("layers"), int) and r["layers"] > 0
               and r["layers"] == request.get("layers")
               and request["start"] - 1800 <= r["sliced"] <= request["start"] + 120]
    require(len(matches) == 1)
    receipt = matches[0]
    total = float(receipt["total"])
    require(0 < total <= 50000 and isinstance(receipt["filaments"], dict))
    grams = {}
    for key, value in receipt["filaments"].items():
        require(re.fullmatch("[1-9][0-9]?", key))
        index = int(key) - 1
        used = float(value)
        require(math.isfinite(used) and used >= 0)
        if not used:
            continue
        require(index < len(request["slots"]))
        bay = request["slots"][index]
        require(isinstance(bay, str) and re.fullmatch(r"(?:[0-3]:[0-3]|(?:12[89]|13[0-5]):0)", bay))
        grams[bay] = grams.get(bay, 0.0) + used
    require(grams and abs(sum(grams.values()) - total) <= 0.1)
    result = {"request": request, "grams": grams, "total": total, "at": int(time.time())}
    if "cumulative" in receipt:
        path = receipt["cumulative"]
        require(len(grams) == 1 and sum(float(v) > 0 for v in receipt["filaments"].values()) == 1)
        require(isinstance(path, list) and len(path) == receipt["layers"]+1 and len(path) <= 12001)
        require(all(type(v) in (int, float) and math.isfinite(v) for v in path) and
                path[0] == 0 and all(a <= b for a, b in zip(path, path[1:])) and
                abs(path[-1] - sum(grams.values())) <= 0.001)
        result["layerGrams"] = {next(iter(grams)):path}
    return result


def import_slice(root, stream):
    try:
        request = json.loads((root / "request.json").read_text())
        require(request and request.get("layers"))
        raw = stream.read(256 * 1024 + 1)
        require(0 < len(raw) <= 256 * 1024)
        result = match_receipt(json.loads(raw), request)
        require(publish(root, result))
    except (ValueError, OSError, TypeError, KeyError, OverflowError, RecursionError):
        raise SystemExit("No unique matching active print or conflicting estimate. No balance changed.") from None
    print(f"Verified this print's {result['total']:g} g across {len(result['grams'])} bay(s).")


def active(root, request):
    ticket = request.get("ticket")
    if root.parent.name != "printers":
        return ticket is None
    if not ticket or ticket.get("printer") != root.name or not ticket.get("requestID"):
        return False
    from printers import load
    catalog = load()
    return any(p["id"] == root.name and p["enabled"] and not p["removed"]
               and (p["id"] == catalog["legacyPrinterID"] or p["usage"])
               and p["generation"] == ticket["generation"] for p in catalog["printers"])


def publish(root, result):
    # FTPS and a local slice may arrive together. Never replace a conflicting
    # estimate or use the same receipt after a printer/job change.
    with (root / ".usage.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not active(root, result["request"]) or result["request"] != json.loads((root / "request.json").read_text()):
            return False
        output = root / "usage.json"
        if output.is_file():
            current = json.loads(output.read_text())
            if current.get("request") == result["request"]:
                require(current["grams"] == result["grams"] and current["total"] == result["total"])
                if "layerGrams" not in result:
                    return True
                if "layerGrams" in current:
                    require(current["layerGrams"] == result["layerGrams"])
                    return True
                # Exact same verified plate and totals, now with layer boundaries.
        with tempfile.NamedTemporaryFile(mode="w", dir=root, delete=False) as file:
            json.dump(result, file, allow_nan=False)
        os.replace(file.name, output)
        return True


def process(root, request):
    publish(root, fetch(request))


def fetch_bound(root, request, host, code_file):
    try:
        if active(root, request):
            publish(root, fetch(request, host, code_file))
    except (Exception, SystemExit):
        # Never expose exception strings. They may contain paths or printer replies.
        print("No verified print weight yet. No estimated usage was recorded.", flush=True)


def run():
    from concurrent.futures import ThreadPoolExecutor
    from printers import load, KEYS
    data = Path(os.environ["CLAWPRINT_DATA"])
    since = int(os.environ["CLAWPRINT_USAGE_AFTER"])
    attempts, running = {}, {}
    with ThreadPoolExecutor(max_workers=2) as pool:
        while True:
            time.sleep(5)
            try:
                catalog = load()
            except (Exception, SystemExit):
                continue
            for record in catalog["printers"]:
                key = record["id"]
                legacy = key == catalog["legacyPrinterID"]
                if record["removed"] or not record["enabled"] or not (legacy or record["usage"]):
                    continue
                if key in running and not running[key].done():
                    continue
                root = data / "printers" / key
                try:
                    pending = root / "request.json"
                    if pending.stat().st_mtime_ns < since:
                        continue
                    request = json.loads(pending.read_text())
                    if not request or not active(root, request):
                        continue
                    last, tries, next_try = attempts.get(key, (None, 0, 0))
                    if request != last:
                        tries, next_try = 0, 0
                    if tries >= 3 or time.monotonic() < next_try:
                        continue
                    if (root / "usage.json").is_file():
                        current = json.loads((root / "usage.json").read_text())
                        if current["request"] == request:
                            continue
                    attempts[key] = (request, tries + 1, time.monotonic() + 60)
                    host = os.environ["PRINTER_HOST"] if legacy else record["host"]
                    code = None if legacy else KEYS / (key + ".code")
                    running[key] = pool.submit(fetch_bound, root, request, host, code)
                except (Exception, SystemExit):
                    continue


if __name__ == "__main__":
    run()
