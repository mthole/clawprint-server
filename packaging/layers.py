"""Optional per-layer filament estimates for one verified Studio tool.

Read extrusion only. Never execute G-code or transfer a model, toolpath or name.
A missing or unsupported toolpath leaves whole-job estimates intact.
"""
import math
import re
import zipfile


def cumulative(z, plate, count, amounts):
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
            return _read(file, count, tool, amounts[tool])
    except (ValueError, OverflowError, EOFError, KeyError, RuntimeError, OSError, zipfile.BadZipFile):
        return None


def _read(file, count, tool, grams):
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
