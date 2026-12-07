"""Local reviewed SWE instance contract. Missing controls never become a score."""
import hashlib
import json
from pathlib import Path
import re
import swe_catalog

SUITES=swe_catalog.SUITES
BUDGET_GIB=3.5
MEMORY_MIB=3072
TMPFS_MIB=1024
MIN_TIMEOUT=600
MAX_CONTEXT_BYTES=32*1024
MAX_REVIEWED_FILE_BYTES=512*1024
MAX_REVIEWED_LINES=100000
MAX_IMAGE_BYTES=8*1024**3

def safe_path(value):
    return (isinstance(value,str) and len(value)<=240
            and re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*",value)
            and all(p not in (".","..",".git") for p in value.split("/")))

def key(task):
    value={k:v for k,v in task.items() if k!="controls"}
    # A different host-side evaluator or sandbox may change control outcomes.
    # Images already bind the embedded recipe, dependencies and adapters.
    files=("swe_worker.py","swe.py","run.py","verify_swe.py","swe_catalog.py",
           "swe_recipe_runner.py","swe_results.py","swe-recipe-tests.sh")
    value["evaluator_sha256"]={name:hashlib.sha256(Path(__file__).with_name(name).read_bytes()).hexdigest()
                               for name in files}
    value["sandbox_policy"]={"memory_mib":MEMORY_MIB,"tmpfs_mib":TMPFS_MIB,"timeout":MIN_TIMEOUT,
                              "reserve_gib":1.0,"emergency_gib":0.5}
    return swe_catalog.digest(value)

def validate(task, require_controls=True):
    suite=task.get("suite")
    source=task.get("source",{})
    dataset,rev=(swe_catalog.POLY_DATASET,swe_catalog.POLY_REVISION) if suite in SUITES[:4] else (swe_catalog.MULTI_DATASET,swe_catalog.MULTI_REVISION)
    if (suite not in SUITES or task.get("language")!=suite.rsplit("-",1)[-1]
            or source.get("dataset")!=dataset or source.get("revision")!=rev
            or not re.fullmatch(r"[a-f0-9]{64}",source.get("asset_sha256",""))
            or not re.fullmatch(r"[a-f0-9]{40}",task.get("base_commit",""))
            or not re.fullmatch(r"sha256:[a-f0-9]{64}",task.get("image_id",""))
            or not re.fullmatch(r"[a-z0-9_.-]+/[a-z0-9_.-]+",task.get("repo",""))
            or not isinstance(task.get("pull_number"),int) or task["pull_number"]<=0):
        raise ValueError("Invalid SWE identity.")
    context=task.get("context")
    editable=task.get("editable_paths")
    if (not isinstance(context,dict) or not 1<=len(context)<=12
            or not all(safe_path(p) and isinstance(v,str) for p,v in context.items())
            or sum(len(v.encode()) for v in context.values())+len(task["prompt"].encode())>MAX_CONTEXT_BYTES
            or not isinstance(editable,list) or not editable or len(set(editable))!=len(editable)
            or not all(p in context and safe_path(p) for p in editable)):
        raise ValueError("Invalid reviewed context or editable paths.")
    slices=task.get("context_slices",{})
    if not isinstance(slices,dict) or not set(slices)<=set(context):
        raise ValueError("Invalid reviewed context excerpts.")
    for path,meta in slices.items():
        if (not isinstance(meta,dict) or set(meta)!={"start_line","end_line","file_sha256"}
                or type(meta.get("start_line")) is not int or type(meta.get("end_line")) is not int
                or not 1<=meta["start_line"]<=meta["end_line"]<=MAX_REVIEWED_LINES
                or not isinstance(meta.get("file_sha256"),str)
                or not re.fullmatch(r"[a-f0-9]{64}",meta["file_sha256"])
                or len(context[path].splitlines(keepends=True))!=meta["end_line"]-meta["start_line"]+1):
            raise ValueError("Invalid reviewed source excerpt identity.")
    if any(re.search(r"(?i)(^|/)(test|tests|__tests__|spec|specs|\.github|\.git)(/|$)|(?:^|/)(?:pom\.xml|build\.gradle(?:\.kts)?|settings\.gradle(?:\.kts)?|package(?:-lock)?\.json|yarn\.lock|pnpm-lock\.yaml|pyproject\.toml|setup\.py|conftest\.py|jest\.config\.[a-z]+)$|(?:\.test|\.spec)\.",p) for p in editable):
        raise ValueError("Test/build/config paths are not editable in this restricted protocol.")
    baseline=task.get("baseline")
    if (not isinstance(baseline,dict) or not baseline or len(baseline)>swe_catalog.MAX_TEST_NAMES
            or not all(isinstance(k,str) and k and v in ("PASS","FAIL","SKIP","MISSING") for k,v in baseline.items())
            or all(v=="PASS" for v in baseline.values())):
        raise ValueError("Missing verified test transitions.")
    if not all(isinstance(task.get(k),str) and task[k].strip() and len(task[k].encode())<=swe_catalog.MAX_PATCH for k in ("reference","test_patch")):
        raise ValueError("Invalid patch assets.")
    if require_controls:
        controls=task.get("controls",{})
        if controls.get("identity")!=key(task) or controls.get("base")!="FAIL" or controls.get("base_transitions_verified") is not True or controls.get("reference")!="PASS":
            raise ValueError("SWE instance requires exact image-bound base and reference controls.")
        counts=("expected_tests","base_passed_tests","reference_passed_tests")
        if (any(type(controls.get(k)) is not int for k in counts)
                or controls["expected_tests"]!=len(baseline)
                or controls["base_passed_tests"]!=sum(v=="PASS" for v in baseline.values())
                or controls["reference_passed_tests"]!=len(baseline)):
            raise ValueError("SWE control receipt lacks consistent exact test counts.")

def validate_result(task, result, require_counts=False):
    """Require coherent exact test evidence, never a bare PASS."""
    status=result.get("status")
    if status not in ("PASS","FAIL"):
        return
    fields=("baseline_ok","expected_tests","passed_tests")
    if not any(k in result for k in fields):
        if (not require_counts and status=="FAIL" and result.get("reason") in
                ("INVALID_PATCH","PATCH_OUTSIDE_REVIEWED_SOURCE","PATCH_DID_NOT_APPLY","CANDIDATE_BUILD_FAILED")):
            return
        raise ValueError("SWE result lacks test evidence")
    expected=len(task["baseline"])
    base, count, passed=(result.get(k) for k in fields)
    baseline_passes=sum(v=="PASS" for v in task["baseline"].values())
    if (type(base) is not bool or type(count) is not int or type(passed) is not int
            or count!=expected or not 0<=passed<=count
            or (status=="PASS")!=(passed==count)
            or (base and passed!=baseline_passes)):
        raise ValueError("SWE test evidence is inconsistent")
    if "transition_counts" in result:
        states=("PASS","FAIL","SKIP","MISSING")
        matrix=result["transition_counts"]
        if (not isinstance(matrix,dict) or set(matrix)!=set(states)
                or any(not isinstance(row,dict) or set(row)!=set(states)
                       or any(type(n) is not int or n<0 for n in row.values())
                       for row in matrix.values())):
            raise ValueError("Invalid aggregate SWE transition evidence")
        if (any(sum(matrix[state].values())!=sum(v==state for v in task["baseline"].values())
                for state in states)
                or sum(matrix[state]["PASS"] for state in states)!=passed
                or base!=all(matrix[a][b]==0 for a in states for b in states if a!=b)):
            raise ValueError("Aggregate SWE transitions contradict test counts")

def make_prompt(task):
    # File selection is separately reviewed against the base commit, never
    # derived from the gold patch. No test patch, gold, expected test names or
    # upstream hints are sent to the model.
    parts=["Fix this repository issue. Return only a unified git diff (diff --git a/... b/...).",
           "Edit only these existing source files: "+", ".join(task["editable_paths"]),
           "Repository: "+task["repo"]+" at "+task["base_commit"],"Issue/description:\n"+task["prompt"]]
    for path,value in sorted(task["context"].items()):
        meta=task.get("context_slices",{}).get(path)
        label=(" (reviewed excerpt, lines "+str(meta["start_line"])+"–"+str(meta["end_line"])+
               "; omitted lines not shown)") if meta else ""
        parts.append("Base source "+path+label+":\n"+value)
    return "\n\n".join(parts)

def inspect_image(docker,image):
    info=json.loads(docker("image","inspect",image))
    if len(info)!=1 or info[0].get("Id")!=image:
        raise ValueError("Repository image identity mismatch")
    item=info[0]
    if (item.get("Os")!="linux" or item.get("Architecture")!="amd64"
            or item.get("Config",{}).get("Volumes")
            or type(item.get("Size")) is not int or not 0<item["Size"]<=MAX_IMAGE_BYTES):
        raise ValueError("Repository image exceeds reviewed sandbox contract")
    return image

def load_verified(path):
    raw=json.loads(path.read_text(encoding="utf-8"))
    checksum=raw.pop("sha256")
    if raw.get("schema")!=1 or swe_catalog.digest(raw)!=checksum or not isinstance(raw.get("tasks"),list):
        raise ValueError("Invalid verified SWE bundle.")
    rows=raw["tasks"]
    ids=set()
    prs=set()
    for task in rows:
        validate(task)
        identity=(task["suite"],task["id"])
        pr=(task["repo"],task["pull_number"])
        if identity in ids or pr in prs:
            raise ValueError("Duplicate SWE instance or repository PR in cohorts.")
        ids.add(identity)
        prs.add(pr)
    chosen=[]
    for suite in SUITES:
        group=sorted((t for t in rows if t["suite"]==suite),key=lambda t:swe_catalog.digest([suite,t["id"]]))
        if len(group)<15:
            raise ValueError("Incomplete verified SWE cohort: "+suite)
        chosen.extend(group[:15])
    return chosen
