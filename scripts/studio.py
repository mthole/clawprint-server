#!/usr/bin/env python3
"""Export a tiny print estimate to Clawprint. No model, paths or names leave this Mac."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from zipfile import BadZipFile, ZipFile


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
    with ZipFile(path) as z:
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
    after = path.stat()
    require((before.st_size, before.st_mtime_ns, before.st_ino) ==
            (after.st_size, after.st_mtime_ns, after.st_ino))
    return dict(jobHash=hashlib.sha256(name.encode()).hexdigest(), sliced=int(before.st_mtime),
                plate=number, layers=int(counts[0]), total=total, filaments=amounts)


def receipts(paths):
    results = []
    for path in paths:
        try:
            results.append(read_slice(path))
        except (ValueError, OSError, KeyError, BadZipFile, ET.ParseError, RuntimeError, EOFError):
            continue
    require(0 < len(results) <= 12)
    return results


def studio_files():
    root = Path(tempfile.gettempdir()) / "bamboo_model"
    return [p for p in root.glob("*/*/Metadata/.*.3mf")
            if p.is_file() and not p.is_symlink() and time.time() - p.stat().st_mtime < 86400]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path, nargs="?", help="Sliced .3mf. Defaults to the open macOS Studio session.")
    args = parser.parse_args()
    try:
        print(json.dumps(receipts([args.file] if args.file else studio_files()), allow_nan=False))
    except (OSError, ValueError):
        sys.exit("No verified single-plate print found. Keep Bambu Studio open or pass the original sliced 3MF.")


if __name__ == "__main__":
    main()
