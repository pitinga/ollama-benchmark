"""Trusted exercise worker; only inside an isolated Linux container."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET


def safe_path(root, name):
    if (not isinstance(name,str) or not re.fullmatch(r"[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*",name)
            or any(p in (".","..") for p in name.split("/"))):
        raise ValueError("Unsafe exercise path.")
    return root/name


def command(args, root):
    return subprocess.run(args, cwd=root, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                          timeout=60, check=False).returncode


def java(root, sources):
    junit=Path("/usr/share/java/junit-platform-console-standalone.jar")
    assertj=Path("/usr/share/java/assertj-core.jar")
    if not junit.is_file() or not assertj.is_file():
        raise RuntimeError("Trusted Java dependencies unavailable.")
    cp=str(junit)+":"+str(assertj)
    classes=root/"classes"
    classes.mkdir()
    if command(["javac","-J-Xmx256m","-proc:none","-cp",cp,"-d",str(classes),*sources],root):
        return "FAIL"
    reports=root/"reports"
    result=command(["java","-ea","-Xmx256m","-jar",str(junit),"--class-path",str(classes)+":"+str(assertj),
                    "--scan-class-path","--fail-if-no-tests","--reports-dir",str(reports)],root)
    if result:
        return "FAIL"
    counts=[ET.parse(p).getroot() for p in reports.glob("TEST-*.xml")]
    tests=sum(int(x.get("tests","0")) for x in counts)
    skipped=sum(int(x.get("skipped","0")) for x in counts)
    failures=sum(int(x.get("failures","0"))+int(x.get("errors","0")) for x in counts)
    return "PASS" if tests>0 and not skipped and not failures else "FAIL"


def groovy(root, sources):
    deps=Path("/opt/quality/lib")
    if not list(deps.glob("spock-core-*.jar")) or not list(deps.glob("groovy-*.jar")):
        raise RuntimeError("Trusted Groovy dependencies unavailable.")
    cp=str(deps)+"/*"
    classes=root/"classes"
    classes.mkdir()
    if command(["java","-Xmx256m","-cp",cp,"org.codehaus.groovy.tools.FileSystemCompiler",
                "-d",str(classes),*sources],root):
        return "FAIL"
    reports=root/"reports"
    if command(["java","-ea","-Xmx256m","-cp",str(classes)+":"+cp,
                "org.junit.platform.console.ConsoleLauncher","execute",
                "--scan-class-path="+str(classes),"--include-classname=.*(Spec|Test)",
                "--fail-if-no-tests","--reports-dir",str(reports)],root):
        return "FAIL"
    counts=[ET.parse(p).getroot() for p in reports.glob("TEST-*.xml")]
    tests=sum(int(x.get("tests","0")) for x in counts)
    failures=sum(int(x.get("failures","0"))+int(x.get("errors","0"))+int(x.get("skipped","0")) for x in counts)
    return "PASS" if tests>0 and not failures else "FAIL"


def node(root, sources, lang):
    deps=Path("/opt/quality/node_modules")
    if not (deps/"jest/bin/jest.js").is_file():
        raise RuntimeError("Trusted Node evaluator dependencies unavailable.")
    (root/"node_modules").symlink_to(deps, target_is_directory=True)
    build=root/"compiled"
    args=["node",str(deps/"typescript/bin/tsc"),"--target","ES2022","--module","commonjs","--moduleResolution","node",
          "--skipLibCheck","--noEmitOnError","--outDir",str(build),"--types","jest,node"]
    if lang=="typescript":
        args+=["--strict","--esModuleInterop"]
    else:
        args+=["--allowJs"]
    if command(args+sources,root):
        return "FAIL"
    report=root/"jest-result.json"
    config=json.dumps({"rootDir":str(build),"testEnvironment":"node","transform":{},
                       "testMatch":["**/*.spec.js","**/*.test.js"]})
    if command(["node",str(deps/"jest/bin/jest.js"),"--runInBand","--no-cache","--config",config,
                "--json","--outputFile",str(report)],root):
        return "FAIL"
    data=json.loads(report.read_text())
    return "PASS" if (data.get("success") is True and data.get("numTotalTests",0)>0
                      and data.get("numPassedTests")==data.get("numTotalTests")
                      and not data.get("numPendingTests") and not data.get("numTodoTests")) else "FAIL"


def evaluate(payload):
    task, solution=payload["task"],payload["solution"]
    lang=task["language"]
    if lang not in ("java","javascript","typescript","groovy") or not isinstance(solution,str):
        raise ValueError("Unsupported exercise.")
    with tempfile.TemporaryDirectory(dir="/tmp") as folder:
        root=Path(folder)
        files=dict(task["test_files"])
        if task["solution_path"] in files:
            raise ValueError("Candidate and test path overlap.")
        files[task["solution_path"]]=solution
        for name,code in files.items():
            path=safe_path(root,name)
            path.parent.mkdir(parents=True,exist_ok=True)
            path.write_text(code,encoding="utf-8")
        sources=list(files)
        if lang=="java":
            return java(root,sources)
        if lang=="groovy":
            return groovy(root,sources)
        return node(root,sources,lang)


try:
    result={"status":evaluate(json.load(sys.stdin))}
except subprocess.TimeoutExpired:
    result={"status":"EVAL_TIMEOUT"}
except Exception as exc:
    result={"status":"HARNESS_ERROR","reason":type(exc).__name__}
print(json.dumps(result),flush=True)
