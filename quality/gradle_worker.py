"""Execute a trusted Gradle TestKit fixture in a disposable offline container."""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile

def safe(root, value):
    if (not isinstance(value,str) or not re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*",value)
            or any(p in (".","..") for p in value.split("/"))):
        raise ValueError("Unsafe path.")
    path=root/value
    if not path.resolve().is_relative_to(root.resolve()):
        raise ValueError("Unsafe symlink.")
    return path

def evaluate(payload):
    task, code=payload["task"],payload["solution"]
    with tempfile.TemporaryDirectory(dir="/tmp") as folder:
        root=Path(folder)
        project=root/"project"
        project.mkdir()
        kit=root/"testkit"
        kit.mkdir()
        suffix=".kts" if task["dsl"]=="kotlin" else ""
        (project/("settings.gradle"+suffix)).write_text('rootProject.name = "benchmark"\n',encoding="utf-8")
        (project/("build.gradle"+suffix)).write_text(code,encoding="utf-8")
        # This property file is trusted; prevent downloads and cap workers.
        (project/"gradle.properties").write_text("org.gradle.java.installations.auto-download=false\norg.gradle.vfs.watch=false\norg.gradle.workers.max=1\n",encoding="utf-8")
        for step in task["steps"]:
            for name, content in step.get("write",{}).items():
                path=safe(project,name)
                path.parent.mkdir(parents=True,exist_ok=True)
                path.write_text(content,encoding="utf-8")
            for name in step.get("remove",[]):
                safe(project,name).unlink()
            for name in ("trusted-result.txt","trusted-output.txt"):
                (kit/name).unlink(missing_ok=True)
            proc=subprocess.run(["java","-Xmx192m","-XX:ActiveProcessorCount=1","-Dorg.gradle.native=false",
                                 "-cp","/opt/quality:/opt/gradle/lib/*:/opt/gradle/lib/plugins/*","TestKitHarness",
                                 str(project),str(kit),str(step.get("expected_failure",False)).lower(),*step["args"]],
                                stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=180,check=False)
            if proc.returncode==10:
                return "FAIL"
            if proc.returncode:
                raise RuntimeError("TestKit harness failed.")
            outcomes=dict(line.split("\t",1) for line in (kit/"trusted-result.txt").read_text().splitlines())
            output=(kit/"trusted-output.txt").read_text(errors="replace")
            if any(outcomes.get(k)!=v for k,v in step.get("outcomes",{}).items()):
                return "FAIL"
            if any(value not in output for value in step.get("output",[])) or any(value in output for value in step.get("not_output",[])):
                return "FAIL"
            for name,value in step.get("files",{}).items():
                path=safe(project,name)
                if not path.is_file() or path.stat().st_size>1024*1024 or path.read_text()!=value:
                    return "FAIL"
            if any(safe(project,p).exists() for p in step.get("absent",[])):
                return "FAIL"
            for name,entries in step.get("archives",{}).items():
                path=safe(project,name)
                if not path.is_file() or path.stat().st_size>1024*1024:
                    return "FAIL"
                with zipfile.ZipFile(path) as archive:
                    files=[i for i in archive.infolist() if not i.is_dir()]
                    if len(files)!=len(entries) or {i.filename for i in files}!=set(entries):
                        return "FAIL"
                    if any(i.file_size>1024*1024 or archive.read(i).decode()!=entries[i.filename] for i in files):
                        return "FAIL"
        return "PASS"

try:
    result={"status":evaluate(json.load(sys.stdin))}
except subprocess.TimeoutExpired:
    result={"status":"EVAL_TIMEOUT"}
except (OSError, ValueError, zipfile.BadZipFile):
    result={"status":"FAIL"}
except Exception as exc:
    result={"status":"HARNESS_ERROR","reason":type(exc).__name__}
print(json.dumps(result),flush=True)
