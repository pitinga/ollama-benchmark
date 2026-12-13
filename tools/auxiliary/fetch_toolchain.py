"""Fetch pinned auxiliary archives without installing or executing them."""
import hashlib
import hmac
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile

HERE = Path(__file__).resolve().parent
MAX_PACKAGE = 100 * 1024 * 1024


def fetch(url, destination, limit):
    subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                    "--proto", "=https", "--proto-redir", "=https",
                    "--connect-timeout", "10", "--max-time", "90",
                    "--retry", "1", "--max-filesize", str(limit),
                    "--output", str(destination), url], check=True)
    if not 0 < destination.stat().st_size <= limit:
        raise ValueError("Invalid download size")


def main():
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python fetch_toolchain.py NEW_OUTPUT_DIRECTORY")
    spec = json.loads((HERE / "toolchain.json").read_text(encoding="utf-8"))
    target = Path(sys.argv[1]).resolve()
    if target.exists():
        raise SystemExit("Output directory must not exist")
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="aux-tools-", dir=target.parent) as tmp:
        work = Path(tmp)
        ps = spec["powershell"]
        psa = spec["psscriptanalyzer"]
        for item in (ps, psa):
            if Path(item["filename"]).name != item["filename"]:
                raise ValueError("Invalid archive filename")
        p = work / ps["filename"]
        fetch(ps["url"], p, MAX_PACKAGE)
        with p.open("rb") as stream:
            ps_sha = hashlib.file_digest(stream, "sha256").hexdigest()
        if p.stat().st_size != ps["size_bytes"] or not hmac.compare_digest(ps_sha, ps["sha256"]):
            raise ValueError("PowerShell published SHA-256 or size mismatch")
        a = work / psa["filename"]
        fetch(psa["url"], a, MAX_PACKAGE)
        if a.stat().st_size != psa["size_bytes"]:
            raise ValueError("PSScriptAnalyzer official release size mismatch")
        with zipfile.ZipFile(a) as package:
            descriptors = [i for i in package.infolist()
                           if "/" not in i.filename and i.filename.lower().endswith(".nuspec")]
            if len(descriptors) != 1 or not 0 < descriptors[0].file_size <= 1024 * 1024:
                raise ValueError("Invalid package descriptor")
            root = ET.fromstring(package.read(descriptors[0]))
            metadata = root.find("{*}metadata")
            if metadata is None or metadata.findtext("{*}id") != "PSScriptAnalyzer" or metadata.findtext("{*}version") != psa["version"]:
                raise ValueError("PSScriptAnalyzer package identity mismatch")
        with a.open("rb") as stream:
            a_sha = hashlib.file_digest(stream, "sha256").hexdigest()
        receipt = {"schema": 1, "source_commit": subprocess.check_output(
            ["git", "-C", str(HERE), "rev-parse", "HEAD"], text=True).strip(),
            "archives": [{"name": p.name, "size_bytes": p.stat().st_size, "sha256": ps_sha,
                          "verification": "GitHub release SHA-256"},
                         {"name": a.name, "size_bytes": a.stat().st_size, "sha256": a_sha,
                          "release_id": psa["release_id"], "asset_id": psa["asset_id"],
                          "publisher_digest_verified": False,
                          "verification": "official GitHub release size and nuspec identity; observed SHA-256 only"}]}
        (work / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
        (work / "SHA256SUMS").write_text(f"{ps_sha}  {p.name}\n{a_sha}  {a.name}\n", encoding="ascii")
        work.rename(target)
    print("Verified auxiliary archives:", target)


if __name__ == "__main__":
    main()
