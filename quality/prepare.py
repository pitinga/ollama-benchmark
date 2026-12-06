"""Prepare trusted upstream datasets. Never execute generated code here."""
import argparse
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import re
import subprocess

AIDER_REVISION = "7e0611e77b54e2dea774cdc0aa00cf9f7ed6144f"
EVALPLUS_VERSION = "0.3.1"


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=True,
                                     separators=(",", ":"), allow_nan=False).encode()).hexdigest()


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(path.suffix + ".tmp")
    temp.write_text(json.dumps(value, indent=2, ensure_ascii=True, allow_nan=False), encoding="utf-8")
    os.replace(temp, path)


def evalplus_tasks():
    from evalplus.data import get_human_eval_plus, get_human_eval_plus_hash
    if importlib.metadata.version("evalplus") != EVALPLUS_VERSION:
        raise ValueError("Install the documented EvalPlus version before preparation.")
    if os.environ.get("HUMANEVAL_OVERRIDE_PATH"):
        raise ValueError("Unset HUMANEVAL_OVERRIDE_PATH for the pinned upstream dataset.")
    problems = get_human_eval_plus()
    return [{"id": p["task_id"], "suite": "evalplus", "language": "python",
             "source": {"package": EVALPLUS_VERSION, "dataset": "HumanEval+",
                        "dataset_version": "v0.1.10", "upstream_md5": get_human_eval_plus_hash()},
             "prompt": p["prompt"], "problem": p} for p in problems.values()]


def git_text(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args],
                                   timeout=60).decode("utf-8", errors="strict")


def aider_tasks(root, revision=AIDER_REVISION):
    """Read only committed Python exercises, not the working tree or .meta solutions."""
    if not re.fullmatch(r"[a-f0-9]{40}", revision):
        raise ValueError("Aider revision must be a full commit SHA.")
    resolved = git_text(root, "rev-parse", revision + "^{commit}").strip()
    if resolved != revision:
        raise ValueError("Aider revision mismatch.")
    prefix = "python/exercises/practice/"
    tree = set(git_text(root, "ls-tree", "-r", "--name-only", revision, "--", prefix).splitlines())
    dirs = sorted({p.split("/")[3] for p in tree if p.startswith(prefix) and
                   p.endswith("/.docs/instructions.md") and len(p.split("/")) == 6})
    result = []
    for slug in dirs:
        module = slug.replace("-", "_")
        if not re.fullmatch(r"[a-z][a-z0-9_]*", module):
            continue
        base = prefix + slug + "/"
        stub = base + module + ".py"
        test = base + module + "_test.py"
        if stub not in tree or test not in tree:
            continue
        instructions = git_text(root, "show", revision + ":" + base + ".docs/instructions.md")
        extra = base + ".docs/instructions.append.md"
        if extra in tree:
            instructions += "\n" + git_text(root, "show", revision + ":" + extra)
        result.append({"id": slug, "suite": "aider-polyglot", "language": "python",
                       "source": {"repository": "Aider-AI/polyglot-benchmark", "revision": revision,
                                  "attribution": "Exercism Python track"},
                       "prompt": instructions, "stub": git_text(root, "show", revision + ":" + stub),
                       "module": module, "tests": git_text(root, "show", revision + ":" + test)})
    if not result:
        raise ValueError("No supported Python exercises found at the specified revision.")
    return result


def multiple_tasks(revision):
    from datasets import load_dataset
    if not re.fullmatch(r"[a-f0-9]{40}", revision):
        raise ValueError("MultiPL-E revision must be a full Hugging Face dataset commit SHA.")
    # The repository is Parquet; never load remote dataset code.
    rows = load_dataset("nuprl/MultiPL-E", "humaneval-js", split="test",
                        revision=revision)
    result = []
    for row in rows:
        if row["language"] != "js":
            raise ValueError("Unexpected MultiPL-E language.")
        result.append({"id": row["name"], "suite": "multipl-e", "language": "javascript",
                       "source": {"dataset": "nuprl/MultiPL-E", "config": "humaneval-js",
                                  "revision": revision},
                       "prompt": row["prompt"], "tests": row["tests"],
                       "stop_tokens": row["stop_tokens"]})
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--aider-checkout", type=Path, required=True)
    p.add_argument("--aider-revision", default=AIDER_REVISION)
    p.add_argument("--multipl-e-revision", required=True)
    p.add_argument("--output", type=Path, default=Path("quality-data/tasks.json"))
    args = p.parse_args()
    tasks = evalplus_tasks() + aider_tasks(args.aider_checkout, args.aider_revision) + multiple_tasks(args.multipl_e_revision)
    bundle = {"schema": 1, "tasks": tasks}
    bundle["sha256"] = digest(bundle)
    write_json(args.output, bundle)
    print(f"Prepared {len(tasks)} upstream tasks; SHA256 {bundle['sha256']}")
    print("Keep the task bundle local; review upstream dataset licenses before redistribution.")


if __name__ == "__main__":
    main()
