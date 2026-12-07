"""Inspect actual pinned upstream images on a disposable Linux CI runner.

This is image/base/toolchain preparation, not base/gold test validation.
No repository code, installation script, or model inference is run.
"""
import argparse
from collections import Counter
import json
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tempfile
import time
import uuid

import swe_catalog
import swe_images
import swe_plan

GIB = 1024**3
RESERVE_DISK = 15 * GIB
MAX_IMAGE_BYTES = 8 * GIB
IMAGE_ID = re.compile(r"sha256:[a-f0-9]{64}\Z")
COMMIT = re.compile(r"[a-f0-9]{40}\Z")
SAFE_DIR = re.compile(r"/(?:[a-zA-Z0-9_.-]+/)*[a-zA-Z0-9_.-]+\Z")
TOOL_PROBE = """for tool in git python3 python mvn gradle node npm yarn pnpm; do
if command -v "$tool" >/dev/null 2>&1; then printf '%s\\n' "$tool"; fi
done"""

def docker(*args, timeout=30):
    result = subprocess.run(["docker", *args], capture_output=True,
                            text=True, timeout=timeout, check=False)
    if len(result.stdout) > 2 * 1024 * 1024 or len(result.stderr) > 2 * 1024 * 1024:
        raise ValueError("Docker metadata exceeded budget")
    return result

def inspect(reference, command=docker):
    result = command("image", "inspect", reference)
    if result.returncode:
        return None
    rows = json.loads(result.stdout)
    if not isinstance(rows, list) or len(rows) != 1:
        raise ValueError("Unexpected image inspection")
    value = rows[0]
    if not IMAGE_ID.fullmatch(value.get("Id", "")):
        raise ValueError("Invalid local image identity")
    return value

def safe_directory(path):
    return (isinstance(path, str) and SAFE_DIR.fullmatch(path)
            and all(part not in (".", "..", ".git") for part in PurePosixPath(path).parts))

def repository_candidates(row, workdir):
    # Bounded conventional upstream image layouts; no recursive filesystem walk.
    repo = row["repo"].split("/")[1]
    roots = ("/testbed", "/workspace", "/app", "/repo", "/code", "/src",
             "/project", "/home", "/opt", "/usr/src")
    paths = [workdir, "/home/" + repo]
    for root in roots:
        paths.extend((root, root + "/" + repo))
    return list(dict.fromkeys(p for p in paths if safe_directory(p)))

def git_observation(path, stdout):
    rows = stdout.splitlines()
    if len(rows) != 2 or rows[0] != path or not COMMIT.fullmatch(rows[1]):
        return None
    return rows[1]

def canonical_ref(reference):
    return reference.removeprefix("docker.io/")

def valid_pin(row):
    ref = row.get("pinned_reference", "")
    base, separator, pin = ref.rpartition("@")
    expected = swe_images.official_image(row).rsplit(":", 1)[0]
    if not separator or base != expected or not IMAGE_ID.fullmatch(pin):
        raise ValueError("Foreign or mutable image reference")
    if pin not in (row.get("registry_digest"), row.get("platform_digest")):
        raise ValueError("Image pin is not bound to manifest inventory")
    return ref

def git_failure(result):
    # Diagnostic category only; never expose image-controlled stderr.
    if result.returncode == 0:
        return "ROOT_OR_HEAD_UNCONFIRMED"
    message = result.stderr.lower()
    if "dubious ownership" in message:
        return "GIT_ACCESS_DENIED"
    if "permission denied" in message:
        return "GIT_ACCESS_DENIED"
    if "executable file not found" in message:
        return "GIT_EXECUTABLE_UNAVAILABLE"
    if "bad revision" in message or "unknown revision" in message or "ambiguous argument" in message:
        return "GIT_HEAD_UNRESOLVED"
    if "not a git repository" in message:
        return "GIT_REPOSITORY_NOT_FOUND"
    if "cannot change to" in message or "no such file or directory" in message:
        return "GIT_PATH_OR_EXECUTABLE_UNAVAILABLE"
    return "GIT_COMMAND_FAILED"

def isolated(image, name, workdir, entrypoint, args, command=docker, uid=65534):
    if type(uid) is not int or uid not in (65534, 1000):
        raise ValueError("Only fixed non-root probe identities are allowed")
    # Exact image identity; no writable root, host mount, socket or network.
    # Explicit entrypoint prevents upstream entrypoint/startup scripts.
    return command("run", "--rm", "--name", name, "--label",
        "ollama-benchmark.image-probe="+name, "--pull=never",
        "--platform=linux/amd64", "--network=none", "--read-only",
        "--tmpfs", "/tmp:rw,noexec,nosuid,nodev,size=64m,mode=1777",
        f"--user={uid}:{uid}", "--cap-drop=ALL", "--security-opt=no-new-privileges",
        "--memory=256m", "--memory-swap=256m", "--cpus=1", "--pids-limit=32",
        "--log-driver=none", "--workdir", workdir, "--env", "HOME=/tmp",
        "--entrypoint", entrypoint, image, *args, timeout=30)

def release_probe_container(name, command):
    """Confirm exact absence, including a concurrent Docker --rm."""
    filters=("ps","-aq","--no-trunc","--filter","name=^/"+name+"$")
    def lookup():
        listing=command(*filters)
        if listing.returncode:
            raise RuntimeError("Cannot establish probe container cleanup")
        found=listing.stdout.strip()
        if found and not re.fullmatch(r"[a-f0-9]{64}",found):
            raise RuntimeError("Invalid exact probe container ID")
        return found
    ident=lookup()
    if not ident:
        return
    inspected=command("inspect","--format","{{json .}}",ident)
    if inspected.returncode:
        if not lookup():
            return  # --rm completed between listing and inspect
        raise RuntimeError("Cannot establish probe container ownership")
    data=json.loads(inspected.stdout)
    labels=data.get("Config",{}).get("Labels") or {}
    if (data.get("Id")!=ident or data.get("Name")!="/"+name
            or labels.get("ollama-benchmark.image-probe")!=name):
        raise RuntimeError("Refusing removal of an unverified probe container")
    removal=command("rm","-f",ident)
    # Docker can auto-remove it concurrently; a failed rm is not itself
    # evidence that it survived. Never accept an uncertain final listing.
    for _ in range(5):
        if not lookup():
            return
        time.sleep(0.2)
    raise RuntimeError("Probe container cleanup failed" if removal.returncode
                       else "Probe container still present")

def copied_git_probe(row, image, denied, deadline, name, command, disk_free):
    """Prepare an isolated metadata-only view of an inaccessible Git directory.

    No RUN instruction or root container process. The copy is preparation
    evidence only: it is never admitted as an evaluator or used for scoring.
    """
    paths=sorted(set(denied))
    if len(paths)!=1 or not safe_directory(paths[0]):
        return {"status":"GIT_COPY_PATH_UNCONFIRMED"}
    path=paths[0]
    ref=valid_pin(row)
    if image.get("Config",{}).get("OnBuild"):
        return {"status":"GIT_COPY_ONBUILD_UNSUPPORTED"}
    if deadline-time.monotonic()<180 or disk_free()<RESERVE_DISK+MAX_IMAGE_BYTES:
        return {"status":"GIT_COPY_RESOURCE_DEFERRED"}
    target="/opt/benchmark-git-probe"
    tag="ollama-swe-image-probe:"+uuid.uuid4().hex
    if inspect(tag,command) is not None:
        raise RuntimeError("Refusing preexisting metadata probe image")
    result={"status":"GIT_COPY_PREPARATION_FAILED","source_path":path}
    try:
        with tempfile.TemporaryDirectory(prefix="swe-git-copy-") as directory:
            # All interpolated fields are validated immutable registry pins
            # or bounded repository paths. No project files in build context.
            (Path(directory)/"Dockerfile").write_text(
                f"FROM {ref} AS upstream\n"
                "FROM upstream\n"
                f"WORKDIR {target}\n"
                f"COPY --from=upstream --chown=65534:65534 --chmod=0700 {path}/.git/ {target}/.git/\n"
                "USER 65534:65534\n",encoding="utf-8")
            build=command("build","--network=none","--pull=false",
                          "--platform=linux/amd64","--no-cache","-t",tag,directory,
                          timeout=min(600,max(1,deadline-time.monotonic()-90)))
            if build.returncode:
                return result
        derived=inspect(tag,command)
        if (derived is None or derived.get("Os")!="linux" or derived.get("Architecture")!="amd64"
                or derived.get("Config",{}).get("Volumes")
                or type(derived.get("Size")) is not int or not 0<derived["Size"]<=2*MAX_IMAGE_BYTES):
            return dict(result,status="GIT_COPY_IMAGE_CONTRACT")
        if disk_free()<RESERVE_DISK:
            return dict(result,status="GIT_COPY_RESOURCE_DEFERRED")
        # Inherited PATH or repository configuration may also be private.
        # Explicit binaries and Git directory avoid dependence on the original
        # checkout layout; record only bounded diagnostic categories.
        attempts=[]
        for executable in ("git","/usr/bin/git","/usr/local/bin/git"):
            if deadline-time.monotonic()<90:
                break
            git=isolated(derived["Id"],name,"/",executable,
                ["-c","safe.directory="+target,"-c","core.hooksPath=/dev/null",
                 "--git-dir="+target+"/.git","--work-tree="+target,
                 "rev-parse","--show-toplevel","HEAD^{commit}"],command)
            observed=git_observation(target,git.stdout) if git.returncode==0 else None
            attempts.append({"executable":executable,"status":"EXACT_ROOT" if observed else git_failure(git),
                             "commit":observed,"returncode":git.returncode})
            if observed==row["base_commit"]:
                return dict(result,status="BASE_GIT_COPY_CONFIRMED_RECIPE_REQUIRED",
                            observed_base_commit=observed,metadata_probe_image_id=derived["Id"],
                            git_attempts=attempts)
            if observed is not None:
                return dict(result,status="GIT_COPY_BASE_MISMATCH",
                            observed_base_commit=observed,git_attempts=attempts)
        # Fixed metadata readability checks; do not print file contents,
        # execute repository programs, or attempt a root fallback.
        check=isolated(derived["Id"],name,"/","/bin/sh",["-c",
            "test -d /opt/benchmark-git-probe/.git && "
            "test -r /opt/benchmark-git-probe/.git/HEAD && "
            "test -x /opt/benchmark-git-probe/.git && "
            "test -d /opt/benchmark-git-probe/.git/objects"],command)
        return dict(result,status="GIT_COPY_BASE_UNCONFIRMED",observed_base_commit=None,
                    git_attempts=attempts,metadata_readable=check.returncode==0)
    finally:
        release_probe_container(name,command)
        if inspect(tag,command) is not None:
            if command("image","rm",tag,timeout=60).returncode or inspect(tag,command) is not None:
                raise RuntimeError("Exact metadata probe image could not be released")

def probe(row, deadline, command=docker, disk_free=lambda: shutil.disk_usage("/").free):
    result = {k: row[k] for k in ("suite", "id", "repo", "base_commit", "pinned_reference")}
    result.update(status="IMAGE_PREPARATION_DEFERRED", controls_verified=False,
                  runtime_ready=False)
    ref = valid_pin(row)
    if disk_free() < RESERVE_DISK + MAX_IMAGE_BYTES:
        result["status"] = "DISK_PREPARATION_DEFERRED"
        return result
    if deadline-time.monotonic() < 120:
        return result
    existing = inspect(ref, command)
    # Explicit CI-only caller; preserve already present references. Only
    # remove the exact pinned reference acquired during this invocation.
    acquired = existing is None
    name = "ollama-swe-image-probe-" + uuid.uuid4().hex
    try:
        if acquired:
            pull = command("pull", "--platform=linux/amd64", ref,
                           timeout=min(900, max(1, deadline-time.monotonic()-60)))
            if pull.returncode:
                result["status"] = "IMAGE_PULL_FAILED"
                return result
        image = inspect(ref, command)
        if image is None:
            result["status"] = "IMAGE_INSPECTION_FAILED"
            return result
        result.update(local_image_id=image["Id"], image_bytes=image.get("Size"),
                      platform=f'{image.get("Os")}/{image.get("Architecture")}')
        if canonical_ref(ref) not in {canonical_ref(x) for x in image.get("RepoDigests") or []}:
            result["status"] = "IMAGE_DIGEST_UNCONFIRMED"
            return result
        if (image.get("Os")!="linux" or image.get("Architecture")!="amd64"
                or type(image.get("Size")) is not int or not 0<image["Size"]<=MAX_IMAGE_BYTES
                or image.get("Config", {}).get("Volumes")):
            result["status"] = "IMAGE_OUTSIDE_SANDBOX_CONTRACT"
            return result
        if disk_free() < RESERVE_DISK:
            result["status"] = "DISK_RESERVE_REACHED"
            return result
        workdir=image.get("Config", {}).get("WorkingDir")
        candidates=repository_candidates(row,workdir)
        result["workdir"]=workdir
        result["repository_probes"]=[]
        # Official JS/TS images may contain checkouts owned by uid 1000.
        # This is a read-only preparation probe, NOT a change to the
        # evaluator uid or an authorization to run repository code.
        attempts = [(p, 65534) for p in candidates]
        if row["suite"] in ("swe-polybench-javascript", "swe-polybench-typescript"):
            preferred = [p for p in candidates if p in (workdir, "/testbed", "/home/"+row["repo"].split("/")[1])]
            attempts = [(p, uid) for p in preferred for uid in (65534, 1000)] + [
                (p, 65534) for p in candidates if p not in preferred]
        for path, uid in attempts:
            if deadline-time.monotonic()<90:
                return result
            # Start from /, not a possibly absent workdir. Never accept a
            # parent repository or another commit as the requested checkout.
            git=isolated(image["Id"],name,"/","git",
                ["-c","safe.directory="+path,"-C",path,"rev-parse","--show-toplevel","HEAD"],command,uid=uid)
            observed=git_observation(path,git.stdout) if git.returncode==0 else None
            result["repository_probes"].append({"path":path,"uid":uid,"status":
                "EXACT_ROOT" if observed else git_failure(git),
                "commit":observed})
            if observed is None:
                continue
            result["observed_base_commit"]=observed
            result["repository_path"]=path
            if observed!=row["base_commit"]:
                continue
            result["checkout_probe_uid"]=uid
            result["evaluator_uid_readable"]=uid==65534
            tools=isolated(image["Id"],name,path,"/bin/sh",["-c",TOOL_PROBE],command,uid=uid)
            allowed={"git","python3","python","mvn","gradle","node","npm","yarn","pnpm"}
            found=tools.stdout.splitlines()
            if tools.returncode or not set(found)<=allowed:
                result["status"]="BASE_MATCH_TOOLCHAIN_UNVERIFIED"
                return result
            result["tools"]=sorted(set(found))
            result["status"]="BASE_COMMIT_CONFIRMED_RECIPE_REQUIRED"
            return result
        denied=[p["path"] for p in result["repository_probes"] if p["status"]=="GIT_ACCESS_DENIED"]
        if denied:
            copy=copied_git_probe(row,image,denied,deadline,name,command,disk_free)
            result["metadata_copy_probe"]=copy
            if copy["status"]=="BASE_GIT_COPY_CONFIRMED_RECIPE_REQUIRED":
                result.update(status=copy["status"],observed_base_commit=copy["observed_base_commit"],
                              repository_path=copy["source_path"],evaluator_uid_readable=False)
                return result
        result["status"]="BASE_COMMIT_UNCONFIRMED"
        return result
    except subprocess.TimeoutExpired:
        result["status"]="IMAGE_PREPARATION_TIMEOUT"
        return result
    finally:
        # The probe uses a unique exact name. A failed client may leave a
        # daemon-side container, so verify and clean only this name.
        release_probe_container(name,command)
        if acquired and inspect(ref,command) is not None:
            removed=command("image","rm",ref,timeout=60)
            if removed.returncode:
                raise RuntimeError("Exact acquired image reference could not be released")

def main():
    from prepare import write_json
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--inventory",type=Path,required=True)
    p.add_argument("--suite",required=True,choices=swe_catalog.SUITES)
    p.add_argument("--output",type=Path,required=True)
    p.add_argument("--minutes",type=int,default=100)
    p.add_argument("--limit",type=int,default=15)
    args=p.parse_args()
    # This command intentionally cannot delete any image on the user's
    # workstation. It is a separate preparation-only CI workflow.
    import os
    if os.environ.get("GITHUB_ACTIONS")!="true" or os.environ.get("RUNNER_ENVIRONMENT")!="github-hosted":
        p.error("Use only the disposable GitHub-hosted preparation runner")
    if args.inventory.resolve()==args.output.resolve() or not 1<=args.minutes<=120 or not 1<=args.limit<=15:
        p.error("Invalid output or bounded image budget")
    data,sha=swe_plan.read_bound(args.inventory,"UPSTREAM_IMAGE_INVENTORY_NOT_VERIFIED")
    deadline=time.monotonic()+args.minutes*60
    rows=[r for r in data["tasks"] if r["suite"]==args.suite]
    if len(rows)!=15 or len({r["id"] for r in rows})!=15:
        raise ValueError("Incomplete or duplicate image cohort")
    results=[]
    for row in rows[:args.limit]:
        value=probe(row,deadline)
        results.append(value)
        report={"schema":1,"status":"IMAGE_PREPARATION_NOT_CONTROLS","inventory_sha256":sha,
                "suite":args.suite,"tasks":results,"counts":dict(Counter(x["status"] for x in results))}
        report["sha256"]=swe_catalog.digest(report)
        write_json(args.output,report)
        print(value["id"],value["status"],flush=True)
    print(json.dumps({"suite":args.suite,"counts":report["counts"],"total":len(results)},sort_keys=True))

if __name__=="__main__":
    main()
