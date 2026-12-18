"""Create a pinned manifest for a built Alpine image; do not execute guest code."""
import argparse
import hashlib
import json
from pathlib import Path

def file_hash(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("source_url")
    parser.add_argument("source_sha512")
    parser.add_argument("--java-image-index", type=str, default="")
    parser.add_argument("--java-image-amd64", type=str, default="")
    parser.add_argument("--maven-url", type=str, default="")
    parser.add_argument("--maven-sha512", type=str, default="")
    args = parser.parse_args()
    image = args.output / "alpine-benchmark-amd64.qcow2"
    packages = (args.output / "apk-lock.txt").read_text().splitlines()
    if not image.is_file() or len(packages) < 11 or len(set(packages)) != len(packages):
        raise ValueError("incomplete image or duplicate packages")
    if any(not p.endswith(".apk") or "/" in p for p in packages):
        raise ValueError("invalid package filename")
    if len(args.source_sha512) != 128 or any(c not in "0123456789abcdef" for c in args.source_sha512):
        raise ValueError("invalid upstream sha512")
    document = {
        "schema": 1,
        "os": {"distribution": "alpine", "version": "3.25.0", "architecture": "x86_64"},
        "source": {"url": args.source_url, "sha512": args.source_sha512,
                   "signature_fingerprint": "F26ADFADBAE702EF7AF637459DA7EF23BFFCDF22"},
        "artifact": {"path": image.name, "sha256": file_hash(image), "bytes": image.stat().st_size},
        "packages": packages,
        "guest_network": "disabled",
        "guest_provisioning": "build-only",
        "status": "built-unqualified",
        "runtimes": {
            "java": {"image": "eclipse-temurin:25-jre-alpine",
                     "index_digest": args.java_image_index,
                     "amd64_digest": args.java_image_amd64},
            "maven": {"url": args.maven_url,
                      "sha512": args.maven_sha512}
        },
    }
    (args.output / "Dependencies.lock.json").write_text(
        json.dumps(document, indent=2, sort_keys=True) + "\n")
    print("ALPINE_IMAGE_MANIFEST_PASS", document["artifact"]["sha256"])

if __name__ == "__main__":
    main()
