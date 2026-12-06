"""Original, deterministic Gradle TestKit fixtures."""
import hashlib
import json
from pathlib import Path
import re

SUITE = "gradle-testkit"
VERSION = "9.1.0"

def safe_path(value):
    return isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*", value) and all(p not in (".", "..") for p in value.split("/"))

def validate(task):
    if (task.get("suite") != SUITE or task.get("language") != "gradle"
            or task.get("dsl") not in ("groovy", "kotlin")
            or not isinstance(task.get("reference"), str) or not task["reference"].strip()
            or not isinstance(task.get("steps"), list) or not 1 <= len(task["steps"]) <= 4):
        raise ValueError("Invalid Gradle fixture.")
    for step in task["steps"]:
        if (not isinstance(step.get("args"), list) or not step["args"]
                or not all(isinstance(a, str) and a and len(a) <= 150 for a in step["args"])
                or not set(step) <= {"args", "write", "remove", "files", "absent", "output", "not_output", "outcomes", "archives", "expected_failure"}):
            raise ValueError("Invalid Gradle fixture step.")
        for field in ("write", "files", "archives", "remove", "absent"):
            if not all(safe_path(p) for p in step.get(field, [])):
                raise ValueError("Unsafe fixture path.")
        if not isinstance(step.get("expected_failure", False), bool):
            raise ValueError("Invalid expected failure.")

def tasks():
    raw = Path(__file__).with_name("gradle_fixtures.json").read_bytes()
    rows = json.loads(raw)
    if len(rows) != 15 or len({r["id"] for r in rows}) != 15:
        raise ValueError("Expected exactly 15 original Gradle fixtures.")
    for row in rows:
        row.update(suite=SUITE, language="gradle", source={"repository":"pitinga/ollama-benchmark",
                   "protocol":"gradle-testkit-original-v1", "gradle":VERSION, "java":"25",
                   "fixture_sha256":hashlib.sha256(raw).hexdigest()})
        validate(row)
    return rows
