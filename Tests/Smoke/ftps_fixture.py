"""Implicit FTPS fixture for the disposable printer network only.

Serves one in-memory synthetic archive. No path from a client is opened.
"""

import asyncio
import os
from datetime import datetime, timezone
from io import BytesIO
from pathlib import Path
import zipfile

NAME = "/cache/Offline sample.gcode.3mf"
XML = b"""<config><plate><metadata key="index" value="1"/>
<metadata key="weight" value="35.0"/><filament id="1" used_g="35.0"/></plate></config>"""


async def start(context):
    model = BytesIO()
    xml = XML.replace(b"35.0", b"49.0") if os.getenv("SIMULATE_SECOND") == "1" else XML
    with zipfile.ZipFile(model, "w") as z:
        z.writestr("Metadata/slice_info.config", xml)
    content = model.getvalue()

    async def serve(reader, writer):
        def reply(line):
            writer.write((line + "\r\n").encode())

        sent = asyncio.Event()

        async def data(_reader, output):
            try:
                output.write(content)
                await output.drain()
            finally:
                output.close()
                sent.set()

        passive = None
        stamp = datetime.now(timezone.utc).strftime("%Y%m%d%H%M%S")
        try:
            reply("220 Test printer")
            authenticated = protected = False
            while line := await asyncio.wait_for(reader.readline(), timeout=10):
                verb, _, arg = line.rstrip(b"\r\n").partition(b" ")
                if verb == b"USER" and arg == b"bblp":
                    reply("331 Password required")
                elif verb == b"PASS":
                    authenticated = arg == Path("/printer/code").read_bytes()
                    reply("230 Ready" if authenticated else "530 Bad login")
                elif not authenticated:
                    reply("530 Login required")
                elif verb in (b"PBSZ", b"TYPE"):
                    reply("200 OK")
                elif verb == b"PROT" and arg == b"P":
                    protected = True
                    reply("200 OK")
                elif verb == b"PASV" and protected and not passive:
                    passive = await asyncio.start_server(data, "0.0.0.0", 0, ssl=context)
                    port = passive.sockets[0].getsockname()[1]
                    reply(f"227 Entering Passive Mode (127,0,0,1,{port//256},{port%256})")
                elif arg != NAME.encode():
                    reply("550 No such file")
                elif verb == b"SIZE":
                    reply(f"213 {len(content)}")
                elif verb == b"MDTM":
                    reply("213 " + stamp)
                elif verb == b"RETR" and passive and protected:
                    reply("150 Sending archive")
                    await asyncio.wait_for(sent.wait(), timeout=10)
                    reply("226 Done")
                else:
                    reply("502 Unsupported")
                await writer.drain()
        except (ConnectionError, TimeoutError):
            pass
        finally:
            if passive:
                passive.close()
                await passive.wait_closed()
            writer.close()

    return await asyncio.start_server(serve, "0.0.0.0", 990, ssl=context)
