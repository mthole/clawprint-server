import ftplib
import io
import math
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
import warnings
import zipfile

repo = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(repo / "packaging"), str(repo / "scripts")]
import usage

REQUEST = dict(start=1735689600, task="42", job="Planter", plate=2, slots=["0:2", None, "128:0", "0:2"])
XML = b"""<config>
<plate><metadata key="index" value="1"/><metadata key="weight" value="42"/></plate>
<plate><metadata key="index" value="2"/><metadata key="weight" value="16.4"/>
<filament id="3" used_g="4.4"/><filament id="1" used_g="10"/><filament id="4" used_g="2"/>
</plate></config>"""


def archive(xml=XML, name=usage.META, duplicate=False):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr(name, xml)
        if duplicate:
            with warnings.catch_warnings():
                warnings.simplefilter("ignore")
                z.writestr(name, xml)
    return data


class FakeFTP:
    def size(self, file):
        if file.startswith("/cache/") and file.endswith(".gcode.3mf"):
            return 1024
        raise ftplib.error_perm("550 not found")

    def sendcmd(self, cmd):
        return "213 20250101000000"


class AccountingTests(unittest.TestCase):
    def test_correct_plate_ht_and_combined_slots(self):
        result = usage.estimate(archive(), REQUEST)
        self.assertEqual(result["grams"], {"0:2": 12, "128:0": 4.4})
        self.assertEqual(result["request"], REQUEST)
        self.assertTrue(math.isclose(result["total"], sum(result["grams"].values())))

    def test_missing_or_duplicate_data(self):
        for sample in (archive(name="Metadata/slice_info.xml"), archive(duplicate=True),
                       archive(XML.replace(b'value="1"', b'value="2"')),
                       archive(XML.replace(b'id="3"', b'id="1"')),
                       archive(XML.replace(b'id="3"', b'id="2"')),
                       archive(XML.replace(b'id="3"', b'id="0"')),
                       archive(XML.replace(b'16.4', b'16.7')),
                       archive(XML.replace(b'"4.4"', b'"nan"')),
                       archive(XML.replace(b'"10"', b'"-10"')),
                       archive(XML.replace(b'</plate>', b'<object skipped="true"/></plate>')),
                       archive(b"<!DOCTYPE x>" + XML), archive(b"x" * (usage.MAX_XML + 1))):
            with self.assertRaises(ValueError):
                usage.estimate(sample, REQUEST)

    def test_exact_recent_filename_only(self):
        ftp = FakeFTP()
        self.assertEqual(usage.target(ftp, REQUEST)[0], "/cache/Planter.gcode.3mf")
        with patch.object(ftp,"size",side_effect=lambda file: FakeFTP().size("/cache"+file)):
            self.assertRaises(ValueError,usage.target,ftp,REQUEST)
        with patch.object(ftp,"size",side_effect=lambda file: FakeFTP().size("/cache"+file) if not file.startswith("/cache/") else FakeFTP().size("/missing")):
            self.assertEqual(usage.target(ftp,REQUEST)[0], "/Planter.gcode.3mf")
        for job in ("../folder", "cmd\r\nDELE", "a/b", "*", "bad\\path", "x"*201, "\x00", "  "):
            with self.assertRaises(ValueError):
                usage.target(ftp, dict(REQUEST, job=job))
        for stale in [-1000, 2000]:
            with self.assertRaises(ValueError):
                usage.target(ftp, dict(REQUEST, start=REQUEST["start"]+stale))
        for size in (1024, 0, usage.MAX_MODEL + 1):
            with patch.object(ftp, "size", return_value=size), self.assertRaises(ValueError):
                usage.target(ftp, REQUEST)

    def test_changed_task_cannot_publish_a_balance(self):
        with usage.tempfile.TemporaryDirectory() as d:
            root = Path(d)
            path = root / "request.json"
            with patch.object(usage, "fetch", return_value=usage.estimate(archive(), REQUEST)):
                path.write_text(usage.json.dumps(dict(REQUEST, task="46")))
                usage.process(root, REQUEST)
                self.assertFalse((root / "usage.json").exists())
                path.write_text(usage.json.dumps(REQUEST))
                usage.process(root, REQUEST)
                self.assertTrue((root / "usage.json").is_file())


if __name__ == "__main__":
    unittest.main()
