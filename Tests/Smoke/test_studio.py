import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

repo = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(repo / "packaging"), str(repo / "scripts")]
import usage
import studio


class ReceiptTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dir = Path(temp.name)
        self.path = self.dir / "part.3mf"
        self.write()
        self.proof = json.loads(json.dumps(studio.read_slice(self.path)))
        self.request = dict(start=self.proof["sliced"], task="93", job="Planter_Base",
                            plate=1, layers=154, slots=["0:2", None, "128:0"])

    def write(self, second=False, skipped=False, weight="19.5"):
        with zipfile.ZipFile(self.path, "w") as z:
            z.writestr("3D/3dmodel.model", '<model xmlns="test"><metadata name="Title">Planter</metadata></model>')
            p = '<plate><metadata key="plater_id" value="1"/><metadata key="plater_name" value="Base"/></plate>'
            z.writestr("Metadata/model_settings.config", '<config>'+p*(2 if second else 1)+'</config>')
            z.writestr("Metadata/plate_1.gcode", '; total layer number: 154\n; total filament weight [g] : '+weight+'\n')
            z.writestr(usage.META, '<config><plate><metadata key="index" value="1"/>'
                '<metadata key="weight" value="19.5"/><filament id="1" used_g="6"/>'
                '<filament id="3" used_g="13.5"/><object skipped="'+str(skipped).lower()+'"/></plate></config>')

    def test_local_receipt_checks_identity_and_minimizes(self):
        self.assertEqual(self.proof["jobHash"], hashlib.sha256(b"Planter_Base").hexdigest())
        self.assertNotIn("Planter", json.dumps(self.proof))
        self.assertEqual(usage.match_receipt([self.proof], self.request)["grams"], {"0:2":6, "128:0":13.5})
        for change in (dict(job="Planter"), dict(plate=2), dict(layers=0), dict(layers=153),
                       dict(slots=["0:0"]), dict(start=self.proof["sliced"]-125),
                       dict(start=self.proof["sliced"]+1801)):
            with self.assertRaises(ValueError):
                usage.match_receipt([self.proof],dict(self.request,**change))
        for inputs in ([],[self.proof]*2,[dict(self.proof,total=24)],
                       [dict(self.proof,filaments={"0":19.5})],
                       [dict(self.proof,filaments={"1":-2,"3":21.5})]):
            with self.assertRaises(ValueError):
                usage.match_receipt(inputs,self.request)
        for change in (dict(skipped=True),dict(second=True),dict(weight="21")):
            self.write(**change)
            with self.assertRaises(ValueError):
                studio.read_slice(self.path)

    def test_never_replace_a_different_weight_for_the_same_job(self):
        pending = self.dir / "request.json"
        pending.write_text(json.dumps(self.request))
        verified = usage.match_receipt([self.proof],self.request)
        usage.publish(self.dir,verified)
        usage.publish(self.dir,verified)
        with self.assertRaises(ValueError):
            usage.publish(self.dir,dict(verified,grams={"0:2":19.5}))
        pending.write_text(json.dumps(dict(self.request,task="94")))
        self.assertFalse(usage.publish(self.dir,verified))
        self.assertEqual(json.loads((self.dir/"usage.json").read_text()),verified)

    def test_follow_submits_only_new_stable_estimates_to_verified_ssh_host(self):
        when = self.path.stat().st_mtime
        calls = []

        def send(proofs):
            calls.append(json.loads(json.dumps(proofs)))
            return len(calls) > 1

        watch = studio.Follower(when+1, send)
        watch.tick([self.path], when+10)  # slice preceded operator consent
        self.assertEqual(calls, [])
        watch = studio.Follower(when-1, send)
        watch.tick([self.path], when+0.25)
        self.assertEqual(calls, [])  # still being written
        watch.tick([self.path], when+3)
        watch.tick([self.path], when+4)
        self.assertEqual(calls, [[self.proof]])
        watch.tick([self.path], when+20)  # server did not see the print at first
        watch.tick([self.path], when+31)
        watch.tick([self.path], when+241)
        self.assertEqual(calls, [[self.proof], [self.proof]])
        command = studio.ssh_command("owner@print-box.local", "clawprint-server-1")
        self.assertIn("StrictHostKeyChecking=yes", command)
        self.assertIn("BatchMode=yes", command)
        self.assertEqual(command[-6:], ["docker", "exec", "-i", "clawprint-server-1", "/app/entrypoint", "usage"])
        with patch("studio.subprocess.run") as execute:
            execute.return_value.returncode = 0
            self.assertTrue(studio.submit(command, calls[-1]))
            self.assertEqual(json.loads(execute.call_args.kwargs["input"]), [self.proof])
            self.assertNotIn(b"Planter", execute.call_args.kwargs["input"])
            self.assertNotIn(str(self.path), str(execute.call_args))
            self.assertNotIn("jobHash", str(execute.call_args.args))
        for value in ["-opt","a b","a;whoami","bad$0","bad\n","", "../test"]:
            with self.assertRaises(ValueError):
                studio.ssh_command(value, "server")
            with self.assertRaises(ValueError):
                studio.ssh_command("box", value)

    def test_follow_target_is_a_single_opaque_id(self):
        base = studio.ssh_command("server", "clawprint-server-1")
        for printer in ["8a3d29bc", "8a3d29bc-a13f-4020-a143-123456789abc"]:
            self.assertEqual(studio.ssh_command("server", "clawprint-server-1", printer), base + [printer])
        for invalid in ["", "H2C", "-oStrictHostKeyChecking=no", "../file", "ABCDEF12", "12345678 run",
                        "12345678;exit", "12345678\n", "12345678-", "012345678", "a0b0c0d0$VAR"]:
            with self.assertRaises(ValueError):
                studio.ssh_command("server", "clawprint-server-1", invalid)
        for flags in [["--printer", "8a3d29bc"], ["--follow", "server", "--printer", "8a3d29bc", "--printer", "12345678"]]:
            with patch.object(sys, "argv", ["studio.py", *flags]), patch("sys.stderr", io.StringIO()):
                with self.assertRaises(SystemExit):
                    studio.main()

    def test_follow_expiration_and_fail_closed_on_ambiguous_slices(self):
        when = self.path.stat().st_mtime
        calls = []
        watch = studio.Follower(when-1, lambda records: calls.append(records))
        watch.tick([self.path], when+3)
        watch.tick([self.path], when+1850)
        self.assertEqual(len(calls), 1)
        watch = studio.Follower(when-1, lambda records: calls.append(records))
        watch.tick([self.path] * 13, when+4)
        self.assertEqual(len(calls), 1)
        self.write(skipped=True)
        watch.tick([self.path], when+8)
        self.assertEqual(len(calls), 1)

    def test_password_source_prefers_configured_file(self):
        code = self.dir / "fixture"
        code.write_text("fixture")
        with patch.dict("os.environ",{"PRINTER_ACCESS_CODE":"placeholder"},clear=True):
            self.assertEqual(usage.credential(), "placeholder")
            with patch.dict("os.environ",{"PRINTER_ACCESS_CODE_FILE":str(code)}):
                self.assertEqual(usage.credential(), "fixture")


if __name__ == "__main__":
    unittest.main()
