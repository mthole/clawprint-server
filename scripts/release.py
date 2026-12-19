"""Create one reproducible Linux installer from two tested docker-save archives.

Run from a clean release checkout with gzip-compressed image archives in dist/.
The installer only contains this allowlist and the two image checksums.
"""
import gzip
import hashlib
import io
import json
from pathlib import Path
import re
import tarfile

ROOT = Path(__file__).resolve().parents[1]
DIST = ROOT / "dist"
FILES = ("clawprint", "compose.yaml", "go2rtc.yaml", "packaging/camera.sh", "QUICKSTART.md", "LICENSE",
         "NOTICE.md", "SECURITY.md", "ARCHITECTURE.md", "scripts/studio.py")
VERSION = re.search(r"^version=([0-9.]+(?:-dev)?)$", (ROOT / "clawprint").read_text(), re.M)[1]
NAME = f"clawprint-{VERSION}"


def check_image(cpu):
    path = DIST / f"clawprint-linux-{cpu}.tar.gz"
    with tarfile.open(path, "r:gz") as image:
        manifest = json.load(image.extractfile("manifest.json"))
        if len(manifest) != 1 or manifest[0]["RepoTags"] != ["clawprint-server:" + VERSION]:
            raise ValueError(f"Wrong image count or tag in {path.name}")
        config = json.load(image.extractfile(manifest[0]["Config"]))
        if (config["os"], config["architecture"]) != ("linux", cpu):
            raise ValueError("Wrong image platform")
        if config["config"].get("User") != "1000:1000":
            raise ValueError("Unexpected image user")
        for item in config["config"]["Env"]:
            if item.split("=", 1)[0] not in {"PATH", "CLAWPRINT_DATA", "PORT", "PYTHONDONTWRITEBYTECODE", "LANG"}:
                raise ValueError("Unexpected baked-in environment")
    return path


def checksum(file):
    digest = hashlib.sha256()
    with file.open("rb") as f:
        for chunk in iter(lambda: f.read(1024*1024), b""):
            digest.update(chunk)
    return f"{digest.hexdigest()}  {file.name}\n"


def build():
    images = [check_image(cpu) for cpu in ("amd64", "arm64")]
    # Ship reviewed sources unchanged. Only the checksum file is generated.
    members = {}
    for name in FILES:
        path = ROOT / name
        if path.is_symlink() or not path.is_file() or path.resolve() != path:
            raise ValueError(f"Expected an ordinary release file: {name}")
        members[name] = path.read_bytes()
    members["SHA256SUMS"] = "".join(map(checksum, images)).encode()
    tar_path = DIST / (NAME + ".tar.gz")
    with tar_path.open("wb") as f, gzip.GzipFile(fileobj=f, mode="wb", mtime=0, filename="") as gz:
        with tarfile.open(mode="w|", fileobj=gz) as t:
            for name, data in members.items():
                info = tarfile.TarInfo(f"{NAME}/{name}")
                info.mode = 0o755 if name == "clawprint" else 0o644
                info.size = len(data)
                t.addfile(info, io.BytesIO(data))
    with tarfile.open(tar_path) as t:
        if sorted(t.getnames()) != sorted(f"{NAME}/{name}" for name in members):
            raise ValueError("Installer manifest differs from allowlist")
        for name, data in members.items():
            item = t.getmember(f"{NAME}/{name}")
            if not item.isfile() or item.mode != (0o755 if name == "clawprint" else 0o644):
                raise ValueError("Unexpected installer file type or permissions")
            if t.extractfile(item).read() != data:
                raise ValueError("Bundle payload differs from source")
    (DIST / "SHA256SUMS").write_text("".join(map(checksum, [tar_path] + images)))
    print(f"Verified {len(members)} installer files and both Linux architectures.")


if __name__ == "__main__":
    build()
