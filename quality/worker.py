"""Trusted Python worker; launched ONLY inside a disposable Linux container."""
import contextlib
import importlib.metadata
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

def evaluate(payload):
    task, solution = payload["task"], payload["solution"]
    if task["suite"] in ("evalplus", "evalplus-mbpp"):
        from evalplus.eval import PASS, untrusted_check
        from evalplus.gen.util import trusted_exec
        from evalplus.config import DEFAULT_MIN_TIME_LIMIT, DEFAULT_GT_TIME_LIMIT_FACTOR
        if importlib.metadata.version("evalplus") != task["source"]["package"]:
            raise RuntimeError("EvalPlus package version does not match the dataset.")
        problem = task["problem"]
        dataset = "mbpp" if task["suite"] == "evalplus-mbpp" else "humaneval"
        output_not_none = False
        if dataset == "mbpp":
            from evalplus.data.mbpp import mbpp_deserialize_inputs
            from evalplus.eval._special_oracle import MBPP_OUTPUT_NOT_NONE_TASKS
            output_not_none = problem["entry_point"] in MBPP_OUTPUT_NOT_NONE_TASKS
        # Match EvalPlus v0.3.1 check_correctness for HumanEval+, without
        # importing its unrelated model providers or sharing a writable cache.
        checks = {}
        for cohort in ("base", "plus"):
            inputs = problem[cohort + "_input"]
            if dataset == "mbpp":
                inputs = mbpp_deserialize_inputs(problem["task_id"], inputs)
            expected, timings = trusted_exec(problem["prompt"] + problem["canonical_solution"],
                                             inputs, problem["entry_point"], record_time=True, output_not_none=output_not_none)
            result = untrusted_check(dataset, solution, inputs, problem["entry_point"],
                                     expected=expected, atol=problem["atol"], ref_time=timings,
                                     fast_check=False, min_time_limit=DEFAULT_MIN_TIME_LIMIT,
                                     gt_time_limit_factor=DEFAULT_GT_TIME_LIMIT_FACTOR)
            checks[cohort] = result[0] == PASS
        return {"status": "PASS" if all(checks.values()) else "FAIL",
                "base_pass": checks["base"], "plus_pass": checks["plus"]}
    if task["suite"] == "multipl-e-java":
        return evaluate_java(task, solution)
    if task["suite"] != "aider-polyglot" or not re.fullmatch(r"[a-z][a-z0-9_]*", task["module"]):
        raise ValueError("Unsupported Python task")
    with tempfile.TemporaryDirectory(dir="/tmp") as folder:
        path = Path(folder)
        (path / (task["module"] + ".py")).write_text(solution, encoding="utf-8")
        (path / "exercise_test.py").write_text(task["tests"], encoding="utf-8")
        # Explicit discovery, zero tests is never a pass.
        command = ("import sys, unittest; sys.path.insert(0, sys.argv[1]); "
                   "suite=unittest.defaultTestLoader.discover(sys.argv[1], pattern='exercise_test.py'); "
                   "result=unittest.TextTestRunner().run(suite); "
                   "sys.exit(0 if result.testsRun > 0 and result.wasSuccessful() else 1)")
        completed = subprocess.run([sys.executable, "-I", "-c", command, folder],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                   timeout=45, check=False)
        return {"status": "PASS" if completed.returncode == 0 else "FAIL"}


def evaluate_java(task, solution):
    if task["language"] != "java" or not re.search(r"\bclass\s+Problem\s*\{", task["prompt"]):
        raise ValueError("Unsupported Java completion layout.")
    with tempfile.TemporaryDirectory(dir="/tmp") as folder:
        path = Path(folder)
        (path / "Problem.java").write_text(task["prompt"] + solution + "\n" + task["tests"], encoding="utf-8")
        jar = "/usr/share/java/javatuples.jar"
        if not Path(jar).is_file():
            raise RuntimeError("Missing trusted Java dependency.")
        common = dict(cwd=folder, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=45, check=False)
        compiled = subprocess.run(["javac", "-J-Xmx256m", "-proc:none", "-cp", jar, "Problem.java"], **common)
        if compiled.returncode:
            return {"status": "FAIL"}
        # Java assertions are disabled by default: -ea is mandatory.
        completed = subprocess.run(["java", "-ea", "-Xmx256m", "-cp", folder + ":" + jar, "Problem"], **common)
        return {"status": "PASS" if completed.returncode == 0 else "FAIL"}


def main():
    payload = json.load(sys.stdin)
    try:
        with open(os.devnull, "w") as null, contextlib.redirect_stdout(null), contextlib.redirect_stderr(null):
            result = evaluate(payload)
    except subprocess.TimeoutExpired:
        result = {"status": "EVAL_TIMEOUT"}
    except Exception as exc:
        result = {"status": "HARNESS_ERROR", "reason": type(exc).__name__}
    print(json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
