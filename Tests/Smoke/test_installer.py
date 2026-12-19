"""Test a first install in the system's actual /bin/sh. No Docker, printer or network."""
from pathlib import Path
import hashlib
import os
import pty
import re
import shutil
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[2] / "clawprint"
VERSION = re.search(r"^version=([0-9.]+(?:-dev)?)$", SOURCE.read_text(), re.M)[1]

DOCKER = """#!/bin/sh
set -eu
case "$1 $2" in
    "info --format") echo "$TEST_ARCH" ;;
    "image inspect") test -f loaded ;;
    "load --input") test "$(cat "$3")" = "sample-image" && touch loaded ;;
    "compose version") exit 0 ;;
    "compose --env-file")
        test -z "${FORBID_COMPOSE:-}"
        case "$4 $6" in
            "-f config") exit 0 ;;
            "-f run") cat >/dev/null ;;
            "-f up") test -f loaded ;;
            *) exit 4 ;;
        esac ;;
    *) exit 3 ;;
esac
"""

CURL = """#!/bin/sh
set -eu
while [ "$#" -gt 0 ]; do
    case "$1" in
        https://*) printf '%s' "$1" > download ;;
        -o) printf 'sample-image' > "$2"; exit 0 ;;
    esac
    shift
done
exit 1
"""


class InstallerTests(unittest.TestCase):
    def test_prepare_downloads_before_downtime_without_setup(self):
        with tempfile.TemporaryDirectory(prefix="clawprint upgrade ") as root:
            cwd = Path(root)
            shutil.copy(SOURCE, cwd)
            for name, script in (("docker", DOCKER), ("curl", CURL)):
                (cwd / name).write_text(script)
                (cwd / name).chmod(0o755)
            digest = hashlib.sha256(b"sample-image").hexdigest()
            (cwd / "SHA256SUMS").write_text(f"{digest}  clawprint-linux-arm64.tar.gz\n")
            env = {"PATH": f"{cwd}:/usr/bin:/bin:/usr/sbin:/sbin", "TEST_ARCH": "aarch64", "FORBID_COMPOSE": "1"}
            for arguments, ok in ((["prepare", "extra"], False), (["prepare"], True), (["prepare"], True)):
                result = subprocess.run(["./clawprint", *arguments], cwd=root, env=env,
                                        stdin=subprocess.DEVNULL, capture_output=True, timeout=8)
                self.assertEqual(result.returncode == 0, ok, result.stderr)
                self.assertEqual((cwd / "loaded").exists(), ok)
                self.assertFalse((cwd / ".env").exists())

    def install(self, docker_arch, arch, valid=True):
        with tempfile.TemporaryDirectory(prefix="clawprint test ") as root:
            cwd = Path(root)
            shutil.copy(SOURCE, cwd)
            for name, contents in (("docker", DOCKER), ("curl", CURL)):
                path = cwd / name
                path.write_text(contents)
                path.chmod(0o755)
            filename = f"clawprint-linux-{arch}.tar.gz"
            expected = hashlib.sha256(b"sample-image").hexdigest() if valid else "0"*64
            (cwd / "SHA256SUMS").write_text(f"{expected}  {filename}\n")
            env = {"PATH":f"{cwd}:/usr/bin:/bin:/usr/sbin:/sbin", "TEST_ARCH":docker_arch,
                   "LANG":os.getenv("LANG","en_US.UTF-8"), "HOME":root}
            parent, child = pty.openpty()
            try:
                with subprocess.Popen(["./clawprint","setup"], cwd=root, env=env,
                                     stdin=child, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
                    os.write(parent, b"10.7.0.10\n10.7.0.20\nEXAMPLEH2C00001\nShop H2C\nEXAMPLE1\n")
                    try:
                        output = proc.communicate(timeout=15)[0]
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()
                        raise
            finally:
                os.close(parent)
                os.close(child)
            self.assertEqual((cwd / "download").read_text(),
                f"https://github.com/mthole/clawprint-server/releases/download/v{VERSION}/{filename}")
            if not valid:
                self.assertNotEqual(proc.returncode,0)
                self.assertIn(b"Incorrect server checksum", output)
                self.assertFalse((cwd / "loaded").exists())
                self.assertFalse((cwd / ".env").exists())
                return
            self.assertEqual(proc.returncode, 0, output)
            configuration = (cwd / ".env").read_text()
            self.assertIn("PRINTER_NAME=Shop H2C\n", configuration)
            self.assertNotIn("EXAMPLE1", configuration)
            self.assertIn("CLAWPRINT_CONTROLS=0\n", configuration)
            self.assertIn("CLAWPRINT_USAGE=0\n", configuration)
            self.assertIn("CLAWPRINT_RELAY=1\n", configuration)
            self.assertIn("CLAWPRINT_CAMERA_MODE=on-demand\n", configuration)
            original = configuration.replace("CLAWPRINT_CAMERA_MODE=on-demand\n", "")
            (cwd / ".env").write_text(original)
            for mode in ("printing","always","always","on-demand"):
                subprocess.run(["./clawprint","camera-mode",mode],cwd=root,env=env,check=True,
                               stdout=subprocess.PIPE,timeout=10)
                lines=(cwd / ".env").read_text().splitlines()
                self.assertEqual([l for l in lines if l],original.splitlines()+["CLAWPRINT_CAMERA_MODE="+mode])
            saved = (cwd / ".env").read_text()
            for mode in ("bogus","yes","always\nCLAWPRINT_CONTROLS=1"):
                result = subprocess.run(["./clawprint","camera-mode",mode],cwd=root,env=env,
                                        capture_output=True,timeout=10)
                self.assertNotEqual(result.returncode,0)
                self.assertEqual((cwd / ".env").read_text(),saved)
            # Permission flags are independent. Start from legacy files, confirm
            # opt-in, and reject malformed input without changing configuration.
            for action, key in (("usage", "CLAWPRINT_USAGE"), ("controls", "CLAWPRINT_CONTROLS")):
                for present in (True, False):
                    base = configuration if present else configuration.replace(key + "=0\n", "")
                    (cwd / ".env").write_text(base)
                    for invalid in (["on"], ["off", "extra"], ["other"]):
                        result = subprocess.run(["./clawprint", action, *invalid], cwd=root, env=env,
                            input=b"no\n", capture_output=True, timeout=8)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertEqual((cwd / ".env").read_text(), base)
                    for value, bit in (("on","1"), ("off","0")):
                        result = subprocess.run(["./clawprint", action, value], cwd=root, env=env,
                            input=b"yes\n", capture_output=True, timeout=8)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        lines = (cwd / ".env").read_text().splitlines()
                        self.assertEqual([l for l in lines if l.startswith(key + "=")], [key + "=" + bit])
                        self.assertEqual([l for l in lines if l and not l.startswith(key + "=")],
                                         [l for l in base.splitlines() if l and not l.startswith(key + "=")])
            # Simulate a pre-relay installation and change only the new policy.
            legacy = configuration.replace("CLAWPRINT_RELAY=1\n", "")
            (cwd / ".env").write_text(legacy)
            for action, expected in [("off", "0"), ("off", "0"), ("on", "1")]:
                subprocess.run(["./clawprint", "notifications", action], cwd=root, env=env,
                               input=b"yes\n", stdout=subprocess.PIPE, timeout=8, check=True)
                lines = (cwd / ".env").read_text().splitlines()
                self.assertTrue(all(line in lines for line in legacy.splitlines()))
                self.assertEqual([l for l in lines if l.startswith("CLAWPRINT_RELAY=")],
                                 ["CLAWPRINT_RELAY=" + expected])

    def test_first_download_and_display_name(self):
        for docker_arch, arch in (("aarch64","arm64"),("arm64","arm64"),
                                  ("x86_64","amd64"),("amd64","amd64")):
            with self.subTest(architecture=docker_arch):
                self.install(docker_arch,arch)

    def test_bad_download_never_loaded(self):
        self.install("arm64","arm64",valid=False)


if __name__ == "__main__":
    unittest.main()
