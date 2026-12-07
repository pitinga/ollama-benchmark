"""Image-local, offline SWE recipe runner. Invoke only inside the existing sandbox."""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys
import time

import swe_results

RECIPE = Path("/opt/quality/recipe.json")
MAX_REPORTS = 128
DAYJS_DEPENDENCIES=Path("/opt/quality-node-modules")
DAYJS_TIMEZONES=("Pacific/Auckland","Europe/London","America/Whitehorse","UTC")
DAYJS_REPORTS=tuple(".quality-jest-tz"+str(i)+".json" for i in range(len(DAYJS_TIMEZONES)))+(".quality-jest-full.json",)
DAYJS_ARGV=("node","/opt/quality-node-modules/jest/bin/jest.js","--runInBand",
            "--json","--coverage=false","--no-cache","--verbose")

class RecipeFailure(ValueError):
    def __init__(self, message, code):
        super().__init__(message)
        self.code = code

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
            or not required<=set(recipe) or set(recipe)-required-{"layout"}):
        raise ValueError("Invalid reviewed recipe")
    argv = recipe["argv"]
    if (not isinstance(argv, list) or not 1 <= len(argv) <= 100
            or not all(isinstance(x, str) and x and "\x00" not in x and len(x) <= 4096 for x in argv)
            or argv[0] not in ("mvn", "gradle", "python", "python3", "node", "npm", "npx", "./gradlew")):
        raise ValueError("Invalid reviewed command")
    layout=recipe.get("layout")
    if layout is not None:
        if (layout!="dayjs" or recipe["report_format"]!="jest-leaf"
                or argv!=list(DAYJS_ARGV) or recipe["report_globs"]!=list(DAYJS_REPORTS)):
            raise ValueError("Invalid fixed Day.js recipe")
    elif recipe["report_format"] not in ("junit","jest"):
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

def dayjs_phases(root, env):
    # Dependencies are copied into the read-only image during trusted
    # preparation. Never download dependencies or copy a large tree to tmpfs.
    link=root/"node_modules"
    if (link.exists() or link.is_symlink() or not DAYJS_DEPENDENCIES.is_dir()
            or not (DAYJS_DEPENDENCIES/"jest/bin/jest.js").is_file()):
        raise RecipeFailure("Day.js dependency layout unavailable",23)
    link.symlink_to(DAYJS_DEPENDENCIES,target_is_directory=True)
    deadline=time.monotonic()+480
    codes=[]
    for i,zone in enumerate(DAYJS_TIMEZONES+("UTC",)):
        argv=list(DAYJS_ARGV)+["--outputFile="+DAYJS_REPORTS[i]]
        if i<len(DAYJS_TIMEZONES):
            argv.append("test/timezone.test")
        remaining=deadline-time.monotonic()
        if remaining<=0:
            raise RecipeFailure("Reviewed command timed out",22)
        process=subprocess.run(argv,cwd=root,env=dict(env,TZ=zone),
                               stdout=sys.stderr,stderr=sys.stderr,timeout=remaining,check=False)
        if process.returncode not in (0,1):
            raise RecipeFailure("Test command failed outside expected exit contract",26)
        codes.append(process.returncode)
        # Upstream npm test chains timezone phases with &&. Do not score a
        # partial run if an earlier phase failed to reach the full suite.
        if i<len(DAYJS_TIMEZONES) and process.returncode:
            raise RecipeFailure("Upstream timezone prerequisite failed",26)
    return max(codes)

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
            exit_code=dayjs_phases(root,env)
        else:
            result=subprocess.run(recipe["argv"],cwd=root,env=env,
                                  stdout=sys.stderr,stderr=sys.stderr,timeout=480,check=False)
            exit_code=result.returncode
    except subprocess.TimeoutExpired as exc:
        raise RecipeFailure("Reviewed command timed out", 22) from exc
    except OSError as exc:
        raise RecipeFailure("Reviewed command unavailable", 23) from exc
    reports = find_reports(root, recipe["report_globs"])
    if not reports:
        raise RecipeFailure("Command produced no test reports", 24)
    if recipe.get("layout")=="dayjs" and {p.name for p in reports}!=set(DAYJS_REPORTS):
        raise RecipeFailure("A reviewed Day.js phase report is missing",24)
    try:
        rows=swe_results.merge(reports,recipe["report_format"],root,
                               allow_identical_repeats=recipe.get("layout")=="dayjs")
    except (ValueError, OSError, TypeError, KeyError, SyntaxError) as exc:
        raise RecipeFailure("Malformed test reports", 25) from exc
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
