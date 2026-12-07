"""Prepare and verify reviewed repository tasks; no model inference or automatic image builds."""
import argparse
import contextlib
import json
from pathlib import Path
import re
import subprocess
import time

import prepare
import run
import swe
import swe_catalog

def read_catalog(path):
    value=json.loads(path.read_text(encoding="utf-8"))
    checksum=value.pop("sha256")
    if value.get("schema")!=1 or value.get("status")!="CANDIDATES_ONLY_NOT_EVALUATOR_READY" or swe_catalog.digest(value)!=checksum:
        raise ValueError("Invalid pinned candidate catalog")
    return {(t["suite"],t["id"]):t for t in value["tasks"]}

def git_read(root,*args):
    return subprocess.check_output(["git","--no-pager","-c","core.hooksPath=/dev/null","-c","core.fsmonitor=false","-C",str(root),*args],timeout=30)

def reviewed_task(row,entry):
    task=dict(row)
    checkout=Path(entry["checkout"])
    commit=task["base_commit"]
    if git_read(checkout,"rev-parse",commit+"^{commit}").decode().strip()!=commit:
        raise ValueError("Required base commit not found in reviewed checkout")
    paths=entry["context_paths"]
    if not isinstance(paths,list) or not 1<=len(paths)<=12 or len(paths)!=len(set(paths)) or not all(swe.safe_path(p) for p in paths):
        raise ValueError("Invalid reviewed context paths")
    context={}
    for path in paths:
        meta=git_read(checkout,"ls-tree",commit,"--",path).decode().strip()
        if not re.fullmatch(r"100(?:644|755) blob [a-f0-9]{40}\t"+re.escape(path),meta):
            raise ValueError("Context is not an exact regular committed file")
        blob=meta.split()[2]
        size=int(git_read(checkout,"cat-file","-s",blob))
        if size>swe.MAX_CONTEXT_BYTES:
            raise ValueError("Context file exceeds prompt budget")
        context[path]=git_read(checkout,"cat-file","blob",blob).decode("utf-8",errors="strict")
    task.update(context=context,editable_paths=entry["editable_paths"],image_id=entry["image_id"])
    swe.validate(task,require_controls=False)
    return task

class ControlMismatch(run.InfrastructureError):
    """Actual evaluation returned a terminal but incorrect control result."""

def verify_task(task):
    swe.validate(task,require_controls=False)
    swe.inspect_image(run.docker,task["image_id"])
    for _ in (0,):
        run.require_idle()
        run.require_memory(swe.BUDGET_GIB)
        base=run.evaluate(task,"",task["image_id"],swe.MIN_TIMEOUT)
        if base.get("status") not in ("PASS","FAIL"):
            raise run.InfrastructureError("Base control infrastructure failure")
        if base.get("status")!="FAIL" or base.get("baseline_ok") is not True:
            raise ControlMismatch("Base test transitions were not reproduced")
        run.require_memory(swe.BUDGET_GIB)
        gold=run.evaluate(task,task["reference"],task["image_id"],swe.MIN_TIMEOUT)
        run.require_memory()
        if gold.get("status") not in ("PASS","FAIL"):
            raise run.InfrastructureError("Reference control infrastructure failure")
        if gold.get("status")!="PASS":
            raise ControlMismatch("Reference did not resolve all expected tests")
    task["controls"]={"identity":swe.key(task),"base":"FAIL","base_transitions_verified":True,"reference":"PASS"}
    swe.validate(task)
    return task

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--catalog",type=Path,default=Path("quality-data/swe-catalog.json"))
    p.add_argument("--plan",type=Path,required=True,help="Explicit reviewed local checkout/context/image plan")
    p.add_argument("--output",type=Path,default=Path("quality-data/swe-verified.json"))
    p.add_argument("--hours",type=float,default=12)
    p.add_argument("--continue-on-control-mismatch",action="store_true")
    p.add_argument("--rejections",type=Path)
    args=p.parse_args()
    if not 0<args.hours<=12:
        p.error("Hours must be within (0,12]")
    rejections_path=args.rejections or args.output.with_name(args.output.stem+"-rejections.json")
    if rejections_path.resolve() in (args.output.resolve(),args.catalog.resolve(),args.plan.resolve()):
        p.error("Rejections must use a separate file")
    catalog=read_catalog(args.catalog)
    entries=json.loads(args.plan.read_text(encoding="utf-8"))
    if not isinstance(entries,list):
        raise ValueError("Plan must be a list")
    root=Path(__file__).resolve().parent.parent
    deadline=time.monotonic()+args.hours*3600
    with contextlib.ExitStack() as locks:
        for name in ("ollama-benchmark-overnight","ollama-benchmark-adaptive"):
            locks.enter_context(run.exclusive_lock(root/name/"benchmark.lock"))
        locks.enter_context(run.exclusive_lock(args.output.parent/"swe-prepare.lock"))
        run.require_idle()
        if run.docker("info","--format","{{.OSType}}")!="linux":
            raise run.InfrastructureError("Linux containers required")
        existing={}
        if args.output.exists():
            previous=json.loads(args.output.read_text(encoding="utf-8"))
            checksum=previous.pop("sha256")
            if previous.get("schema")!=1 or swe_catalog.digest(previous)!=checksum:
                raise ValueError("Invalid existing controls; preserve and inspect")
            for t in previous["tasks"]:
                swe.validate(t)
                existing[(t["suite"],t["id"])]=t
        rejected={}
        if rejections_path.exists():
            previous=json.loads(rejections_path.read_text(encoding="utf-8"))
            checksum=previous.pop("sha256")
            if previous.get("schema")!=1 or swe_catalog.digest(previous)!=checksum:
                raise ValueError("Invalid existing rejection journal")
            for record in previous["records"]:
                rejected[record["identity"]]=record
        for entry in entries:
            ident=(entry["suite"],entry["id"])
            task=reviewed_task(catalog[ident],entry)
            if ident in existing and swe.key(existing[ident])==swe.key(task):
                continue
            if deadline-time.monotonic()<2*swe.MIN_TIMEOUT+90:
                print("Preparation deadline reached; verified controls preserved.")
                break
            identity=swe.key(task)
            if args.continue_on_control_mismatch and identity in rejected:
                print(task["suite"],task["id"],"CONTROL_MISMATCH_REUSED",flush=True)
                continue
            try:
                existing[ident]=verify_task(task)
            except ControlMismatch as exc:
                if not args.continue_on_control_mismatch:
                    raise
                rejected[identity]={"identity":identity,"suite":task["suite"],"id":task["id"],
                                    "reason":str(exc)}
                journal={"schema":1,"records":list(rejected.values())}
                journal["sha256"]=swe_catalog.digest(journal)
                prepare.write_json(rejections_path,journal)
                print(task["suite"],task["id"],"CONTROL_MISMATCH",flush=True)
                continue
            value={"schema":1,"tasks":list(existing.values())}
            value["sha256"]=swe_catalog.digest(value)
            prepare.write_json(args.output,value)
            print(task["suite"],task["id"],"VERIFIED",flush=True)

if __name__=="__main__":
    main()
