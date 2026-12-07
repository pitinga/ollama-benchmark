"""Prepare and verify reviewed repository tasks; no model inference or automatic image builds."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import tempfile
import uuid

import prepare
import run
import swe
import swe_catalog
import swe_plan

def read_catalog(path):
    value,_=swe_plan.read_bound(path,"CANDIDATES_ONLY_NOT_EVALUATOR_READY")
    swe_plan.validate_candidates(value["tasks"])
    return {(t["suite"],t["id"]):t for t in value["tasks"]}

def read_existing_controls(path,catalog):
    if not path.exists():
        return {}
    value,_=swe_plan.read_bound(path)
    existing={}
    prs=set()
    for task in value["tasks"]:
        swe.validate(task)
        ident=(task["suite"],task["id"])
        pr=(task["repo"],task["pull_number"])
        row=catalog.get(ident)
        if (row is None or ident in existing or pr in prs
                or any(task.get(k)!=val for k,val in row.items())):
            raise ValueError("Existing controls do not match the exact candidate catalog")
        existing[ident]=task
        prs.add(pr)
    return existing

def validate_plan(entries,catalog):
    if not isinstance(entries,list):
        raise ValueError("Plan must be a list")
    seen=set()
    for entry in entries:
        required={"suite","id","checkout","context_paths","editable_paths","image_id"}
        if not isinstance(entry,dict) or not required<=set(entry) or set(entry)-required-{"context_ranges"}:
            raise ValueError("Invalid reviewed plan entry")
        ident=(entry["suite"],entry["id"])
        if ident not in catalog or ident in seen:
            raise ValueError("Unknown or duplicate reviewed plan entry")
        seen.add(ident)
    return entries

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
    ranges=entry.get("context_ranges",{})
    if not isinstance(ranges,dict) or not set(ranges)<=set(paths):
        raise ValueError("Unknown reviewed context range path")
    context={}
    slices={}
    for path in paths:
        meta=git_read(checkout,"ls-tree",commit,"--",path).decode().strip()
        if not re.fullmatch(r"100(?:644|755) blob [a-f0-9]{40}\t"+re.escape(path),meta):
            raise ValueError("Context is not an exact regular committed file")
        blob=meta.split()[2]
        size=int(git_read(checkout,"cat-file","-s",blob))
        limit=swe.MAX_REVIEWED_FILE_BYTES if path in ranges else swe.MAX_CONTEXT_BYTES
        if not 0<=size<=limit:
            raise ValueError("Context file exceeds reviewed file budget")
        raw=git_read(checkout,"cat-file","blob",blob)
        if len(raw)!=size:
            raise ValueError("Reviewed blob size changed")
        text=raw.decode("utf-8",errors="strict")
        if path in ranges:
            interval=ranges[path]
            if (not isinstance(interval,list) or len(interval)!=2
                    or any(type(x) is not int for x in interval)
                    or not 1<=interval[0]<=interval[1]<=swe.MAX_REVIEWED_LINES):
                raise ValueError("Invalid reviewed line range")
            start,end=interval
            lines=text.splitlines(keepends=True)
            if end>len(lines):
                raise ValueError("Reviewed range exceeds exact base file")
            context[path]="".join(lines[start-1:end])
            slices[path]={"start_line":start,"end_line":end,
                          "file_sha256":hashlib.sha256(raw).hexdigest()}
        else:
            context[path]=text
    task.update(context=context,editable_paths=entry["editable_paths"],image_id=entry["image_id"])
    if slices:
        task["context_slices"]=slices
    swe.validate(task,require_controls=False)
    return task

class ControlMismatch(run.InfrastructureError):
    """Actual evaluation returned a terminal but incorrect control result."""
    def __init__(self, message, phase, evidence, base_evidence=None):
        super().__init__(message)
        self.phase=phase
        self.evidence=control_evidence(evidence)
        self.base_evidence=control_evidence(base_evidence) if base_evidence is not None else None

def control_evidence(result):
    fields=("status","baseline_ok","expected_tests","passed_tests","transition_counts")
    evidence={k:result[k] for k in fields if k in result}
    if result.get("reason") in ("INVALID_PATCH","PATCH_OUTSIDE_REVIEWED_SOURCE",
                               "PATCH_DID_NOT_APPLY","CANDIDATE_BUILD_FAILED"):
        evidence["reason"]=result["reason"]
    return evidence

class ControlInfrastructure(run.InfrastructureError):
    """Infrastructure failure is not a model score or reusable rejection."""
    def __init__(self,phase,reason,base=None):
        super().__init__(phase+" control infrastructure failure: "+reason)
        self.phase=phase
        self.reason=reason
        self.base_evidence=control_evidence(base) if base is not None else None

def evaluate_control(task,solution,phase,base=None):
    try:
        result=run.evaluate(task,solution,task["image_id"],swe.MIN_TIMEOUT)
    except run.InfrastructureError as exc:
        match=re.fullmatch(r"Evaluator did not report a valid candidate result: (SWE_[A-Z0-9_]{1,64})",str(exc))
        raise ControlInfrastructure(phase,match[1] if match else "EVALUATOR_INFRASTRUCTURE",base) from exc
    if result.get("status") not in ("PASS","FAIL"):
        status=result.get("status")
        raise ControlInfrastructure(phase,"EVAL_TIMEOUT" if status=="EVAL_TIMEOUT" else "EVALUATOR_INFRASTRUCTURE",base)
    return result

def verify_task(task, idle_check=None):
    swe.validate(task,require_controls=False)
    swe.inspect_image(run.docker,task["image_id"])
    idle_check=idle_check or run.require_idle
    for _ in (0,):
        idle_check()
        run.require_memory(swe.BUDGET_GIB)
        base=evaluate_control(task,"","BASE")
        try:
            swe.validate_result(task,base,require_counts=True)
        except ValueError as exc:
            raise run.InfrastructureError("Base control test evidence invalid") from exc
        if base.get("status")!="FAIL" or base.get("baseline_ok") is not True:
            raise ControlMismatch("Base test transitions were not reproduced","BASE",base)
        run.require_memory(swe.BUDGET_GIB)
        gold=evaluate_control(task,task["reference"],"GOLD",base)
        run.require_memory()
        if gold.get("status")!="PASS":
            raise ControlMismatch("Reference did not resolve all expected tests","GOLD",gold,base)
        try:
            swe.validate_result(task,gold,require_counts=True)
        except ValueError as exc:
            raise run.InfrastructureError("Reference control test evidence invalid") from exc
    task["controls"]={"identity":swe.key(task),"base":"FAIL","base_transitions_verified":True,"reference":"PASS",
                      "expected_tests":base["expected_tests"],"base_passed_tests":base["passed_tests"],
                      "reference_passed_tests":gold["passed_tests"]}
    swe.validate(task)
    return task

def durable_ownership_write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     prefix=".ownership-", delete=False) as stream:
        temporary=Path(stream.name)
        try:
            json.dump(value,stream,ensure_ascii=True,allow_nan=False)
            stream.flush()
            os.fsync(stream.fileno())
        except BaseException:
            stream.close()
            temporary.unlink(missing_ok=True)
            raise
    try:
        os.replace(temporary,path)
    finally:
        temporary.unlink(missing_ok=True)

def control_engine(runtime=run):
    engine=runtime.docker("info","--format","{{.ID}}|{{.OSType}}")
    if not re.fullmatch(r"[A-Za-z0-9:_-]{6,128}\|linux",engine):
        raise run.InfrastructureError("Cannot confirm exact Linux Docker engine identity")
    return engine

@contextlib.contextmanager
def control_ownership(adaptive_root, runtime=run, campaign="swe-preparation"):
    """Called under both benchmark locks; never clear an uncertain daemon intent."""
    if campaign not in ("swe-preparation","functional-standalone"):
        raise ValueError("Invalid standalone ownership campaign")
    for directory in adaptive_root.iterdir() if adaptive_root.exists() else ():
        if not directory.is_dir():
            continue
        for filename in ("ownership.json","functional-ownership.json"):
            record_path=directory/filename
            if record_path.exists():
                record=json.loads(record_path.read_text(encoding="utf-8-sig"))
                if record.get("Campaign")!=directory.name or record.get("State")!="CLEARED":
                    raise run.InfrastructureError("Unresolved adaptive ownership: "+str(record_path))
    path=adaptive_root/campaign/"functional-ownership.json"
    if path.parent.is_symlink() or path.is_symlink():
        raise run.InfrastructureError("Unsafe SWE ownership journal path")
    if runtime._PRIVATE_SANDBOX_SESSION is not None:
        raise run.InfrastructureError("Existing functional sandbox session")
    engine=control_engine(runtime)
    token=uuid.uuid4().hex
    record={"Schema":1,"Campaign":campaign,"State":"OWNED_INTENT","Token":token,"Engine":engine}
    durable_ownership_write(path,record)
    runtime._PRIVATE_SANDBOX_SESSION=token
    try:
        yield
    finally:
        runtime._PRIVATE_SANDBOX_SESSION=None
        if (control_engine(runtime)!=engine or runtime.docker("ps","-aq","--filter",
                "label=ollama-benchmark.functional-session="+token)):
            raise run.InfrastructureError("SWE Docker ownership unresolved; explicit review required")
        durable_ownership_write(path,dict(record,State="CLEARED"))

def hosted_control_environment():
    return (os.environ.get("GITHUB_ACTIONS")=="true" and
            os.environ.get("RUNNER_ENVIRONMENT")=="github-hosted" and sys.platform.startswith("linux"))

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--catalog",type=Path,default=Path("quality-data/swe-catalog.json"))
    p.add_argument("--plan",type=Path,required=True,help="Explicit reviewed local checkout/context/image plan")
    p.add_argument("--output",type=Path,default=Path("quality-data/swe-verified.json"))
    p.add_argument("--hours",type=float,default=12)
    p.add_argument("--continue-on-control-mismatch",action="store_true")
    p.add_argument("--rejections",type=Path)
    p.add_argument("--github-hosted",action="store_true",
                   help="Explicit disposable GitHub-hosted control runner; no Ollama inference")
    args=p.parse_args()
    if args.github_hosted and not hosted_control_environment():
        p.error("Hosted control mode requires a disposable Linux GitHub-hosted runner")
    idle_check=(lambda: None) if args.github_hosted else run.require_idle
    if not 0<args.hours<=12:
        p.error("Hours must be within (0,12]")
    rejections_path=args.rejections or args.output.with_name(args.output.stem+"-rejections.json")
    infrastructure_path=args.output.with_name(args.output.stem+"-infrastructure.json")
    inputs=[args.catalog,args.plan,args.output,rejections_path,infrastructure_path]
    if len({path.resolve() for path in inputs})!=len(inputs):
        p.error("Catalog, plan, output and rejection journal must use separate files")
    catalog=read_catalog(args.catalog)
    entries=validate_plan(json.loads(args.plan.read_text(encoding="utf-8")),catalog)
    root=Path(__file__).resolve().parent.parent
    deadline=time.monotonic()+args.hours*3600
    with contextlib.ExitStack() as locks:
        for name in ("ollama-benchmark-overnight","ollama-benchmark-adaptive"):
            locks.enter_context(run.exclusive_lock(root/name/"benchmark.lock"))
        locks.enter_context(run.exclusive_lock(args.output.parent/"swe-prepare.lock"))
        idle_check()
        locks.enter_context(control_ownership(root/"ollama-benchmark-adaptive"))
        existing=read_existing_controls(args.output,catalog)
        rejected={}
        if rejections_path.exists():
            previous=json.loads(rejections_path.read_text(encoding="utf-8"))
            checksum=previous.pop("sha256")
            if previous.get("schema")!=1 or swe_catalog.digest(previous)!=checksum:
                raise ValueError("Invalid existing rejection journal")
            for record in previous["records"]:
                rejected[record["identity"]]=record
        for entry in entries:
            if deadline-time.monotonic()<2*swe.MIN_TIMEOUT+150:
                print("Preparation deadline reached; verified controls preserved.")
                break
            ident=(entry["suite"],entry["id"])
            task=reviewed_task(catalog[ident],entry)
            if ident in existing:
                if swe.key(existing[ident])==swe.key(task):
                    continue
                raise ValueError("Existing verified task uses another recipe; preserve it and use a separate output")
            if deadline-time.monotonic()<2*swe.MIN_TIMEOUT+90:
                print("Preparation deadline reached after context review; verified controls preserved.")
                break
            identity=swe.key(task)
            if args.continue_on_control_mismatch and identity in rejected:
                print(task["suite"],task["id"],"CONTROL_MISMATCH_REUSED",flush=True)
                continue
            try:
                existing[ident]=verify_task(task,idle_check=idle_check)
            except ControlInfrastructure as exc:
                evidence={"schema":1,"identity":identity,"suite":task["suite"],"id":task["id"],
                          "phase":exc.phase,"reason":exc.reason,"base_evidence":exc.base_evidence}
                evidence["sha256"]=swe_catalog.digest(evidence)
                prepare.write_json(infrastructure_path,evidence)
                print(task["suite"],task["id"],"CONTROL_INFRASTRUCTURE",exc.phase,exc.reason,flush=True)
                raise
            except ControlMismatch as exc:
                if not args.continue_on_control_mismatch:
                    raise
                rejected[identity]={"identity":identity,"suite":task["suite"],"id":task["id"],
                                    "reason":str(exc),"phase":exc.phase,"evidence":exc.evidence,
                                    "base_evidence":exc.base_evidence}
                journal={"schema":1,"records":list(rejected.values())}
                journal["sha256"]=swe_catalog.digest(journal)
                prepare.write_json(rejections_path,journal)
                print(task["suite"],task["id"],"CONTROL_MISMATCH",exc.phase,
                      json.dumps({"result":exc.evidence,"confirmed_base":exc.base_evidence},sort_keys=True),flush=True)
                continue
            value={"schema":1,"tasks":list(existing.values())}
            value["sha256"]=swe_catalog.digest(value)
            prepare.write_json(args.output,value)
            print(task["suite"],task["id"],"VERIFIED",flush=True)

if __name__=="__main__":
    main()
