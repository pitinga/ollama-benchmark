"""Build a local, gold-free preparation shortlist for the seven SWE cohorts."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re

import swe
import swe_catalog

TARGET = 15

def read_bound(path, status=None):
    value = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(value, dict):
        raise ValueError("Invalid input object")
    checksum = value.pop("sha256", None)
    if (value.get("schema") != 1 or not isinstance(value.get("tasks"), list)
            or swe_catalog.digest(value) != checksum or (status is not None and value.get("status") != status)):
        raise ValueError("Invalid hash-bound SWE input")
    return value, checksum

def validate_candidates(rows):
    ids, prs = set(), set()
    for row in rows:
        suite, ident = row["suite"], row["id"]
        expected = ((swe_catalog.POLY_DATASET, swe_catalog.POLY_REVISION)
                    if suite in swe.SUITES[:4] else (swe_catalog.MULTI_DATASET, swe_catalog.MULTI_REVISION))
        src = row["source"]
        pr = (row["repo"], row["pull_number"])
        if (suite not in swe.SUITES or (src["dataset"], src["revision"]) != expected
                or row["language"] != suite.rsplit("-", 1)[-1]
                or not re.fullmatch(r"[A-Za-z0-9_.-]{1,200}", ident)
                or not re.fullmatch(r"[a-z0-9_.-]+/[a-z0-9_.-]+", row["repo"])
                or type(row["pull_number"]) is not int or row["pull_number"] <= 0
                or not re.fullmatch(r"[a-f0-9]{40}", row["base_commit"])
                or not re.fullmatch(r"[a-f0-9]{64}", src["asset_sha256"])
                or not isinstance(row["prompt"], str) or not row["prompt"].strip()
                or len(row["prompt"].encode()) > swe_catalog.MAX_PROMPT
                or (suite, ident) in ids or pr in prs):
            raise ValueError("Invalid or duplicate candidate identity")
        ids.add((suite, ident)); prs.add(pr)

def prepare_queue(catalog, catalog_sha, verified=(), exclusions=()):
    rows = catalog["tasks"]
    validate_candidates(rows)
    by_id = {(t["suite"], t["id"]): t for t in rows}
    verified_ids, verified_prs = set(), set()
    counts = Counter()
    for task in verified:
        swe.validate(task)
        key = task["suite"], task["id"]
        candidate = by_id.get(key)
        pr = task["repo"], task["pull_number"]
        if (candidate is None or key in verified_ids or pr in verified_prs
                or any(task.get(k) != v for k, v in candidate.items())):
            raise ValueError("Verified task differs from exact candidate catalog")
        verified_ids.add(key); verified_prs.add(pr)
        counts[task["suite"]] += 1

    excluded = {}
    for item in exclusions:
        if (not isinstance(item, dict) or set(item) != {"suite", "id", "reason"}
                or not isinstance(item["reason"], str) or not item["reason"].strip()
                or len(item["reason"]) > 500):
            raise ValueError("Invalid explicitly reviewed exclusion")
        key = item["suite"], item["id"]
        if key not in by_id or key in excluded or key in verified_ids:
            raise ValueError("Unknown, duplicate or already verified exclusion")
        excluded[key] = item["reason"]

    output, progress = [], {}
    for suite in swe.SUITES:
        remaining = max(0, TARGET - counts[suite])
        available = sorted((t for t in rows if t["suite"] == suite
                            and (suite, t["id"]) not in verified_ids
                            and (suite, t["id"]) not in excluded),
                           key=lambda t: swe_catalog.digest([suite, t["id"]]))
        selected = available[:remaining]
        for row in selected:
            # Allowlist only. No reference/test patch, expected test IDs,
            # test outcomes, upstream hints or verified controls in this file.
            output.append({k: row[k] for k in ("suite", "id", "language", "repo",
                          "pull_number", "base_commit", "prompt", "source")})
            output[-1]["recipe_key"] = swe_catalog.digest([row["repo"], row["base_commit"]])
            output[-1]["status"] = "REQUIRES_REVIEWED_CONTEXT_AND_IMAGE"
        progress[suite] = {"target": TARGET, "verified": counts[suite],
                           "remaining": remaining, "selected_for_preparation": len(selected),
                           "available_unverified": len(available),
                           "explicitly_excluded": sum(k[0] == suite for k in excluded)}
    result = {"schema": 1, "status": "PREPARATION_ONLY_NOT_VERIFIED_OR_SCORED",
              "catalog_sha256": catalog_sha, "progress": progress, "tasks": output}
    result["sha256"] = swe_catalog.digest(result)
    return result

def main():
    from prepare import write_json
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--catalog", type=Path, default=Path("quality-data/swe-catalog.json"))
    parser.add_argument("--verified", type=Path, default=Path("quality-data/swe-verified.json"))
    parser.add_argument("--exclude", type=Path, help="Explicitly reviewed list of suite/id/reason; not model failures")
    parser.add_argument("--output", type=Path, default=Path("quality-data/swe-preparation-queue.json"))
    parser.add_argument("--require-complete", action="store_true", help="Require enough candidates, not verified controls")
    args = parser.parse_args()
    inputs = [args.catalog, args.verified] + ([args.exclude] if args.exclude else [])
    if args.output.resolve() in [path.resolve() for path in inputs]:
        parser.error("Output must be separate from inputs")
    catalog, sha = read_bound(args.catalog, "CANDIDATES_ONLY_NOT_EVALUATOR_READY")
    verified = read_bound(args.verified)[0]["tasks"] if args.verified.exists() else []
    exclusions = json.loads(args.exclude.read_text(encoding="utf-8")) if args.exclude else []
    if not isinstance(exclusions, list):
        raise ValueError("Exclusions must be a list")
    result = prepare_queue(catalog, sha, verified, exclusions)
    if args.require_complete and any(p["remaining"] != p["selected_for_preparation"] for p in result["progress"].values()):
        raise ValueError("Not enough unverified candidates for the seven cohorts")
    write_json(args.output, result)
    # Log only counts and hash; issue text and other dataset content stay local.
    print(json.dumps({"status": result["status"], "progress": result["progress"],
                      "sha256": result["sha256"]}, sort_keys=True))

if __name__ == "__main__":
    main()
