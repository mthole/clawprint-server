"""Tiny synthetic H-series or A-series fixture. No real printer reports or network credentials."""
import asyncio
import json
import os
from pathlib import Path
import ssl
import struct
import subprocess
import tempfile

SERIAL = os.environ.get("SIMULATE_SERIAL", "EXAMPLEH2C00001")
TOPIC = f"device/{SERIAL}/report".encode()


def spool(index, material, color, remaining):
    return {"id": index, "tray_type": material, "tray_color": color, "remain": remaining,
            "tray_info_idx": "GFL99" if material == "PLA" else "GFG99", "tag_uid": "0"*16, "tray_uuid": "0"*32}


def report():
    message = {"print": {
        "command": "push_status", "msg": 0, "gcode_state": "RUNNING",
        "task_id": "42", "subtask_name": "Window planter", "plate_idx": 1, "mapping": [0],
        "mc_percent": 46, "layer_num": 132, "total_layer_num": 273, "mc_remaining_time": 38,
        "bed_temper": 55, "bed_target_temper": 55, "stg_cur": 0, "stat": "0",
        "spd_lvl": 2, "device": {"ctc": {"info":{"temp": 31}}, "extruder": {"state":0, "info": [{"id": 0, "temp": 210*65536 + 210, "snow": 0},
                                          {"id": 1, "temp": 32, "snow": 65535}]}},
        "ams": {"tray_exist_bits": "1000f", "tray_now": "0", "ams": [
            {"id": 0, "humidity_raw": 17, "temp": 25, "dry_time": 0,
             "dry_setting": {"dry_temperature": 45, "dry_duration": 4}, "tray": [
                spool(0, "PLA", "0F9085FF", 65), spool(1, "PLA", "F1A43AFF", 21),
                spool(2, "PLA", "DE5362FF", 92), spool(3, "PLA", "786047FF", -1)]},
            {"id": 128, "humidity_raw": 12, "temp": 29, "tray": [
                spool(0, "PETG", "DEE2E5FF", -1)]}]}}}
    if os.getenv("SIMULATE_SECOND") == "1":
        message["print"]["ams"]["ams"][0]["tray"][0]["tray_color"] = "4050D0FF"
        message["print"]["ams"]["ams"][0]["humidity_raw"] = 39
        message["print"]["ams"]["ams"][1]["tray"][0]["tray_color"] = "2211A0FF"
    if os.getenv("SIMULATE_FRAMES") == "1":
        # No packed extruders, chamber, light, door, heater or actual RH.
        job = message["print"]
        for key in ("msg", "stat", "device"):
            job.pop(key)
        job.update(nozzle_temper=204.5, nozzle_target_temper=205)
        ams = job["ams"]
        ams["tray_exist_bits"] = "f"
        unit = ams["ams"][0]
        ams["ams"] = [{"id": "0", "humidity": "3", "tray": unit["tray"]}]
    if os.getenv("SIMULATE_STORAGE") == "1":
        path = Path("/tmp/report-override.json")
        message["print"].update(json.loads(path.read_bytes()) if path.exists()
                                else {"gcode_state": "IDLE", "mc_percent": 0})
    return json.dumps(message).encode()


def encode_size(n):
    return bytes([n & 127]) if n < 128 else bytes([128 + (n & 127)]) + encode_size(n >> 7)


async def reports(out):
    while True:
        data = struct.pack(">H", len(TOPIC)) + TOPIC + report()
        out.write(b"\x30" + encode_size(len(data)) + data)
        await out.drain()
        await asyncio.sleep(2)


async def mqtt(reader, writer):
    job = None
    try:
        while True:
            kind = (await reader.readexactly(1))[0] >> 4
            size = 0
            for i in range(4):
                byte = (await reader.readexactly(1))[0]
                size += (byte & 127) << (7*i)
                if byte < 128:
                    break
            if size > 65536:
                return
            data = await reader.readexactly(size)
            if kind == 1:
                if not data.endswith(Path("/printer/code").read_bytes()):
                    writer.write(b"\x20\x02\x00\x04")
                    return
                writer.write(b"\x20\x02\x00\x00")
            elif kind == 8 and TOPIC in data and job is None:
                writer.write(b"\x90\x03" + data[:2] + b"\x00")
                job = asyncio.create_task(reports(writer))
            elif kind == 12:
                writer.write(b"\xd0\x00")
            elif kind == 14:
                return
            elif kind == 3 and b"pushall" not in data:
                if os.getenv("SIMULATE_CONTROLS") != "1":
                    print("Unexpected MQTT command", flush=True)
                    return
                offset = 2 + int.from_bytes(data[:2], "big")
                payload = json.loads(data[offset:])
                action = payload.get("print", payload.get("system", {}))
                assert action["command"] in ("pause", "resume", "stop", "ledctrl",
                                              "ams_filament_drying", "ams_filament_setting")
                with open("/tmp/test-commands.jsonl", "a") as file:
                    file.write(json.dumps(action)+"\n")
            await writer.drain()
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        if job:
            job.cancel()
        writer.close()


async def copy(source, target):
    try:
        while data := await source.read(32768):
            target.write(data)
            await target.drain()
    except ConnectionError:
        pass
    finally:
        target.close()


# Measure connections at the synthetic printer, independent of go2rtc's accounting.
active = peak = opened = 0


def report_connections():
    pending = Path("/tmp/connection-counts.next")
    pending.write_text(f"{active} {peak} {opened}")
    pending.replace("/tmp/connection-counts")


async def camera(reader, writer):
    global active, peak, opened
    active += 1
    peak = max(active, peak)
    opened += 1
    report_connections()
    try:
        source, target = await asyncio.open_connection("127.0.0.1", 8554)
        await asyncio.gather(copy(reader, target), copy(source, writer))
    finally:
        active -= 1
        report_connections()



async def jpeg_camera(reader, writer):
    global active, peak, opened
    active += 1
    peak = max(active, peak)
    opened += 1
    report_connections()
    try:
        auth = await asyncio.wait_for(reader.readexactly(80), timeout=4)
        if auth != struct.pack("<IIII32s32s", 64, 0x3000, 0, 0, b"bblp", Path("/printer/code").read_bytes().strip()):
            return
        Path("/tmp/authenticated").touch()
        image = Path("/tmp/test.jpeg").read_bytes()
        header = struct.pack("<IIII", len(image), 0, 1, 0)
        while True:
            writer.write(header[:5])
            await writer.drain()
            await asyncio.sleep(0.02)
            writer.write(header[5:] + image)
            await writer.drain()
            await asyncio.sleep(0.5)
    except (ConnectionError, TimeoutError, asyncio.IncompleteReadError):
        pass
    finally:
        writer.close()
        active -= 1
        report_connections()


def jpeg_tls():
    # Only export public certificates to the test harness. The disposable
    # private keys never leave this synthetic printer.
    def make(name, path):
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        with tempfile.TemporaryDirectory() as temp:
            key = temp + "/mock.key"
            subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                            "-nodes", "-days", "1", "-subj", "/CN=" + name, "-keyout", key, "-out", path],
                           check=True, stderr=subprocess.DEVNULL)
            tls.load_cert_chain(path, key)
        return tls

    right = make(SERIAL, "/tmp/right.pem")
    wrong = make("OTHERPRINTER", "/tmp/wrong.pem")

    def choose(sock, name, original):
        if Path("/tmp/mismatch").exists():
            sock.context = wrong
    right.sni_callback = choose
    return right


async def main():
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    with tempfile.TemporaryDirectory() as temp:
        key, cert = temp+"/test.key", temp+"/test.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                        "-nodes", "-days", "1", "-subj", "/CN=fixture", "-keyout", key, "-out", cert],
                       check=True, stderr=subprocess.DEVNULL)
        context.load_cert_chain(cert, key)
    broker = await asyncio.start_server(mqtt, "0.0.0.0", 8883, ssl=context)
    video = await asyncio.start_server(camera, "0.0.0.0", 322, ssl=context)
    services = [broker, video]
    if os.getenv("SIMULATE_FRAMES") == "1":
        services.append(await asyncio.start_server(jpeg_camera, "0.0.0.0", 6000, ssl=jpeg_tls()))
    if os.getenv("SIMULATE_STORAGE") == "1":
        import ftps_fixture
        services.append(await ftps_fixture.start(context))
    await asyncio.gather(*(service.serve_forever() for service in services))


asyncio.run(main())
