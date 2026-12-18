"""A balanced print percentage is not an extrusion measurement."""
from io import BytesIO
import json
from pathlib import Path
import sys
import tempfile
import unittest
import zipfile

repo = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(repo / "packaging"), str(repo / "scripts")]
import studio
import usage


GCODE = b"""; total filament length [mm] : 100
M83
T0 H-1
; layer num/total_layer_count: 1/3
G1 X12.7 E60
G1 E-2
; layer num/total_layer_count: 2/3
G1 E2
G2 X72 E10 ; E7
; layer num/total_layer_count: 3/3
G1 E30
"""


class LayerTests(unittest.TestCase):
    def test_net_path_per_layer(self):
        self.assertEqual(studio._read_extrusion(BytesIO(GCODE), 3, 1, 50), [0, 29, 35, 50])
        for a, b in [(b"M83", b"M82"), (b"E30", b"E300"), (b"T0", b"T1"),
                     (b"2/3", b"3/3"), (b"1/3", b"1/5"), (b"E10", b"Ebad")]:
            self.assertIsNone(studio._read_extrusion(BytesIO(GCODE.replace(a, b)), 3, 1, 50))

    def test_enrichment_never_changes_verified_totals(self):
        q = dict(job="Box", start=100, plate=1, layers=3, slots=["128:0"])
        original = dict(request=q, grams={"128:0":50}, total=50, at=101)
        estimate = dict(original, layerGrams={"128:0":[0,29,35,50]})
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root/"request.json").write_text(json.dumps(q))
            self.assertTrue(usage.publish(root, original))
            self.assertTrue(usage.publish(root, estimate))
            self.assertTrue(usage.publish(root, original))
            self.assertEqual(json.loads((root/"usage.json").read_text()), estimate)
            with self.assertRaises(ValueError):
                usage.publish(root, dict(estimate, layerGrams={"128:0":[0,5,35,50]}))
            with self.assertRaises(ValueError):
                usage.publish(root, dict(estimate, total=40))

    def test_receipt_or_ftps_bound_to_same_slot(self):
        q = dict(job="Box", start=100, plate=1, layers=3, slots=["128:0"])
        proof = dict(sliced=100, jobHash=usage.hashlib.sha256(b"Box").hexdigest(), plate=1, layers=3,
                     total=50, filaments={"1":50}, cumulative=[0,29,35,50])
        answer = usage.match_receipt([proof], q)
        self.assertEqual(answer["layerGrams"], {"128:0":[0,29,35,50]})
        for bad in ([0,12,50], [0,50,4,50], [0,10,11,15], [0,5,float('nan'),50], [0,True,4,50]):
            with self.assertRaises(ValueError):
                usage.match_receipt([dict(proof,cumulative=bad)], q)
        archive = BytesIO()
        with zipfile.ZipFile(archive,"w") as z:
            z.writestr("Metadata/plate_1.gcode", GCODE)
            z.writestr(usage.META, '<config><plate><metadata key="index" value="1"/>'
                       '<metadata key="weight" value="50"/><filament id="1" used_g="50"/></plate></config>')
        self.assertEqual(usage.estimate(archive,q)["layerGrams"], answer["layerGrams"])


if __name__ == "__main__":
    unittest.main()
