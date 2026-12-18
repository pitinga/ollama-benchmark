"""Assemble local exact verified SWE shards; never infer controls from a receipt."""
import argparse
from collections import Counter
import json
from pathlib import Path
import os

import run
import swe
import swe_catalog
import verify_swe

MAX_SHARDS=420
MAX_FILE=256*1024*1024

def check_input(path):
    if not path.is_file() or path.is_symlink() or not 0<path.stat().st_size<=MAX_FILE:
        raise ValueError("Missing, unsafe or oversized SWE assembly input")

def assemble(catalog,shards,complete=False):
    if not 1<=len(shards)<=MAX_SHARDS:
        raise ValueError("Invalid number of verified shards")
    found={}
    prs={}
    for shard in shards:
        check_input(shard)
        for ident,task in verify_swe.read_existing_controls(shard,catalog).items():
            pr=(task["repo"],task["pull_number"])
            if ident in found:
                if found[ident]!=task:
                    raise ValueError("Conflicting verified task shards")
                continue
            if pr in prs:
                raise ValueError("Duplicate repository PR across shards")
            found[ident]=task
            prs[pr]=ident
            if len(found)>MAX_SHARDS:
                raise ValueError("Too many verified tasks")
    counts=Counter(task["suite"] for task in found.values())
    progress={suite:{"verified":counts[suite],"required":15,
                     "remaining":max(0,15-counts[suite])} for suite in swe.SUITES}
    ready=all(counts[suite]>=15 for suite in swe.SUITES)
    if complete and not ready:
        raise ValueError("Incomplete verified SWE cohort: "+",".join(s for s in swe.SUITES if counts[s]<15))
    rows=sorted(found.values(),key=lambda t:(swe.SUITES.index(t["suite"]),swe_catalog.digest([t["suite"],t["id"]])))
    result={"schema":1,"tasks":rows}
    result["sha256"]=swe_catalog.digest(result)
    return result,progress,ready

def readiness(value,docker=run.docker):
    """Read-only check of exact deterministic selection on one Docker engine."""
    before=docker("info","--format","{{.ID}}|{{.OSType}}")
    if not isinstance(before,str) or not before.endswith("|linux") or len(before.split("|")[0])<6:
        raise ValueError("Cannot identify Linux Docker engine")
    listed=docker("image","ls","--all","--no-trunc","--quiet").splitlines()
    import re
    if len(listed)>100000 or any(not re.fullmatch(r"sha256:[a-f0-9]{64}",x) for x in listed):
        raise ValueError("Invalid exact Docker image inventory")
    installed=set(listed)
    checked={}
    progress={}
    for suite in swe.SUITES:
        group=sorted((t for t in value["tasks"] if t["suite"]==suite),
                     key=lambda t:swe_catalog.digest([suite,t["id"]]))[:15]
        states=Counter()
        for task in group:
            image=task["image_id"]
            if image not in checked:
                if image not in installed:
                    checked[image]="MISSING"
                else:
                    try:
                        swe.inspect_image(docker,image)
                        checked[image]="AVAILABLE"
                    except ValueError:
                        checked[image]="INCOMPATIBLE"
            states[checked[image]]+=1
        progress[suite]={"selected":len(group),"available":states["AVAILABLE"],
                         "missing":states["MISSING"],"incompatible":states["INCOMPATIBLE"],
                         "unprepared":15-len(group)}
    after=docker("info","--format","{{.ID}}|{{.OSType}}")
    if before!=after:
        raise ValueError("Docker engine changed during readiness inspection")
    ready=all(p["available"]==15 for p in progress.values())
    return {"status":"READY_AT_INSPECTION" if ready else "NOT_READY",
            "cohorts":progress,"distinct_images_checked":len(checked)}

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--catalog",type=Path,required=True)
    parser.add_argument("--shard",type=Path,action="append",required=True)
    parser.add_argument("--output",type=Path,required=True)
    parser.add_argument("--require-complete",action="store_true")
    parser.add_argument("--check-images",action="store_true",help="Read-only inspect exact local image IDs")
    parser.add_argument("--require-ready",action="store_true",help="Require all 105 selected task images and exact verified metadata")
    args=parser.parse_args()
    paths=[args.catalog,*args.shard,args.output]
    if len({p.resolve() for p in paths})!=len(paths) or args.output.exists() or args.output.is_symlink():
        parser.error("Use distinct existing inputs and a new output path")
    check_input(args.catalog)
    catalog=verify_swe.read_catalog(args.catalog)
    value,progress,ready=assemble(catalog,args.shard,args.require_complete or args.require_ready)
    availability=readiness(value) if args.check_images or args.require_ready else "NOT_CHECKED"
    if args.require_ready and availability["status"]!="READY_AT_INSPECTION":
        print(json.dumps({"status":"NOT_READY","local_image_availability":availability},sort_keys=True))
        raise SystemExit(2)
    # Exclusive create prevents replacing existing local evidence. No source,
    # patches, test names or model prompts go to stdout.
    args.output.parent.mkdir(parents=True,exist_ok=True)
    with args.output.open("x",encoding="utf-8") as stream:
        json.dump(value,stream,indent=2,ensure_ascii=True,allow_nan=False)
        stream.flush()
        os.fsync(stream.fileno())
    print(json.dumps({"status":"COMPLETE_METADATA" if ready else "PARTIAL_METADATA",
                      "local_image_availability":availability,
                      "progress":progress,"sha256":value["sha256"]},sort_keys=True))

if __name__=="__main__":
    main()
