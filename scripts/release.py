"""Create reproducible portable bundles from two tested docker-save archives.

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
import zipfile

ROOT = Path(__file__).resolve().parents[1]
DIST = ROOT / "dist"
FILES = ("clawprint", "compose.yaml", "go2rtc.yaml", "QUICKSTART.md", "LICENSE",
         "NOTICE.md", "SECURITY.md", "ARCHITECTURE.md")
VERSION = re.search(r"^version=([0-9.]+)$", (ROOT / "clawprint").read_text(), re.M)[1]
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
    members = {name: (ROOT / name).read_bytes() for name in FILES}
    members["SHA256SUMS"] = "".join(map(checksum, images)).encode()
    zip_path = DIST / (NAME + ".zip")
    tar_path = DIST / (NAME + ".tar.gz")
    with zipfile.ZipFile(zip_path, "w") as z:
        for name, data in members.items():
            entry = zipfile.ZipInfo(f"{NAME}/{name}")
            entry.create_system = 3
            entry.external_attr = (0o100755 if name == "clawprint" else 0o100644) << 16
            z.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)
    with tar_path.open("wb") as f, gzip.GzipFile(fileobj=f, mode="wb", mtime=0, filename="") as gz:
        with tarfile.open(mode="w|", fileobj=gz) as t:
            for name, data in members.items():
                info = tarfile.TarInfo(f"{NAME}/{name}")
                info.mode = 0o755 if name == "clawprint" else 0o644
                info.size = len(data)
                t.addfile(info, io.BytesIO(data))
    with zipfile.ZipFile(zip_path) as z, tarfile.open(tar_path) as t:
        if sorted(z.namelist()) != sorted(t.getnames()) or len(z.namelist()) != len(members):
            raise ValueError("Bundle manifests differ")
        for name, data in members.items():
            item = f"{NAME}/{name}"
            if z.read(item) != data or t.extractfile(item).read() != data:
                raise ValueError("Bundle payload differs from source")
    (DIST / "SHA256SUMS").write_text("".join(map(checksum, [zip_path, tar_path] + images)))
    print(f"Verified {len(members)} installer files and both Linux architectures.")


if __name__ == "__main__":
    build()
