"""Model-only patch evaluation inside an explicit, offline prepared image."""
import hashlib
import json
import stat
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

BASE=Path("/opt/quality-repo")
RUNNER=Path("/opt/quality/run-tests.sh")
MAX_SOURCE=512*1024**2
MAX_PATCH=256*1024

class HarnessError(RuntimeError):
    """Fixed diagnostic code; never include candidate-controlled text."""


def safe(value):
    return (isinstance(value,str) and len(value)<=240
            and re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*",value)
            and all(p not in (".","..",".git") for p in value.split("/")))

def safe_archive_path(name):
    """Archive-only Linux names; model-editable paths remain restrictive."""
    if (not isinstance(name,str) or not name or len(name.encode("utf-8"))>4096
            or "\\" in name or any(ord(c)<32 or ord(c)==127 for c in name)):
        return False
    return all(p and p.casefold() not in (".","..",".git")
               and len(p.encode("utf-8"))<=255 for p in name.split("/"))

def extract_snapshot(tar, root):
    total=0
    count=0
    seen=set()
    for member in tar:
        name=member.name.rstrip("/") if member.isdir() else member.name
        count+=1
        total+=member.size
        if not safe_archive_path(name):
            raise HarnessError("SWE_SOURCE_ARCHIVE_PATH")
        if count>100000 or member.size<0 or total>MAX_SOURCE:
            raise HarnessError("SWE_SOURCE_ARCHIVE_BUDGET")
        if not (member.isdir() or member.isfile()) or getattr(member,"sparse",None):
            raise HarnessError("SWE_SOURCE_ARCHIVE_TYPE")
        if name in seen:
            raise HarnessError("SWE_SOURCE_ARCHIVE_DUPLICATE")
        seen.add(name)
        path=root/name
        if member.isdir():
            path.mkdir(parents=True,exist_ok=True)
        else:
            path.parent.mkdir(parents=True,exist_ok=True)
            with tar.extractfile(member) as src, path.open("xb") as dst:
                shutil.copyfileobj(src,dst)
            path.chmod(0o755 if member.mode&0o111 else 0o644)

def regular_source(root, name):
    path=root/name
    return safe(name) and path.is_file() and path.resolve()==path

def context_matches(root, path, content, meta=None):
    if not regular_source(root,path):
        return False
    source=root/path
    if source.stat().st_size>(512*1024 if meta is not None else 32*1024):
        return False
    raw=source.read_bytes()
    if meta is None:
        return raw==content.encode("utf-8")
    if (not isinstance(meta,dict) or set(meta)!={"start_line","end_line","file_sha256"}
            or type(meta.get("start_line")) is not int or type(meta.get("end_line")) is not int
            or not 1<=meta["start_line"]<=meta["end_line"]<=100000
            or hashlib.sha256(raw).hexdigest()!=meta["file_sha256"]):
        return False
    try:
        lines=raw.decode("utf-8",errors="strict").splitlines(keepends=True)
    except UnicodeError:
        return False
    return meta["end_line"]<=len(lines) and "".join(
        lines[meta["start_line"]-1:meta["end_line"]])==content

def git_base(*args):
    return subprocess.check_output(["git","-c","safe.directory=/opt/quality-repo","-C",str(BASE),*args],timeout=20)

def snapshot(root, commit):
    if git_base("rev-parse","HEAD").decode().strip()!=commit:
        raise HarnessError("SWE_BASE_IDENTITY")
    proc=subprocess.Popen(["git","-c","safe.directory=/opt/quality-repo","-C",str(BASE),"archive","--format=tar",commit],
                          stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
    try:
        with tarfile.open(fileobj=proc.stdout,mode="r|") as tar:
            extract_snapshot(tar,root)
        if proc.wait(timeout=20)!=0:
            raise HarnessError("SWE_SOURCE_ARCHIVE_FAILED")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=10)

def paths_in_patch(root, patch):
    if len(patch.encode())>MAX_PATCH or not patch.startswith("diff --git "):
        raise ValueError("Invalid unified diff")
    raw=subprocess.run(["git","apply","--numstat","-z","-"],cwd=root,input=patch.encode(),
                       capture_output=True,timeout=15,check=False)
    if raw.returncode or len(raw.stdout)>MAX_PATCH:
        raise ValueError("Invalid patch path metadata")
    paths=set()
    for record in raw.stdout.split(b"\0"):
        if not record:
            continue
        parts=record.decode().split("\t",2)
        if len(parts)!=3 or not parts[0].isdigit() or not parts[1].isdigit() or not safe(parts[2]):
            raise ValueError("Unsupported patch path or binary/rename")
        if parts[2] in paths:
            raise ValueError("Duplicate patch path")
        paths.add(parts[2])
    if not paths:
        raise ValueError("Empty patch")
    return paths

def protected_fingerprints(root, paths):
    """Bounded integrity check for test-patch files, not adversarial proof."""
    evidence={}
    total=0
    for name in sorted(paths):
        if not safe(name):
            raise HarnessError("SWE_PROTECTED_PATH_INVALID")
        path=root/name
        # Even deleted files must not become aliases of another path.
        if path.resolve()!=path:
            raise HarnessError("SWE_PROTECTED_PATH_INVALID")
        if not path.exists():
            evidence[name]=None
            continue
        before=path.lstat()
        if not stat.S_ISREG(before.st_mode):
            raise HarnessError("SWE_PROTECTED_PATH_INVALID")
        total+=before.st_size
        if total>MAX_SOURCE:
            raise HarnessError("SWE_PROTECTED_FILE_BUDGET")
        digest=hashlib.sha256()
        remaining=before.st_size
        with path.open("rb") as stream:
            while remaining:
                chunk=stream.read(min(remaining,1024*1024))
                if not chunk:
                    raise HarnessError("SWE_PROTECTED_FILE_CHANGED")
                digest.update(chunk)
                remaining-=len(chunk)
            if stream.read(1):
                raise HarnessError("SWE_PROTECTED_FILE_CHANGED")
        after=path.lstat()
        if (before.st_size,before.st_mtime_ns,before.st_ino)!=(after.st_size,after.st_mtime_ns,after.st_ino):
            raise HarnessError("SWE_PROTECTED_FILE_CHANGED")
        evidence[name]=(before.st_size,stat.S_IMODE(before.st_mode),digest.hexdigest())
    return evidence

def test_patch_diagnostic(raw):
    """Classify a trusted dataset test-patch failure without emitting its contents."""
    message=raw[:64*1024].lower()
    if b"already exists" in message:
        return "SWE_TEST_PATCH_TARGET_EXISTS"
    if b"no such file or directory" in message or b"does not exist" in message:
        return "SWE_TEST_PATCH_TARGET_MISSING"
    if b"corrupt patch" in message or b"unrecognized input" in message:
        return "SWE_TEST_PATCH_FORMAT"
    if b"patch does not apply" in message or b"patch failed" in message:
        return "SWE_TEST_PATCH_CONTEXT_MISMATCH"
    if b"permission denied" in message:
        return "SWE_TEST_PATCH_PERMISSION"
    return "SWE_TEST_PATCH_FAILED"

def trusted_crlf_test_patch(root, patch, path, expected_blob):
    """Restore CRLF in a reviewed LF-only test diff against an exact base blob.

    Only hunk payload line endings change. No whitespace matching flags,
    context edits, new paths, or changes to the pinned dataset record.
    The ordinary git apply --check remains mandatory.
    """
    if not regular_source(root,path):
        return patch
    source=root/path
    if source.stat().st_size>MAX_PATCH:
        return patch
    raw=source.read_bytes()
    blob=hashlib.sha1(b"blob "+str(len(raw)).encode("ascii")+b"\0"+raw).hexdigest()
    if (blob!=expected_blob or not raw.endswith(b"\r\n")
            or b"\n" in raw.replace(b"\r\n",b"")
            or b"\r" in raw.replace(b"\r\n",b"")):
        return patch
    header=f"diff --git a/{path} b/{path}\n"
    lines=patch.splitlines(keepends=True)
    if lines.count(header)!=1:
        return patch
    start=lines.index(header)
    end=next((i for i in range(start+1,len(lines))
              if lines[i].startswith("diff --git ")),len(lines))
    section=lines[start:end]
    if (f"--- a/{path}\n" not in section or f"+++ b/{path}\n" not in section
            or any("\r" in line for line in section)
            or any(line.startswith(("new file mode","deleted file mode","old mode",
                                    "new mode","rename ","copy ","GIT binary patch"))
                   for line in section)):
        return patch
    in_hunk=False
    for i,line in enumerate(section):
        if line.startswith("@@ "):
            in_hunk=True
        elif in_hunk:
            if not line.endswith("\n") or line[0] not in " +-":
                return patch
            section[i]=line[:-1]+"\r\n"
    if not in_hunk:
        return patch
    return "".join(lines[:start]+section+lines[end:])


def apply(root,patch, trusted_test=False):
    for opts in (["--check"],[]):
        result=subprocess.run(["git","apply","--whitespace=nowarn",*opts,"-"],cwd=root,input=patch.encode(),
                              stdout=subprocess.DEVNULL,
                              stderr=subprocess.PIPE if trusted_test else subprocess.DEVNULL,
                              timeout=20,check=False)
        if result.returncode:
            if trusted_test:
                raise HarnessError(test_patch_diagnostic(result.stderr or b""))
            return False
    return True

def score(baseline, observed):
    expected=set(baseline)
    if not isinstance(observed,dict) or not all(isinstance(k,str) and v in ("PASS","FAIL","SKIP") for k,v in observed.items()):
        raise HarnessError("SWE_TEST_RESULT_INVALID")
    states=("PASS","FAIL","SKIP","MISSING")
    transitions={a:{b:0 for b in states} for a in states}
    for name, before in baseline.items():
        transitions[before][observed.get(name,"MISSING")]+=1
    baseline_ok=all(transitions[a][b]==0 for a in states for b in states if a!=b)
    passed_tests=sum(transitions[a]["PASS"] for a in states)
    return {"status":"PASS" if passed_tests==len(expected) else "FAIL","baseline_ok":baseline_ok,
            "expected_tests":len(expected),"passed_tests":passed_tests,
            "transition_counts":transitions}

def evaluate(payload):
    task,patch=payload["task"],payload["solution"]
    if not RUNNER.is_file() or not BASE.is_dir():
        raise HarnessError("SWE_IMAGE_CONTRACT")
    with tempfile.TemporaryDirectory(dir="/tmp") as temp:
        root=Path(temp)/"source"
        root.mkdir()
        snapshot(root,task["base_commit"])
        for path,content in task["context"].items():
            if not context_matches(root,path,content,task.get("context_slices",{}).get(path)):
                raise HarnessError("SWE_CONTEXT_MISMATCH")
        test_patch=task["test_patch"]
        protected=paths_in_patch(root,test_patch)
        # PolyBench Gson 2479 stores LF hunks against one CRLF test blob.
        # Restore its original EOL only for the independently reviewed base.
        if (task.get("id")=="google__gson-2479"
                and task["base_commit"]=="4dfae77af3d543bea2782f85a154cc070290f086"):
            test_patch=trusted_crlf_test_patch(
                root,test_patch,"gson/src/test/java/com/google/gson/GsonBuilderTest.java",
                "0dfa92b790434f9924d5080c26bdca40ef19b5cd")
            if paths_in_patch(root,test_patch)!=protected:
                raise HarnessError("SWE_TEST_PATCH_TARGET_CHANGED")
        if not apply(root,test_patch,trusted_test=True):
            raise HarnessError("SWE_TEST_PATCH_FAILED")
        protected_before=protected_fingerprints(root,protected)
        if patch.strip():
            try:
                paths=paths_in_patch(root,patch)
            except (ValueError,UnicodeError):
                return {"status":"FAIL","reason":"INVALID_PATCH"}
            allowed=set(task["editable_paths"])
            if (not paths<=allowed or paths&protected or any(not regular_source(root,p) for p in paths)
                    or re.search(r"(?m)^(?:new file mode|deleted file mode|old mode|new mode|rename (?:from|to)|copy (?:from|to)|GIT binary patch)\b",patch)):
                return {"status":"FAIL","reason":"PATCH_OUTSIDE_REVIEWED_SOURCE"}
            if not apply(root,patch):
                return {"status":"FAIL","reason":"PATCH_DID_NOT_APPLY"}
        if protected_fingerprints(root,protected)!=protected_before:
            raise HarnessError("SWE_PROTECTED_TEST_CHANGED")
        output=Path(temp)/"test-results.json"
        # Trusted image-local adapter runs with explicit project/output args;
        # it must normalize actual test results, never infer a pass from exit 0.
        proc=subprocess.run(["/bin/bash",str(RUNNER),str(root),str(output)],cwd=root,
                            stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=540,check=False)
        if protected_fingerprints(root,protected)!=protected_before:
            raise HarnessError("SWE_PROTECTED_TEST_CHANGED")
        if proc.returncode:
            diagnostic={21:"SWE_RECIPE_INVALID",22:"SWE_TEST_COMMAND_TIMEOUT",
                        23:"SWE_TEST_COMMAND_UNAVAILABLE",24:"SWE_REPORT_MISSING",
                        25:"SWE_REPORT_INVALID",26:"SWE_REPORT_EXIT_INCONSISTENT",
                        27:"SWE_REPORT_STALE",28:"SWE_REPORT_OUTPUT_FAILED",
                        29:"SWE_DEPENDENCY_UNAVAILABLE",30:"SWE_RECIPE_PERMISSION",
                        31:"SWE_TOOL_CONFIGURATION",32:"SWE_COMPILATION_FAILED",
                        33:"SWE_NO_TESTS_DISCOVERED",34:"SWE_RUNTIME_INCOMPATIBLE",
                        35:"SWE_TIMEZONE_PREREQUISITE_FAILED",36:"SWE_COMMAND_EXIT_UNEXPECTED",
                        37:"SWE_COMMAND_OUTPUT_UNCLOSED",
                        38:"SWE_REPORT_DUPLICATE_JSON",39:"SWE_JEST_ASSERTION_SCHEMA",
                        40:"SWE_JEST_REPORT_PATH",41:"SWE_JEST_DUPLICATE_SUITE",
                        42:"SWE_JEST_STATUS_CONFLICT",43:"SWE_JEST_SUITE_NOT_EXECUTED",
                        44:"SWE_JEST_CONFLICTING_OUTCOMES",45:"SWE_REPORT_AGGREGATE_BUDGET",
                        46:"SWE_MAVEN_SYMBOL_UNRESOLVED",47:"SWE_JAVA_COMPILER_INCOMPATIBLE",
                        48:"SWE_NATIVE_BUILD_EXECUTION_BLOCKED",49:"SWE_TEST_EXECUTION_SKIPPED",50:"SWE_JEST_JSON_INVALID",
                        51:"SWE_JEST_ASSERTION_ID_INVALID",52:"SWE_JEST_ASSERTION_ID_MISSING",
                        53:"SWE_JEST_ASSERTION_ID_SCALAR",54:"SWE_JEST_ASSERTION_ID_STRUCTURED",
                        55:"SWE_MAVEN_SUCCESS_WITHOUT_REPORTS",56:"SWE_MAVEN_FAILED_WITHOUT_REPORTS",
                        57:"SWE_MAVEN_FORK_FAILURE",58:"SWE_MAVEN_JVM_MEMORY",59:"SWE_MAVEN_THREAD_LIMIT",
                        60:"SWE_MAVEN_STORAGE_EXHAUSTED",61:"SWE_MAVEN_JAVA_AGENT_FAILURE",
                        62:"SWE_MAVEN_SUREFIRE_GOAL_FAILED",63:"SWE_MAVEN_COMPILER_GOAL_FAILED",
                        64:"SWE_MAVEN_LICENSE_GOAL_FAILED",65:"SWE_MAVEN_CHECKSTYLE_GOAL_FAILED",
                        66:"SWE_MAVEN_JACOCO_GOAL_FAILED",67:"SWE_MAVEN_OTHER_GOAL_FAILED",
                        68:"SWE_MAVEN_XML_DISABLED",69:"SWE_MAVEN_JVM_START_FAILURE",
                        70:"SWE_MAVEN_PROCESS_SIGNAL",71:"SWE_MAVEN_CLASS_LOADING_FAILURE",
                        73:"SWE_MAVEN_RESOURCE_GOAL_FAILED",74:"SWE_MAVEN_SUREFIRE_CLASSPATH_FAILURE",
                        75:"SWE_MAVEN_SUREFIRE_EARLY_ABORT_CONFIGURATION",
                        76:"SWE_MAVEN_TEST_FAILURE_WITHOUT_REPORTS",77:"SWE_MAVEN_LINKAGE_FAILURE"}.get(
                            proc.returncode,"SWE_RECIPE_RUNNER_FAILED")
            raise HarnessError(diagnostic)
        if not output.is_file() or output.is_symlink() or output.stat().st_size>16*1024**2:
            raise HarnessError("SWE_REPORT_OUTPUT_INVALID")
        data=json.loads(output.read_text())
        if data.get("candidate_build_failed") is True:
            if not patch.strip():
                raise HarnessError("SWE_BASE_BUILD_FAILED")
            return {"status":"FAIL","reason":"CANDIDATE_BUILD_FAILED"}
        return score(task["baseline"],data["tests"])

if __name__=="__main__":
    try:
        result=evaluate(json.load(sys.stdin))
    except HarnessError as exc:
        result={"status":"HARNESS_ERROR","reason":str(exc)}
    except subprocess.TimeoutExpired:
        result={"status":"EVAL_TIMEOUT"}
    except Exception as exc:
        result={"status":"HARNESS_ERROR","reason":type(exc).__name__}
    print(json.dumps(result),flush=True)
