"""Prepare signed metadata only after a versioned, tested GitHub release is live."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import xml.etree.ElementTree as ET

parser = argparse.ArgumentParser()
parser.add_argument("exe", type=Path)
parser.add_argument("preview", type=int)
parser.add_argument("--signer", type=Path, default=Path("build/vendor/sparkle-2.10.1/bin/sign_update"))
args = parser.parse_args()
version = ET.parse("windows/NearClip.csproj").findtext("PropertyGroup/Version")
tag = f"windows-v{version}-preview{args.preview}"
digest = hashlib.sha256(args.exe.read_bytes()).hexdigest()
assets = json.loads(subprocess.check_output(["gh", "api", f"repos/iyk2h/nearclip-releases/releases/tags/{tag}"]))["assets"]
if not any(a["name"] == "NearClip.exe" and a["digest"] == "sha256:" + digest for a in assets):
    raise SystemExit("Release file does not match the local Windows executable")
path = Path("updates/windows.json")
if path.exists():
    prior = json.loads(base64.b64decode(json.loads(path.read_text())["payload"]))
    if tuple(map(int, prior["version"].split("."))) >= tuple(map(int, version.split("."))):
        raise SystemExit("Increase the Windows version before signing")
body = json.dumps(dict(platform="nearclip-win-x64-v1", version=version, preview=args.preview,
                       size=args.exe.stat().st_size, sha256=digest), separators=(",", ":")).encode()
with tempfile.TemporaryDirectory() as folder:
    payload = Path(folder) / "windows-release.json"
    payload.write_bytes(body)
    cmd = [str(args.signer), "--account", "dev.nearclip.updates"]
    sig = subprocess.check_output(cmd + ["-p", str(payload)], text=True).strip()
    subprocess.run(cmd + ["--verify", str(payload), sig], check=True)
    path.write_text(json.dumps({"payload":base64.b64encode(body).decode(),"signature":sig}, indent=2)+"\n")
print(tag, digest)
