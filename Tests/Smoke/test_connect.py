"""Guided setup uses the local operator and one explicit, read-only recipient."""
import contextlib
import io
from pathlib import Path
import json
import os
import pty
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "packaging"))
import printers as p

CLIENT = "web-" + "c" * 12
PHONE = "a" * 12
EDITOR = "editor-" + "b" * 12
NEW = "Workshop\n10.18.4.11\nEXAMPLEH2C00002\nEXAMPLE1\n"


class GuidedSetupTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = base = Path(temp.name)
        self.file = base / "printers.json"
        self.keys = base / "codes"
        for name in ("codes", "viewers", "printers", "pairing"):
            (base / name).mkdir()
        self.phone = base / "pairing" / ("device-" + "a" * 64)
        self.phone.write_text("0")
        self.web = base / "viewers" / ("web-" + "c" * 64)
        self.web.write_text(str(int(time.time()) + 900))
        (base / "viewers" / ("editor-" + "b" * 64)).write_text(str(int(time.time()) + 900))
        (base / "viewers/ha-room").write_text("b" * 64)
        self.primary = str(uuid.uuid4())
        self.file.write_text(json.dumps(dict(schema=1, legacyPrinterID=self.primary, printers=[
            dict(id=self.primary, serialDigest=p.digest("EXAMPLEH2C00001"),
                 enabled=True, removed=False, grants={}, controls=False, usage=False)
        ])))
        for ctx in (patch.multiple(p, DATA=base, KEYS=self.keys, CATALOG=self.file),
                    patch.dict(os.environ, PRINTER_HOST="10.18.4.10", CLAWPRINT_PAIRING="1"),
                    patch.object(p, "check_printer")):
            ctx.start()
            self.addCleanup(ctx.stop)

    def operator(self, *args):
        output = io.StringIO()
        with patch.object(sys, "stdin", io.StringIO(NEW)), contextlib.redirect_stdout(output):
            p.operate(list(args))
        return output.getvalue()

    def test_new_machine_has_only_the_selected_reader(self):
        for client in (PHONE, CLIENT, EDITOR):
            with self.subTest(client=client):
                before = self.file.read_text()
                self.operator("choices", client)
                self.assertEqual(before, self.file.read_text())
                self.operator("add", "--for", client)
                new = p.load()["printers"][-1]
                grant = p.setup_client(client)
                self.assertEqual(list(new["grants"]), [grant])
                self.assertFalse(new["grants"][grant]["edit"] or new["controls"] or new["usage"])
                self.assertEqual(new["cameraMode"], "on-demand")
                self.assertNotIn("EXAMPLE1", self.file.read_text())
                self.file.write_text(before)

    def test_unpaired_expired_ambiguous_and_other_roles_fail_before_connect(self):
        self.web.write_text(str(int(time.time())-10))
        (self.base / "pairing" / ("device-" + "a" * 12 + "0" * 52)).write_text("0")
        for client in (PHONE, CLIENT, "proxy", "ha-room", "camera-guest", "web-" + "d" * 12,
                       "web-abc", "abc\n", "editor-" + "b" * 12 + " --edit", "a" * 64):
            with self.subTest(client=client), self.assertRaises(SystemExit):
                self.operator("add", "--for", client)
        p.check_printer.assert_not_called()
        self.assertFalse(list(self.keys.iterdir()))
        self.assertEqual(len(p.load()["printers"]), 1)

    def test_device_disconnected_while_checking_the_printer(self):
        p.check_printer.side_effect = lambda *_: self.phone.unlink()
        with self.assertRaises(SystemExit):
            self.operator("add", "--for", PHONE)
        self.assertFalse(list(self.keys.iterdir()))
        self.assertEqual(len(p.load()["printers"]), 1)

    def test_sharing_keeps_earlier_permissions_and_never_creates_a_printer(self):
        self.operator("add")
        second = p.load()["printers"][1]
        self.assertEqual(second["grants"], {})
        name = second["id"][:8]
        self.assertIn("available to share", self.operator("choices", CLIENT))
        self.operator("share", name, CLIENT)
        self.operator("grant", name, EDITOR, "--edit")
        raw = self.file.read_bytes()
        for target in (CLIENT, EDITOR):
            self.operator("share", name, target)
        self.operator("share", self.primary[:8], PHONE)
        self.assertEqual(self.file.read_bytes(), raw)
        self.assertFalse(p.load()["printers"][1]["grants"][p.setup_client(CLIENT)]["edit"])
        self.operator("disable", name)
        with self.assertRaises(SystemExit):
            self.operator("share", name, PHONE)
        self.operator("remove", name)
        with self.assertRaises(SystemExit):
            self.operator("share", name, PHONE)
        p.check_printer.assert_called_once()

    def test_empty_installation_after_removal(self):
        self.operator("remove", self.primary[:8])
        self.assertIn("iPhone", self.operator("choices", PHONE))
        self.operator("add", "--for", PHONE)
        catalog = p.load()
        self.assertEqual(catalog["legacyPrinterID"], self.primary)
        self.assertTrue(catalog["printers"][0]["removed"])
        self.assertEqual(len(catalog["printers"][1]["grants"]), 1)
        self.assertNotEqual(catalog["printers"][1]["id"], self.primary)

    def test_terminal_walkthrough(self):
        shutil.copy(ROOT / "clawprint", self.base)
        (self.base / ".env").touch()
        docker = self.base / "docker"
        docker.write_text("""#!/bin/sh
set -eu
echo "$*" >> ops
case "$1 $2" in
"compose version") ;;
"info --format") echo aarch64;;
"compose --env-file")
    case "$6" in
    up) ;;
    exec)
        case "${11}" in
        choices|share|list) ;;
        add)
            read -r label && read -r host && read -r serial && read -r code
            test "$label/$host/$serial/$code" = "Workshop/10.18.4.11/EXAMPLEH2C00002/EXAMPLE1";;
        *) exit 4;;
        esac;;
    *) exit 3;;
    esac;;
*) exit 2;;
esac
""")
        docker.chmod(0o755)
        for entry, success, restart in [(b"abcd1234\nyes\n", True, False),
                                        (b"abcd1234\nno\n", False, False),
                                        (b"\n10.18.4.11\nEXAMPLEH2C00002\nWorkshop\nyes\nEXAMPLE1\n", True, True)]:
            with self.subTest(entry=entry[:3]):
                log = self.base / "ops"
                log.write_text("")
                parent, child = pty.openpty()
                try:
                    env = dict(PATH=f"{self.base}:/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(self.base))
                    with subprocess.Popen(["./clawprint", "printers", "connect", CLIENT], env=env,
                                          stdin=child, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                          cwd=self.base) as proc:
                        os.write(parent, entry)
                        try:
                            output = proc.communicate(timeout=8)[0]
                        except subprocess.TimeoutExpired:
                            proc.kill()
                            proc.wait()
                            raise
                finally:
                    os.close(parent)
                    os.close(child)
                self.assertEqual(proc.returncode == 0, success, output)
                actions = log.read_text()
                self.assertIn("printers choices " + CLIENT, actions)
                self.assertNotIn("EXAMPLE1", actions + output.decode())
                self.assertEqual(" up --detach" in actions, restart)
                self.assertEqual("printers add --for " + CLIENT in actions, restart)
                self.assertEqual("printers share abcd1234 " + CLIENT in actions, success and not restart)


if __name__ == "__main__":
    unittest.main()
