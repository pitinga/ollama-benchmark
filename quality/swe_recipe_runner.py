"""Image-local, offline SWE recipe runner. Invoke only inside the existing sandbox."""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys
import time
import threading
from types import SimpleNamespace

import swe_results

RECIPE = Path("/opt/quality/recipe.json")
MAX_REPORTS = 128
DAYJS_DEPENDENCIES=Path("/opt/quality-node-modules")
DAYJS_TIMEZONES=("Pacific/Auckland","Europe/London","America/Whitehorse","UTC")
DAYJS_PROFILES={"standard-four":DAYJS_TIMEZONES,
                "legacy-three":("Pacific/Auckland","Europe/London","UTC")}

def dayjs_reports(profile):
    if profile not in DAYJS_PROFILES:
        raise ValueError("Unknown reviewed timezone profile")
    return tuple(".quality-jest-tz"+str(i)+".json" for i in range(len(DAYJS_PROFILES[profile])))+(".quality-jest-full.json",)

DAYJS_REPORTS=dayjs_reports("standard-four")
DAYJS_ARGV=("node","node_modules/jest/bin/jest.js","--runInBand",
            "--json","--coverage=false","--no-cache","--verbose")

class RecipeFailure(ValueError):
    def __init__(self, message, code):
        super().__init__(message)
        self.code = code

# Diagnostic categories only: never return raw candidate command output.
MAX_DIAGNOSTIC_BYTES=64*1024
# Maven can insert SGR color codes even in otherwise plain error lines.
ANSI_SGR=re.compile(rb"\x1b\[[0-9;]{0,32}m")
DIAGNOSTIC_PATTERNS=(
    (46,rb"cannot find symbol|package [a-z0-9_.$]+ does not exist"),
    (47,rb"invalid target release|release version [0-9]+ not supported|source option [0-9]+ is no longer supported|target option [0-9]+ is no longer supported|inaccessibleobjectexception|illegalaccesserror"),
    (48,rb"protoc.{0,120}(?:permission denied|cannot execute|error=13)|cannot run program.{0,200}(?:protoc|exec).{0,100}permission denied"),
    (49,rb"tests are skipped|skipping execution of surefire|not executing tests"),
    (34,rb"unsupported class file major version|unsupportedclassversionerror|unsupported engine|requires node(?:\.js)? version|unsupported node"),
    (30,rb"permission denied|eacces|erofs|read.only file system"),
    (29,rb"cannot find module|module_not_found|could not resolve dependencies|could not find artifact|non.resolvable parent pom|cannot access .{0,200} in offline mode|plugin.{0,200}could not be resolved|modulenotfounderror|no module named"),
    (31,rb"validation error|unrecognized (?:cli )?(?:option|argument)|unknown option|configuration error|invalid configuration"),
    (33,rb"no tests found|no tests were executed|no tests matching|no tests to run!"),
    (32,rb"compilation failure|compilation error|failed to compile|syntaxerror|syntax error"),
)

# Additional fixed Maven diagnostics. Goal patterns are deliberately last:
# a more specific cause (symbol, dependency, permission, JVM) wins first.
MAVEN_DIAGNOSTIC_PATTERNS=(
    (59,rb"unable to create (?:new )?native thread|pthread_create failed|resource temporarily unavailable|cannot fork"),
    (58,rb"outofmemoryerror|java heap space|gc overhead limit exceeded|cannot allocate memory"),
    (60,rb"no space left on device|disk quota exceeded"),
    (61,rb"processing of -javaagent failed|error while instrumenting|agent library failed to init|\$jacocoaccess|illegalclassformatexception[^\r\n]{0,300}org\.jacoco"),
    (69,rb"could not create the java virtual machine|could not reserve enough space|error occurred during initialization of vm"),
    (71,rb"noclassdeffounderror|classnotfoundexception|could not find or load main class"),
    (57,rb"forked vm terminated|error occurred in starting fork|error in the forked process|surefirebooterforkexception|forked process.{0,120}(?:crashed|terminated)|error creating properties files for forking|error while executing forked tests|error creating archive file|unable to create classloader to find test suites"),
    # Killed is a process termination signature, not proof of OOM.
    (70,rb"(?m)^\s*killed[ \t]*\r?$"),
    (74,rb"unable to generate classpath|unable to locate surefire-booter in the list of plugin artifacts"),
    (75,rb'parameter "skipafterfailurecount" expects (?:junit|testng)'),
    (77,rb"(?:java\.lang\.)?(?:nosuchmethoderror|nosuchfielderror|abstractmethoderror)"),
    (76,rb"there are test failures\."),
    (68,rb"disablexmlreport\s*=\s*true"),
    (62,rb"failed to execute goal [^\r\n]{0,160}maven-surefire-plugin:"),
    (63,rb"failed to execute goal [^\r\n]{0,160}maven-compiler-plugin:"),
    (64,rb"failed to execute goal [^\r\n]{0,160}(?:license-maven-plugin|maven-license-plugin):"),
    (65,rb"failed to execute goal [^\r\n]{0,160}maven-checkstyle-plugin:"),
    (66,rb"failed to execute goal [^\r\n]{0,160}jacoco-maven-plugin:"),
    (73,rb"failed to execute goal [^\r\n]{0,160}maven-resources-plugin:"),
    (67,rb"failed to execute goal "),
)
SUCCESS_DIAGNOSTIC_CODES={49,68}

def diagnostic_code(raw,patterns=DIAGNOSTIC_PATTERNS):
    lower=ANSI_SGR.sub(b"",raw[-MAX_DIAGNOSTIC_BYTES:]).lower()
    return next((code for code,pattern in patterns
                 if re.search(pattern,lower)),0)

def command_result(argv,cwd,env,timeout):
    """Drain a command pipe, retain only a bounded diagnostic tail, never log it."""
    patterns=DIAGNOSTIC_PATTERNS+MAVEN_DIAGNOSTIC_PATTERNS if argv[0]=="mvn" else DIAGNOSTIC_PATTERNS
    proc=subprocess.Popen(argv,cwd=cwd,env=env,stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    tail=bytearray()
    failures=[]
    categories=set()
    def drain():
        try:
            while True:
                chunk=proc.stdout.read(4096)
                if not chunk:
                    return
                tail.extend(chunk)
                # Scan while draining, not only the final Maven summary.
                # Keep bounded categories, never unbounded log content.
                lower=ANSI_SGR.sub(b"",bytes(tail[-(len(chunk)+1024):])).lower()
                for code,pattern in patterns:
                    if re.search(pattern,lower):
                        categories.add(code)
                if len(tail)>MAX_DIAGNOSTIC_BYTES:
                    del tail[:-MAX_DIAGNOSTIC_BYTES]
        except OSError:
            failures.append(True)
    reader=threading.Thread(target=drain,daemon=True)
    reader.start()
    try:
        proc.wait(timeout=timeout)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        reader.join(timeout=2)
        if not reader.is_alive():
            proc.stdout.close()
    if reader.is_alive() or failures:
        raise RecipeFailure("Reviewed command output did not close",37)
    last=diagnostic_code(bytes(tail),patterns)
    categories.add(last)
    diagnostic=next((code for code,_ in patterns
                     if code in categories and (proc.returncode or code in SUCCESS_DIAGNOSTIC_CODES)),0)
    return SimpleNamespace(returncode=proc.returncode,diagnostic=diagnostic)

def failure_code(result,default):
    code=getattr(result,"diagnostic",0)
    known={value for value,_ in DIAGNOSTIC_PATTERNS+MAVEN_DIAGNOSTIC_PATTERNS}
    return code if code in known and (result.returncode or code in SUCCESS_DIAGNOSTIC_CODES) else default

def no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate recipe key")
        result[key] = value
    return result

def validate(recipe):
    required={"schema","argv","report_format","report_globs","test_ids"}
    if (not isinstance(recipe,dict) or recipe.get("schema")!=1
            or not required<=set(recipe) or set(recipe)-required-{"layout","timezone_profile"}):
        raise ValueError("Invalid reviewed recipe")
    argv = recipe["argv"]
    if (not isinstance(argv, list) or not 1 <= len(argv) <= 100
            or not all(isinstance(x, str) and x and "\x00" not in x and len(x) <= 4096 for x in argv)
            or argv[0] not in ("mvn", "gradle", "python", "python3", "node", "npm", "npx", "./gradlew")):
        raise ValueError("Invalid reviewed command")
    layout=recipe.get("layout")
    profile=recipe.get("timezone_profile","standard-four")
    if not isinstance(profile,str) or ("timezone_profile" in recipe and layout!="dayjs"):
        raise ValueError("Invalid timezone profile")
    if layout is not None:
        if (layout!="dayjs" or recipe["report_format"]!="jest-leaf"
                or argv!=list(DAYJS_ARGV) or recipe["report_globs"]!=list(dayjs_reports(profile))):
            raise ValueError("Invalid fixed Day.js recipe")
    elif recipe["report_format"] not in ("junit","pytest-junit","jest"):
        raise ValueError("Unknown report format")
    globs = recipe["report_globs"]
    if (not isinstance(globs, list) or not 1 <= len(globs) <= 16
            or not all(isinstance(g, str) and len(g) <= 240 and
                       re.fullmatch(r"[A-Za-z0-9_.*/?-]+", g) and
                       not PurePosixPath(g).is_absolute() and
                       all(p not in (".", "..", ".git") for p in g.split("/"))
                       for g in globs)):
        raise ValueError("Invalid report paths")
    # Validate the complete ID mapping before running any tests.
    swe_results.normalize({}, recipe["test_ids"], 0)

def find_reports(root, patterns):
    found = set()
    for pattern in patterns:
        for path in root.glob(pattern):
            if not path.is_file():
                continue
            if path.resolve() != path or not path.is_relative_to(root):
                raise ValueError("Symlink or escaped test report")
            found.add(path)
            if len(found) > MAX_REPORTS:
                raise ValueError("Too many test reports")
    return sorted(found)

def dayjs_phases(root, env, profile="standard-four"):
    # Dependencies are copied into the read-only image during trusted
    # preparation. Never download dependencies or copy a large tree to tmpfs.
    link=root/"node_modules"
    if (link.exists() or link.is_symlink() or not DAYJS_DEPENDENCIES.is_dir()
            or not (DAYJS_DEPENDENCIES/"jest/bin/jest.js").is_file()):
        raise RecipeFailure("Day.js dependency layout unavailable",23)
    link.symlink_to(DAYJS_DEPENDENCIES,target_is_directory=True)
    deadline=time.monotonic()+480
    codes=[]
    zones=DAYJS_PROFILES[profile]
    reports=dayjs_reports(profile)
    for i,zone in enumerate(zones+("UTC",)):
        argv=list(DAYJS_ARGV)+["--rootDir="+str(root),
              "--cacheDirectory=/tmp/quality-jest-cache-"+str(i),
              "--outputFile="+reports[i]]
        if i<len(zones):
            argv.append("test/timezone.test")
        remaining=deadline-time.monotonic()
        if remaining<=0:
            raise RecipeFailure("Reviewed command timed out",22)
        process=command_result(argv,cwd=root,env=dict(env,TZ=zone,
                               NODE_PATH=str(DAYJS_DEPENDENCIES),BABEL_ENV="test",NODE_ENV="test"),
                               timeout=remaining)
        if process.returncode not in (0,1):
            raise RecipeFailure("Test command failed outside expected exit contract",failure_code(process,36))
        codes.append(process.returncode)
        # Upstream npm test chains timezone phases with &&. Do not score a
        # partial run if an earlier phase failed to reach the full suite.
        if i<len(zones) and process.returncode:
            raise RecipeFailure("Upstream timezone prerequisite failed",failure_code(process,35))
    return SimpleNamespace(returncode=max(codes),diagnostic=getattr(process,"diagnostic",0))

def execute(recipe, root):
    validate(recipe)
    root = root.resolve(strict=True)
    if find_reports(root, recipe["report_globs"]):
        raise RecipeFailure("Preexisting test reports; refusing stale evidence", 27)
    env = os.environ.copy()
    env.update({"CI": "true", "PIP_NO_INDEX": "1", "npm_config_offline": "true",
                "npm_config_audit": "false", "npm_config_fund": "false",
                "PYTHONDONTWRITEBYTECODE": "1"})
    try:
        if recipe.get("layout")=="dayjs":
            result=dayjs_phases(root,env,recipe.get("timezone_profile","standard-four"))
        else:
            argv=recipe["argv"]
            # Ask Maven for exception causes, not debug logs. Only fixed
            # diagnostic codes leave the bounded command output collector.
            if argv[0]=="mvn" and "-e" not in argv and "--errors" not in argv:
                argv=[argv[0],"-e",*argv[1:]]
            result=command_result(argv,cwd=root,env=env,timeout=480)
        exit_code=result.returncode
    except subprocess.TimeoutExpired as exc:
        raise RecipeFailure("Reviewed command timed out", 22) from exc
    except OSError as exc:
        raise RecipeFailure("Reviewed command unavailable", 23) from exc
    reports = find_reports(root, recipe["report_globs"])
    if not reports:
        default=24
        if recipe["argv"][0]=="mvn":
            default=55 if exit_code==0 else 70 if exit_code<0 else 56
        raise RecipeFailure("Command produced no test reports",failure_code(result,default))
    if recipe.get("layout")=="dayjs" and {p.name for p in reports}!=set(recipe["report_globs"]):
        raise RecipeFailure("A reviewed Day.js phase report is missing",failure_code(result,24))
    try:
        rows=swe_results.merge(reports,recipe["report_format"],root,
                               allow_identical_repeats=recipe.get("layout")=="dayjs")
    except swe_results.ReportContractError as exc:
        raise RecipeFailure("Invalid reviewed report contract",exc.code) from exc
    except (ValueError,OSError,TypeError,KeyError,SyntaxError) as exc:
        raise RecipeFailure("Malformed test reports",25) from exc
    try:
        normalized = swe_results.normalize(rows, recipe["test_ids"], exit_code)
    except ValueError as exc:
        raise RecipeFailure("Test reports or command exit inconsistent", 26) from exc
    return {"tests": normalized}

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        recipe = json.loads(swe_results.read_report(RECIPE), object_pairs_hook=no_duplicates)
        validate(recipe)
    except (ValueError, OSError, TypeError, KeyError):
        sys.exit(21)
    try:
        value = execute(recipe, args.root)
    except RecipeFailure as exc:
        sys.exit(exc.code)
    except (ValueError, OSError, TypeError, KeyError, SyntaxError):
        sys.exit(25)
    # Output lives outside the candidate repository in the worker's scratch.
    try:
        with args.output.open("x", encoding="utf-8") as stream:
            json.dump(value, stream, ensure_ascii=True, separators=(",", ":"))
    except OSError:
        sys.exit(28)

if __name__ == "__main__":
    main()
