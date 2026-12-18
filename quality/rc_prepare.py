"""Prepare the operational subset from pinned upstream inputs, never run model code."""
import argparse
import json
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import urllib.request

import exercise
import prepare
import rc_preflight
import run

HERE=Path(__file__).resolve().parent
PINS={
    "aider":("https://github.com/Aider-AI/polyglot-benchmark.git",prepare.AIDER_REVISION),
    **{name:("https://github.com/exercism/"+name+".git",rev) for name,rev in exercise.REVISIONS.items()},
    "groovy":("https://github.com/exercism/groovy.git",exercise.GROOVY_REVISION),
}
BUILDS={
    "ollama-quality-evalplus:0.3.1":"evalplus",
    "ollama-quality-java:25":"java",
    "ollama-quality-typescript:24":"typescript",
    "ollama-quality-exercise-node:24":"exercise-node",
    "ollama-quality-groovy:4.0.24":"groovy",
    "ollama-quality-gradle:9.1.0":"gradle",
}
def refuse_link(path):
    if path.exists() or path.is_symlink():
        attrs=getattr(path.lstat(),"st_file_attributes",0)
        if path.is_symlink() or attrs & getattr(stat,"FILE_ATTRIBUTE_REPARSE_POINT",1024):
            raise RuntimeError("Linked preparation path refused: "+path.name)
def command(*args,timeout=1200):
    subprocess.run([str(x) for x in args],check=True,timeout=timeout)
def disk_guard(data):
    if shutil.disk_usage(data).free<15*1024**3:
        raise RuntimeError("Preparation requires 15 GiB host disk reserve; check Docker Desktop virtual disk separately")
def engine():
    value=run.docker("info","--format","{{.ID}}|{{.OSType}}")
    if not re.fullmatch(r"[A-Za-z0-9:_-]{6,128}\|linux",value):
        raise RuntimeError("Linux Docker engine required")
    return value
def image_present(ref):
    # Distinguish absent from inaccessible Docker: list is successful or fails.
    return bool(run.docker("image","ls","--all","--no-trunc","--quiet",ref))
def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--data",type=Path,required=True)
    data=p.parse_args().data.resolve()
    data.mkdir(parents=True,exist_ok=True)
    initial_engine=engine()
    def guard():
        disk_guard(data)
        if engine()!=initial_engine:
            raise RuntimeError("Docker engine changed during preparation")
    guard()
    bundle=data/"tasks.json"
    refuse_link(bundle)
    if not bundle.exists():
        for name,(url,rev) in PINS.items():
            guard()
            dest=data/name
            refuse_link(dest)
            if not dest.exists():
                command("git","init","--quiet",dest)
                command("git","-C",dest,"remote","add","origin",url)
            if not dest.is_dir() or prepare.git_text(dest,"remote","get-url","origin").strip()!=url:
                raise RuntimeError("Unexpected existing checkout: "+name)
            found=subprocess.run(["git","-C",str(dest),"cat-file","-e",rev+"^{commit}"],capture_output=True,timeout=30)
            if found.returncode:
                command("git","-C",dest,"fetch","--depth=1","--no-tags","origin",rev,timeout=600)
        guard()
        command(sys.executable,HERE/"prepare.py","--expanded","--aider-checkout",data/"aider",
                "--multipl-e-revision","28441b6024e71d4a1c1c0f6bf171c935cd5a43f2",
                "--exercism-java",data/"java","--exercism-javascript",data/"javascript",
                "--exercism-typescript",data/"typescript","--godot",
                "--exercism-groovy",data/"groovy","--gradle-testkit","--output",bundle)
    value=run.load_bundle(bundle)
    if value.get("cohort_profile")!="expanded-v5":
        raise RuntimeError("Existing bundle is not the required expanded-v5 profile; preserve it and inspect")
    for ref,recipe in BUILDS.items():
        guard()
        if not image_present(ref):
            command("docker","build","-f",HERE/("Dockerfile."+recipe),"-t",ref,HERE)
    guard()
    if not image_present("node:24-bookworm-slim"):
        command("docker","pull","node:24-bookworm-slim")
    guard()
    if not image_present("ollama-quality-godot:4.7.2"):
        req=urllib.request.Request("https://api.github.com/repos/godotengine/godot-builds/releases/tags/4.7.2-stable",
                                   headers={"User-Agent":"ollama-benchmark/3.8"})
        with urllib.request.urlopen(req,timeout=30) as response:
            raw=response.read(2*1024*1024+1)
        if len(raw)>2*1024*1024:
            raise RuntimeError("Godot release metadata too large")
        release=json.loads(raw)
        assets=[a for a in release["assets"] if a["name"]=="Godot_v4.7.2-stable_linux.x86_64.zip"]
        if len(assets)!=1 or not re.fullmatch(r"sha256:[a-f0-9]{64}",assets[0].get("digest") or ""):
            raise RuntimeError("Godot exact release asset digest unavailable")
        command("docker","build","--build-arg","GODOT_SHA256="+assets[0]["digest"][7:],
                "-f",HERE/"Dockerfile.godot","-t","ollama-quality-godot:4.7.2",HERE)
    guard()
    print(json.dumps(rc_preflight.preflight(bundle),sort_keys=True))

if __name__=="__main__":
    main()
