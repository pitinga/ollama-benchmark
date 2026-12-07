"""Inventory published SWE instance images without executing or pulling them.

A registry manifest is preparation evidence, never a test-control receipt.
"""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import subprocess
import time

import swe_catalog
import swe_plan

STATUS = "PREPARATION_ONLY_NOT_VERIFIED_OR_SCORED"
SHA = re.compile(r"sha256:[a-f0-9]{64}\Z")
INDEX_TYPES = {"application/vnd.oci.image.index.v1+json",
               "application/vnd.docker.distribution.manifest.list.v2+json"}
IMAGE_TYPES = {"application/vnd.oci.image.manifest.v1+json",
               "application/vnd.docker.distribution.manifest.v2+json"}

def official_image(row):
    suite, ident, repo, number = (row[k] for k in ("suite", "id", "repo", "pull_number"))
    if (suite not in swe_catalog.SUITES
            or not re.fullmatch(r"[a-z0-9][a-z0-9_.-]*/[a-z0-9][a-z0-9_.-]*", repo)
            or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,199}", ident)
            or type(number) is not int or number <= 0):
        raise ValueError("Invalid instance image identity")
    if suite.startswith("swe-polybench-"):
        # Official verified image names contain the dataset instance ID.
        return f"ghcr.io/timesler/swe-polybench.eval.x86_64.{ident.lower()}:v1.1"
    if repo not in swe_catalog.MULTI_REPOS[row["language"]]:
        raise ValueError("Unexpected Multi-SWE repository")
    return f"docker.io/mswebench/{repo.replace('/', '_m_')}:pr-{number}"

def inspect_manifest(reference, timeout):
    cmd = ["docker", "buildx", "imagetools", "inspect",
           "--format", "{{json .Manifest}}", reference]
    proc = subprocess.run(cmd, capture_output=True, timeout=timeout, check=False)
    if proc.returncode:
        return {"status": "REGISTRY_LOOKUP_FAILED"}
    if len(proc.stdout) > 2 * 1024 * 1024:
        return {"status": "REGISTRY_METADATA_OVERSIZED"}
    value = json.loads(proc.stdout)
    if not isinstance(value, dict):
        raise ValueError("Unexpected registry descriptor")
    digest = value.get("digest", "")
    media_type = value.get("mediaType")
    if not isinstance(digest, str) or not SHA.fullmatch(digest):
        raise ValueError("No immutable manifest digest")
    # Pin the resolved index or manifest. No mutable tag used later.
    base = reference.rsplit(":", 1)[0]
    out = {"status": "MANIFEST_FOUND_PLATFORM_UNVERIFIED",
           "registry_digest": digest, "pinned_reference": base + "@" + digest,
           "media_type": media_type}
    if media_type in INDEX_TYPES:
        entries = value.get("manifests")
        if not isinstance(entries, list) or len(entries) > 512:
            raise ValueError("Invalid manifest index")
        matches = [m for m in entries if m.get("platform", {}).get("os") == "linux"
                   and m.get("platform", {}).get("architecture") == "amd64"]
        if len(matches) != 1 or not SHA.fullmatch(matches[0].get("digest", "")):
            out["status"] = "AMD64_MANIFEST_UNCONFIRMED"
        else:
            out.update(status="AMD64_MANIFEST_FOUND", platform_digest=matches[0]["digest"],
                       pinned_reference=base + "@" + matches[0]["digest"])
    elif media_type not in IMAGE_TYPES:
        out["status"] = "UNSUPPORTED_MANIFEST_TYPE"
    return out

def inventory(queue, queue_sha, probe=False, workers=3, seconds=600, inspect=inspect_manifest):
    if not 1 <= workers <= 3 or not 1 <= seconds <= 1800:
        raise ValueError("Invalid bounded registry budget")
    rows = queue["tasks"]
    if len(rows) > 105:
        raise ValueError("More than 105 preparation slots")
    seen, per_suite = set(), Counter()
    prepared = []
    for row in rows:
        identity = row["suite"], row["id"]
        if identity in seen or row["status"] != "REQUIRES_REVIEWED_CONTEXT_AND_IMAGE":
            raise ValueError("Unexpected or duplicate preparation row")
        seen.add(identity)
        per_suite[row["suite"]] += 1
        if per_suite[row["suite"]] > 15:
            raise ValueError("More than 15 slots for a cohort")
        if not re.fullmatch(r"[a-f0-9]{40}", row["base_commit"]):
            raise ValueError("Invalid base commit")
        prepared.append({k: row[k] for k in ("suite", "id", "language", "repo", "pull_number", "base_commit", "recipe_key")})
        prepared[-1]["image_reference"] = official_image(row)
    deadline = time.monotonic() + seconds
    def resolve(row):
        row = dict(row)
        row["status"] = "IMAGE_REFERENCE_ONLY"
        if probe:
            remaining = deadline - time.monotonic()
            if remaining < 1:
                row["status"] = "REGISTRY_BUDGET_DEFERRED"
            else:
                try:
                    row.update(inspect(row["image_reference"], min(20, remaining)))
                except subprocess.TimeoutExpired:
                    row["status"] = "REGISTRY_LOOKUP_TIMEOUT"
                except (ValueError, OSError, TypeError, KeyError):
                    row["status"] = "REGISTRY_METADATA_UNVERIFIED"
        # Never infer a prepared image, local ID, compatible base or score.
        row["controls_verified"] = False
        row["local_image_ready"] = False
        return row
    with ThreadPoolExecutor(max_workers=workers) as pool:
        results = list(pool.map(resolve, prepared))
    value = {"schema": 1, "status": "UPSTREAM_IMAGE_INVENTORY_NOT_VERIFIED",
             "queue_sha256": queue_sha, "catalog_sha256": queue["catalog_sha256"],
             "counts": dict(Counter(row["status"] for row in results)), "tasks": results}
    value["sha256"] = swe_catalog.digest(value)
    return value

def main():
    from prepare import write_json
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--queue", type=Path, required=True)
    p.add_argument("--output", type=Path, required=True)
    p.add_argument("--probe", action="store_true")
    p.add_argument("--workers", type=int, default=3)
    p.add_argument("--seconds", type=int, default=600)
    args = p.parse_args()
    if args.queue.resolve() == args.output.resolve():
        p.error("Output must differ from queue")
    queue, sha = swe_plan.read_bound(args.queue, STATUS)
    value = inventory(queue, sha, args.probe, args.workers, args.seconds)
    write_json(args.output, value)
    print(json.dumps({"status": value["status"], "counts": value["counts"],
                      "total": len(value["tasks"]), "sha256": value["sha256"]}, sort_keys=True))

if __name__ == "__main__":
    main()
