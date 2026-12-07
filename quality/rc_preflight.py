"""Read-only V3.8 RC readiness: exact 15 cohorts, trusted local images, Linux engine."""
import argparse
import json
from pathlib import Path
import re

import run

IMAGES = (
    "ollama-quality-evalplus:0.3.1", "node:24-bookworm-slim",
    "ollama-quality-java:25", "ollama-quality-typescript:24",
    "ollama-quality-exercise-node:24", "ollama-quality-groovy:4.0.24",
    "ollama-quality-godot:4.7.2", "ollama-quality-gradle:9.1.0",
)

def preflight(path, docker=run.docker):
    bundle=run.load_bundle(path)
    if bundle.get("cohort_profile")!="expanded-v5":
        raise ValueError("RC requires the exact expanded-v5 task bundle")
    suites=tuple(run.GRADLE_PROFILE_SUITES)
    if len(suites)!=15 or {t["suite"] for t in bundle["tasks"]}!=set(suites):
        raise ValueError("RC cohort identity differs")
    selected=run.select_tasks(bundle,suites,15)
    if len(selected)!=225 or any(sum(t["suite"]==s for t in selected)!=15 for s in suites):
        raise ValueError("RC requires 15 tasks in each of 15 cohorts")
    engine=docker("info","--format","{{.ID}}|{{.OSType}}")
    if not re.fullmatch(r"[A-Za-z0-9:_-]{6,128}\|linux",engine):
        raise ValueError("RC requires a Linux Docker engine")
    images={}
    for ref in IMAGES:
        values=json.loads(docker("image","inspect",ref))
        if not isinstance(values,list) or len(values)!=1:
            raise ValueError("Ambiguous evaluator image: "+ref)
        row=values[0]
        ident=row.get("Id","")
        if (not re.fullmatch(r"sha256:[a-f0-9]{64}",ident) or row.get("Os")!="linux"
                or row.get("Architecture")!="amd64" or row.get("Config",{}).get("Volumes")):
            raise ValueError("Incompatible evaluator image: "+ref)
        images[ref]=ident
    if docker("info","--format","{{.ID}}|{{.OSType}}")!=engine:
        raise ValueError("Docker engine changed during preflight")
    return {"status":"RC_INPUTS_READY_AT_INSPECTION","profile":"expanded-v5",
            "cohorts":15,"scheduled":225,"swe_deferred":105,"full_quality_complete":False,
            "bundle_sha256":bundle["sha256"],"images":images}

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tasks",type=Path,required=True)
    args=parser.parse_args()
    print(json.dumps(preflight(args.tasks),sort_keys=True))

if __name__=="__main__":
    main()
