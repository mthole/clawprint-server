"""Check the public installer without building containers or accessing a network."""
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

repo = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(repo / "scripts"))
import release


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.dist = self.root / "dist"
        self.dist.mkdir()
        for cpu in ("amd64", "arm64"):
            with tarfile.open(self.dist / f"clawprint-linux-{cpu}.tar.gz", "w:gz") as archive:
                entries = {
                    "manifest.json": [{"RepoTags": ["clawprint-server:" + release.VERSION], "Config": "config.json"}],
                    "config.json": {"architecture": cpu, "os": "linux", "config": {"User": "1000:1000", "Env": []}},
                }
                for name, item in entries.items():
                    data = json.dumps(item).encode()
                    entry = tarfile.TarInfo(name)
                    entry.size = len(data)
                    archive.addfile(entry, io.BytesIO(data))
        for name in release.FILES:
            dest = self.root / name
            dest.parent.mkdir(exist_ok=True, parents=True)
            dest.write_bytes((repo / name).read_bytes())
        patched = patch.multiple(release, ROOT=self.root, DIST=self.dist)
        patched.start()
        self.addCleanup(patched.stop)

    def test_reproducible_source_exactly_matches_installer(self):
        (self.root / "unlisted").write_text("test")
        release.build()
        archive = self.dist / (release.NAME + ".tar.gz")
        before = archive.read_bytes()
        release.build()
        self.assertEqual(archive.read_bytes(), before)
        with tarfile.open(archive) as bundle:
            self.assertEqual(set(bundle.getnames()),
                             {f"{release.NAME}/{name}" for name in (*release.FILES, "SHA256SUMS")})
            for name in release.FILES:
                data = bundle.extractfile(f"{release.NAME}/{name}").read()
                self.assertEqual(data, (repo / name).read_bytes())
        # A user can take this one file to a machine with only Python installed.
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "studio.py"
            script.write_bytes((self.root / "scripts/studio.py").read_bytes())
            help_text = subprocess.check_output([sys.executable, "-IB", "studio.py", "--help"], cwd=tmp)
            self.assertIn(b"--follow", help_text)

    def test_rejects_link_in_allowlist(self):
        target = self.root / "scripts/studio.py"
        target.unlink()
        target.symlink_to(self.root / "README.md")
        (self.root / "README.md").write_text("unlisted")
        with self.assertRaisesRegex(ValueError, "ordinary release file"):
            release.build()


if __name__ == "__main__":
    unittest.main()
