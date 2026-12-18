#!/usr/bin/env python3
"""Export a tiny print estimate to Clawprint. No model, paths or names leave this Mac."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
import zipfile


def cumulative(z, plate, count, amounts):
    """Read extrusion only. An unsupported toolpath leaves whole-job estimates intact.

    This function is also imported by the Linux accounting worker. Keep this
    module self-contained so the installer can ship its exact source.
    """
    positive = [i for i, grams in amounts.items() if grams > 0]
    if len(positive) != 1 or not isinstance(count, int) or not 0 < count <= 12000:
        return None
    tool = positive[0]
    name = f"Metadata/plate_{plate}.gcode"
    if z.namelist().count(name) != 1:
        return None
    entry = z.getinfo(name)
    if not 0 < entry.file_size <= 192 * 1024 * 1024 or entry.compress_type not in (
            zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
        return None
    try:
        with z.open(entry) as file:
            return _read_extrusion(file, count, tool, amounts[tool])
    except (ValueError, OverflowError, EOFError, KeyError, RuntimeError, OSError, zipfile.BadZipFile):
        return None


def _read_extrusion(file, count, tool, grams):
    """Normalize signed, relative E moves against Studio's declared length and mass."""
    boundary = []
    net = 0.0
    relative = False
    length = None
    move = re.compile(rb"G(?:0?[0123])(?:\s|$)")
    amount = re.compile(rb"\sE([+-]?(?:\d+(?:\.\d*)?|\.\d+))(?=\s|$)")
    marker = re.compile(rb";\s*layer num/total_layer_count:\s*(\d+)/(\d+)\s*")
    while line := file.readline(65537):
        if len(line) > 65536:
            return None
        line = line.strip()
        if line.startswith(b";"):
            if line.startswith(b"; total filament length [mm]"):
                if length is not None:
                    return None
                length = float(line.split(b":", 1)[-1])
            if line.startswith(b"; layer num/total_layer_count:"):
                match = marker.fullmatch(line)
                if not match or int(match[2]) != count or int(match[1]) != len(boundary)+1:
                    return None
                boundary.append(max(0.0, net))
            continue
        cmd = line.partition(b";")[0].strip()
        if cmd == b"M83":
            relative = True
        elif cmd == b"M82" or cmd.startswith((b"M200 ", b"M221 S0")):
            return None
        elif cmd.startswith(b"T"):
            # T1000, T1001, T65535 etc. are firmware operations, not tools.
            token = cmd.split()[0][1:]
            if not token.isdigit() or (int(token) < 1000 and int(token) != tool-1):
                return None
        elif b"E" in cmd and move.match(cmd):
            item = amount.search(cmd)
            if not relative or not item or cmd.count(b"E") != 1:
                return None
            net += float(item[1])
        elif cmd.startswith(b"G") and b" E" in cmd and not cmd.startswith(b"G92 "):
            return None
    if (len(boundary) != count or not length or not math.isfinite(length) or
            not math.isfinite(net) or net <= 0 or abs(length-net) > max(2.0, 0.01*length)):
        return None
    # Include startup material in layer 1. Retractions at layer boundaries
    # can briefly make net length negative. Reject larger reversals.
    boundary[0] = 0.0
    boundary.append(net)
    result = []
    last = 0.0
    for value in boundary:
        if value < last-2 or value > net+2:
            return None
        last = max(last, min(value, net))
        result.append(round(grams*last/net, 4))
    return result


def require(condition):
    if not condition:
        raise ValueError("No unambiguous slice")


def xml(z, name, limit=1024 * 1024):
    require(z.namelist().count(name) == 1 and 0 < z.getinfo(name).file_size <= limit)
    with z.open(name) as f:
        data = f.read(limit + 1)
    require(len(data) <= limit and b"<!" not in data and b"\0" not in data)
    return ET.fromstring(data.decode("utf-8-sig"))


def field(node, key):
    values = [m.get("value") for m in node.findall("metadata") if m.get("key") == key]
    require(len(values) == 1 and isinstance(values[0], str))
    return values[0]


def read_slice(path):
    before = path.stat()
    require(not path.is_symlink() and 0 < before.st_size <= 512 * 1024 * 1024)
    with zipfile.ZipFile(path) as z:
        require(len(z.infolist()) <= 4096)
        model = xml(z, "3D/3dmodel.model", 8 * 1024 * 1024)
        titles = [m.text for m in model.findall("{*}metadata") if m.get("name") == "Title"]
        require(len(titles) == 1 and titles[0] and titles[0].strip() == titles[0])
        plates = xml(z, "Metadata/model_settings.config", 4 * 1024 * 1024).findall("plate")
        selected = xml(z, "Metadata/slice_info.config").findall("plate")
        require(len(selected) == 1)
        plate = selected[0]
        number = int(field(plate, "index"))
        matches = [p for p in plates if field(p, "plater_id") == str(number)]
        require(len(matches) == 1 and 1 <= number <= 256)
        plate_name = field(matches[0], "plater_name")
        # Studio appends the plate name to the project title in subtask_name.
        name = titles[0] + ("_" + plate_name if plate_name else "")
        require(all(o.get("skipped", "false") == "false" for o in plate.findall("object")))
        filename = f"Metadata/plate_{number}.gcode"
        require(z.namelist().count(filename) == 1)
        with z.open(filename) as f:
            header = f.read(65536)
        counts = re.findall(rb"(?m)^; total layer number:\s*(\d+)\s*$", header)
        weights = re.findall(rb"(?m)^; total filament weight \[g\]\s*:\s*([\d.]+)\s*$", header)
        total = float(field(plate, "weight"))
        require(len(counts) == len(weights) == 1 and 0 < total <= 50000 and
                abs(float(weights[0]) - total) <= 0.1 and 0 < int(counts[0]) < 1000000)
        amounts = {}
        for f in plate.findall("filament"):
            index = int(f.attrib["id"])
            grams = float(f.attrib["used_g"])
            require(0 < index <= 64 and index not in amounts and math.isfinite(grams) and grams >= 0)
            amounts[index] = grams
        require(amounts and abs(sum(amounts.values()) - total) <= 0.1)
        profile = cumulative(z, number, int(counts[0]), amounts)
    after = path.stat()
    require((before.st_size, before.st_mtime_ns, before.st_ino) ==
            (after.st_size, after.st_mtime_ns, after.st_ino))
    return dict(jobHash=hashlib.sha256(name.encode()).hexdigest(), sliced=int(before.st_mtime),
                plate=number, layers=int(counts[0]), total=total, filaments=amounts,
                **({"cumulative": profile} if profile is not None else {}))


def receipts(paths):
    results = []
    for path in paths:
        try:
            results.append(read_slice(path))
        except (ValueError, OSError, KeyError, zipfile.BadZipFile, ET.ParseError, RuntimeError, EOFError):
            continue
    require(0 < len(results) <= 12)
    return results


def studio_files():
    root = Path(tempfile.gettempdir()) / "bamboo_model"
    return [p for p in root.glob("*/*/Metadata/.*.3mf")
            if p.is_file() and not p.is_symlink() and time.time() - p.stat().st_mtime < 86400]


def ssh_command(host, container, printer=None):
    """Use an existing, verified SSH connection. Estimates go on stdin."""
    name = r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}"
    require(re.fullmatch(fr"(?:{name}@)?{name}", host) and re.fullmatch(name, container))
    # SSH sends its remote command through a shell. Allow only an opaque ID
    # prefix or a full UUID here, never labels or raw arguments.
    if printer is not None:
        require(re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})?", printer))
    return ["ssh", "-T", "-o", "StrictHostKeyChecking=yes", "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=6", host, "docker", "exec", "-i", container,
            "/app/entrypoint", "usage"] + ([printer] if printer is not None else [])


def submit(command, proofs):
    encoded = json.dumps(proofs, allow_nan=False).encode()
    if len(encoded) > 256 * 1024:
        # Many open plates should never prevent a whole-job estimate.
        encoded = json.dumps([{k:v for k,v in r.items() if k != "cumulative"} for r in proofs],
                             allow_nan=False).encode()
    require(0 < len(encoded) <= 256 * 1024)
    try:
        result = subprocess.run(command, input=encoded, capture_output=True, timeout=15)
    except (subprocess.TimeoutExpired, OSError):
        print("SSH unavailable. Check your host, SSH keys and Docker access.", file=sys.stderr)
        return False
    if result.returncode == 0:
        print("Clawprint verified a matching estimate. See the dashboard for each bay.",
              file=sys.stderr)
        return True
    if b"No unique matching active print" not in result.stderr:
        print("Cannot import. Check SSH, the container name, usage settings and --printer ID for multiple printers.",
              file=sys.stderr)
    return False


class Follower:
    """One foreground session. Only consider new slices produced while it is open."""

    def __init__(self, start, send):
        self.start = start
        self.send = send
        self.seen = set()
        self.pending = {}
        self.next_try = 0
        self.delay = 5

    def tick(self, paths, now):
        eligible = []
        for path in paths:
            try:
                info = path.stat()
                if self.start <= info.st_mtime and 0 <= now - info.st_mtime <= 1800:
                    eligible.append((path, info.st_ino, info.st_mtime_ns, info.st_size))
            except OSError:  # Studio may remove a temporary archive at any time
                continue
        if len(eligible) > 12 or any(now - key[2] / 1e9 < 2 for key in eligible):
            return
        self.seen = {key for key in self.seen if now - key[2] / 1e9 <= 1800}
        self.pending = {key: proof for key, proof in self.pending.items()
                        if now - key[2] / 1e9 <= 1800}
        for key in eligible:
            if key in self.seen:
                continue
            try:
                record = read_slice(key[0])
            except (OSError, ValueError, KeyError, zipfile.BadZipFile, ET.ParseError, RuntimeError, EOFError):
                continue
            self.seen.add(key)
            self.pending[key] = record
            self.delay, self.next_try = 5, 0
        if self.pending and len(self.pending) <= 12 and now >= self.next_try:
            if self.send(list(self.pending.values())):
                self.pending.clear()
            else:
                self.next_try = now + self.delay
                self.delay = min(60, self.delay * 2)


def follow(host, container, printer=None):
    try:
        command = ssh_command(host, container, printer)
    except ValueError:
        sys.exit("Use an SSH host alias or user@host, a plain container name and the ID from ./clawprint printers.")
    watcher = Follower(time.time(), lambda proofs: submit(command, proofs))
    print("Watching for new Bambu Studio slices. Press Ctrl-C to stop.", file=sys.stderr)
    while True:
        try:
            watcher.tick(studio_files(), time.time())
        except (OSError, ValueError):
            print("No verified slice. Keep Bambu Studio open.", file=sys.stderr)
        time.sleep(3)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path, nargs="?", help="Sliced .3mf. Defaults to the open macOS Studio session.")
    parser.add_argument("--follow", metavar="SSH_HOST",
                        help="Forward new macOS Studio estimates to a trusted Clawprint server until Ctrl-C.")
    parser.add_argument("--container", help="Server container name (default clawprint-server-1).")
    parser.add_argument("--printer", action="append", metavar="ID",
                        help="Send estimates to one printer ID from ./clawprint printers (with --follow).")
    args = parser.parse_args()
    if args.printer and (not args.follow or len(args.printer) != 1):
        parser.error("Use --printer once with --follow. For a one-off slice, specify the ID on ./clawprint import-slice ID.")
    if args.follow is not None:
        if args.file:
            parser.error("Follow a new session or supply a single file.")
        try:
            follow(args.follow, args.container or "clawprint-server-1", args.printer[0] if args.printer else None)
        except KeyboardInterrupt:
            return
    if args.container:
        parser.error("--container is only valid with --follow.")
    try:
        print(json.dumps(receipts([args.file] if args.file else studio_files()), allow_nan=False))
    except (OSError, ValueError):
        sys.exit("No verified single-plate print found. Keep Bambu Studio open or pass the original sliced 3MF.")


if __name__ == "__main__":
    main()
