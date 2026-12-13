"""Fetch pinned auxiliary archives without installing or executing them."""
import base64
import hashlib
import hmac
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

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
        meta = work / "gallery-package.xml"
        fetch(psa["metadata_url"], meta, 1024 * 1024)
        root = ET.fromstring(meta.read_bytes())
        ns = {"d": "http://schemas.microsoft.com/ado/2007/08/dataservices"}
        def field(name):
            return root.findtext(".//d:" + name, namespaces=ns)
        if field("Id") != "PSScriptAnalyzer" or field("Version") != psa["version"] or field("PackageHashAlgorithm") != "SHA512":
            raise ValueError("PowerShell Gallery identity or hash algorithm mismatch")
        expected = base64.b64decode(field("PackageHash"), validate=True)
        if len(expected) != 64:
            raise ValueError("Invalid Gallery SHA-512")
        a = work / psa["filename"]
        fetch(psa["url"], a, MAX_PACKAGE)
        with a.open("rb") as stream:
            actual = hashlib.file_digest(stream, "sha512").digest()
        if not hmac.compare_digest(actual, expected):
            raise ValueError("PSScriptAnalyzer Gallery SHA-512 mismatch")
        with a.open("rb") as stream:
            a_sha = hashlib.file_digest(stream, "sha256").hexdigest()
        receipt = {"schema": 1, "source_commit": subprocess.check_output(
            ["git", "-C", str(HERE), "rev-parse", "HEAD"], text=True).strip(),
            "archives": [{"name": p.name, "size_bytes": p.stat().st_size, "sha256": ps_sha,
                          "verification": "GitHub release SHA-256"},
                         {"name": a.name, "size_bytes": a.stat().st_size, "sha256": a_sha,
                          "sha512": actual.hex(), "verification": "PowerShell Gallery metadata SHA-512"}]}
        (work / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
        (work / "SHA256SUMS").write_text(f"{ps_sha}  {p.name}\n{a_sha}  {a.name}\n", encoding="ascii")
        work.rename(target)
    print("Verified auxiliary archives:", target)


if __name__ == "__main__":
    main()
