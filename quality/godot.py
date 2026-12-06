"""Trusted local Godot task assets. No agent tool use."""
import hashlib
import json
from pathlib import Path
import re
SUITES=("godot-llm-bench","godot-mobile")
VERSION="4.7.2"
REVISION="1bdd3a4858a93b9b26ab425acfce9889b940c4e8"

def validate(task):
    if (task.get("suite") not in SUITES or task.get("language")!="gdscript"
            or not re.fullmatch(r"[a-z][a-z0-9_]*\.gd",task.get("file",""))
            or task["file"]=="bench_check.gd"
            or not all(isinstance(task.get(k),str) and task[k].strip() for k in ("prompt","check","reference"))
            or "BENCH PASS" not in task["check"] or "BENCH FAIL" not in task["check"]):
        raise ValueError("Invalid Godot task.")

def all_tasks():
    tasks=[]
    for suite,filename in zip(SUITES,("godot_upstream.json","godot_mobile.json")):
        raw=Path(__file__).with_name(filename).read_bytes()
        rows=json.loads(raw)
        if len(rows)!=15 or len({r["id"] for r in rows})!=15:
            raise ValueError("Expected 15 distinct Godot tasks.")
        for row in rows:
            row.update(suite=suite,language="gdscript",source={"repository":"flockbay/godot-llm-bench" if suite==SUITES[0] else "pitinga/ollama-benchmark",
                       "revision":REVISION if suite==SUITES[0] else "original-v1","asset_sha256":hashlib.sha256(raw).hexdigest(),
                       "engine":VERSION,"license":"MIT"})
            validate(row)
            tasks.append(row)
    return tasks
