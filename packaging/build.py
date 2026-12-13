"""Produce a deterministic single-file PowerShell distribution from tracked sources."""
import argparse
import base64
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import zipfile

ROOT=Path(__file__).resolve().parents[1]
TOP={"Start-Ollama-V38RC.ps1","Invoke-Ollama-PrivateQueue.ps1",
     "Invoke-Ollama-PrivatePilot.ps1","LICENSE","README.md"}
REQUIRED={"Start-Ollama-V38RC.ps1","Invoke-Ollama-PrivateQueue.ps1",
          "Invoke-Ollama-PrivatePilot.ps1","adaptive/OwnedServer.ps1",
          "adaptive/OwnedServerChild.ps1","adaptive/OwnedJob.cs",
          "quality/run.py","quality/prepare.py","quality/rc_preflight.py",
          "adaptive/benchmark-policy.json","adaptive/Identity.ps1","adaptive/ReportFormatting.ps1",
          "quality/benchmark_policy.py","quality/evaluator-sources.json",
          "quality/rc_prepare.py","tests/Adaptive.RealOllama.Tests.ps1"}
MAX_FILE=16*1024*1024
MAX_TOTAL=64*1024*1024
def sha(data):
    return hashlib.sha256(data).hexdigest()
def allowed(name):
    return (name in TOP or name.startswith(("adaptive/","quality/"))
            or name in ("docs/V3.8-RC-RUNBOOK.md","tests/Adaptive.RealOllama.Tests.ps1")) and not name.startswith("quality/tests/")
def archive(root):
    subprocess.run(["git","-C",str(root),"diff","--quiet","HEAD","--"],check=True,timeout=30)
    commit=subprocess.check_output(["git","-C",str(root),"rev-parse","HEAD"],timeout=30).decode("ascii").strip()
    if not re.fullmatch(r"[a-f0-9]{40}",commit):
        raise ValueError("Expected exact committed source identity")
    tracked=subprocess.check_output(["git","-C",str(root),"ls-files","-z"],timeout=30).decode("utf-8").split("\0")
    files={}
    for name in sorted(n for n in tracked if allowed(n)):
        if (not re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*",name)
                or any(x in (".","..") for x in name.split("/"))
                or name.lower() in {n.lower() for n in files}):
            raise ValueError("Invalid package path: "+name)
        path=root/name
        if path.is_symlink() or not path.is_file() or path.stat().st_size>MAX_FILE:
            raise ValueError("Invalid package source: "+name)
        files[name]=path.read_bytes()
    if not REQUIRED<=files.keys() or len(files)>512 or sum(map(len,files.values()))>MAX_TOTAL:
        raise ValueError("Incomplete or oversized runtime")
    manifest={"schema":1,"version":"3.8","source_commit":commit,"files":[{"path":n,"size":len(data),"sha256":sha(data)}
              for n,data in files.items()]}
    files["runtime-manifest.json"]=json.dumps(manifest,sort_keys=True,separators=(",",":")).encode("ascii")
    out=io.BytesIO()
    with zipfile.ZipFile(out,"w",compression=zipfile.ZIP_DEFLATED,compresslevel=9) as z:
        for name,data in sorted(files.items()):
            info=zipfile.ZipInfo(name,date_time=(1980,1,1,0,0,0))
            info.create_system=3
            info.external_attr=0o100644<<16
            z.writestr(info,data,compress_type=zipfile.ZIP_DEFLATED,compresslevel=9)
    return out.getvalue()
def build(root,output):
    content=archive(root)
    template=(root/"packaging/bootstrap.ps1").read_text(encoding="utf-8")
    for marker in ("__BUNDLE_SHA256__","__BUNDLE_BASE64__"):
        if template.count(marker)!=1:
            raise ValueError("Invalid bootstrap template")
    encoded=base64.b64encode(content).decode("ascii")
    wrapped="\n".join(encoded[i:i+120] for i in range(0,len(encoded),120))
    result=template.replace("__BUNDLE_SHA256__",sha(content)).replace("__BUNDLE_BASE64__",wrapped).encode("utf-8")
    output.mkdir(parents=True,exist_ok=True)
    path=output/"Ollama-Benchmark-V3.8.ps1"
    with path.open("xb") as fp:
        fp.write(result)
    with (output/"SHA256SUMS.txt").open("x",encoding="ascii",newline="\n") as fp:
        fp.write(sha(result)+"  "+path.name+"\n")
    print(path,sha(result))
if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--output",type=Path,required=True)
    build(ROOT,p.parse_args().output)
