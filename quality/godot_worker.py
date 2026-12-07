"""Run one Godot candidate only in an isolated headless project."""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
PROJECT='config_version=5\n\n[application]\nconfig/name="Coding benchmark"\n'
SCENE='[gd_scene load_steps=2 format=3]\n[ext_resource type="Script" path="res://bench_check.gd" id="1"]\n[node name="Check" type="Node2D"]\nscript = ExtResource("1")\n'
def evaluate(payload):
    task,solution=payload["task"],payload["solution"]
    if not re.fullmatch(r"[a-z][a-z0-9_]*\.gd",task["file"]) or task["file"]=="bench_check.gd":
        raise ValueError("Invalid candidate filename.")
    with tempfile.TemporaryDirectory(dir="/tmp") as folder:
        root=Path(folder)
        for name,content in (("project.godot",PROJECT),("bench_check.tscn",SCENE),("bench_check.gd",task["check"]),(task["file"],solution)):
            (root/name).write_text(content,encoding="utf-8")
        log=root/"check.log"
        with log.open("wb") as stream:
            p=subprocess.run(["/usr/local/bin/godot","--headless","--fixed-fps","60","--path",folder,
                              "res://bench_check.tscn","--quit-after","600"],
                             stdout=stream,stderr=stream,timeout=90,check=False)
        if log.stat().st_size>2*1024*1024:
            return "FAIL"
        output=log.read_text(encoding="utf-8",errors="replace")
        return "PASS" if (p.returncode==0 and re.search(r"(?m)^BENCH PASS\s*$",output)
                          and not re.search(r"BENCH FAIL|SCRIPT ERROR|Parse Error",output)) else "FAIL"
try:
    result={"status":evaluate(json.load(sys.stdin))}
except subprocess.TimeoutExpired:
    result={"status":"EVAL_TIMEOUT"}
except Exception as exc:
    result={"status":"HARNESS_ERROR","reason":type(exc).__name__}
print(json.dumps(result),flush=True)
