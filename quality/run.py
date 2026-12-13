"""Opt-in, resumable, model-only functional coding tests for local Ollama.

Generated code is passed as data to disposable Docker containers, never run on
the host. This module is intentionally independent of the V3.7 hardware sweep.
"""
import argparse
import contextlib
import csv
import ctypes
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import threading
import time
import urllib.request
import uuid

from prepare import digest, write_json
import adaptive_policy
import benchmark_policy
import private_replay
import exercise
import godot
import gradle_fixtures
import swe

HERE = Path(__file__).resolve().parent
SUITES = ("evalplus", "aider-polyglot", "multipl-e")
EXPANDED_SUITES = SUITES + ("evalplus-mbpp", "multipl-e-java", "multipl-e-typescript")
EXERCISE_SUITES = tuple(exercise.SUITES)
EXERCISE_PROFILE_SUITES = EXPANDED_SUITES + tuple(s for s in EXERCISE_SUITES if s != "exercism-groovy")
GODOT_PROFILE_SUITES = EXERCISE_PROFILE_SUITES + godot.SUITES
GROOVY_PROFILE_SUITES = GODOT_PROFILE_SUITES + ("exercism-groovy",)
GRADLE_PROFILE_SUITES = GROOVY_PROFILE_SUITES + (gradle_fixtures.SUITE,)
ALL_SUITES = GRADLE_PROFILE_SUITES + swe.SUITES
EVALPLUS_SUITES = ("evalplus", "evalplus-mbpp")
MULTIPLE_SUITES = ("multipl-e", "multipl-e-java", "multipl-e-typescript")
TERMINAL = {"PASS", "FAIL", "EVAL_TIMEOUT", "INVALID_OUTPUT"}
MAX_BODY = 4 * 1024 * 1024
MAX_WORKER_OUTPUT = 64 * 1024
BASE = "http://127.0.0.1:11434"
_PRIVATE_BROKER = None
_PRIVATE_SANDBOX_SESSION = None
_SAFETY_POLICY = benchmark_policy.load_policy()
RAM_RESERVE_GIB = _SAFETY_POLICY["RamReserveBytes"] / 2**30
RAM_EMERGENCY_GIB = _SAFETY_POLICY["RamEmergencyBytes"] / 2**30
# 768 MiB container limit plus a provisional 256 MiB host/engine allowance.
EVALUATOR_BUDGET_GIB = 1.0
GRADLE_EVALUATOR_BUDGET_GIB = 2.0
GRADLE_EVALUATION_MIN_SECONDS = 240


def evaluator_code_hashes(root):
    manifest = json.loads((root / "evaluator-sources.json").read_text(encoding="utf-8"))
    files = manifest.get("files")
    if (manifest.get("schema") != 1 or not isinstance(files, list) or not 0 < len(files) <= 256
            or any(not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", name) or ".." in name for name in files)
            or len({name.casefold() for name in files}) != len(files)
            or not {"run.py", "benchmark_policy.py", "evaluator-sources.json"}.issubset(files)):
        raise InfrastructureError("Invalid evaluator source inventory.")
    return {name: hashlib.sha256((root / name).read_bytes()).hexdigest() for name in files}


def evaluator_budget(task):
    if task["suite"] in swe.SUITES:
        return swe.BUDGET_GIB
    return GRADLE_EVALUATOR_BUDGET_GIB if task["suite"] == gradle_fixtures.SUITE else EVALUATOR_BUDGET_GIB


def evaluation_timeout(args, task):
    if task["suite"] in swe.SUITES:
        return max(args.evaluation_timeout,swe.MIN_TIMEOUT)
    return max(args.evaluation_timeout, GRADLE_EVALUATION_MIN_SECONDS) if task["suite"] == gradle_fixtures.SUITE else args.evaluation_timeout


class InfrastructureError(RuntimeError):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def api(path, body=None, timeout=30):
    if _PRIVATE_BROKER is not None:
        return _PRIVATE_BROKER.request(path, body, timeout)
    if path not in ("/api/version", "/api/tags", "/api/ps", "/api/show", "/api/generate"):
        raise ValueError("Unexpected Ollama endpoint")
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(BASE + path, data=data, headers={"Content-Type": "application/json"})
    try:
        with opener.open(request, timeout=timeout) as response:
            raw = response.read(MAX_BODY + 1)
        if len(raw) > MAX_BODY:
            raise InfrastructureError("Ollama response exceeds size limit.")
        result = json.loads(raw)
        if not isinstance(result, dict) or result.get("error"):
            raise InfrastructureError("Invalid or unsuccessful Ollama response.")
        return result
    except (OSError, ValueError) as exc:
        raise InfrastructureError("Ollama API failed: " + str(exc)) from exc


def load_bundle(path):
    bundle = json.loads(path.read_text(encoding="utf-8"))
    expected = bundle.pop("sha256")
    if bundle.get("schema") != 1 or digest(bundle) != expected or not isinstance(bundle.get("tasks"), list):
        raise ValueError("Task bundle identity mismatch.")
    seen = set()
    for task in bundle["tasks"]:
        key = (task["suite"], task["id"])
        if task["suite"] not in ALL_SUITES or key in seen or not isinstance(task["id"], str):
            raise ValueError("Unknown or duplicate task.")
        if not isinstance(task.get("prompt"), str) or not task["prompt"].strip():
            raise ValueError("Missing task prompt.")
        if not isinstance(task.get("source"), dict):
            raise ValueError("Missing task provenance.")
        if task["suite"] in EVALPLUS_SUITES:
            p = task["problem"]
            if (p["task_id"] != task["id"] or p["prompt"] != task["prompt"]
                    or not p["base_input"] or not p["plus_input"]
                    or not p["canonical_solution"] or task["source"]["package"] != "0.3.1"):
                raise ValueError("Invalid EvalPlus task.")
        elif task["suite"] == "aider-polyglot":
            if not re.fullmatch(r"[a-z][a-z0-9_]*", task["module"]) or not task["tests"].strip():
                raise ValueError("Invalid Aider task.")
        elif task["suite"] in EXERCISE_SUITES:
            exercise.validate(task)
        elif task["suite"] in godot.SUITES:
            godot.validate(task)
        elif task["suite"] == gradle_fixtures.SUITE:
            gradle_fixtures.validate(task)
        elif task["suite"] in swe.SUITES:
            swe.validate(task)
        else:
            languages = {"multipl-e": "javascript", "multipl-e-java": "java", "multipl-e-typescript": "typescript"}
            if (task["language"] != languages[task["suite"]] or not task["tests"].strip()
                    or not isinstance(task["stop_tokens"], list)
                    or not all(isinstance(s, str) for s in task["stop_tokens"])):
                raise ValueError("Invalid MultiPL-E task.")
            if task["suite"] == "multipl-e-java" and not re.search(r"\bclass\s+Problem\s*\{", task["prompt"]):
                raise ValueError("Unexpected Java completion class.")
        seen.add(key)
    bundle["sha256"] = expected
    return bundle


def select_tasks(bundle, suites, limit):
    tasks = []
    for suite in suites:
        cohort = [t for t in bundle["tasks"] if t["suite"] == suite]
        if not cohort:
            raise ValueError("No tasks for " + suite)
        cohort.sort(key=lambda t: (hashlib.sha256(t["id"].encode()).hexdigest(), t["id"]))
        tasks.extend(cohort[:limit] if limit else cohort)
    return tasks


def make_prompt(task):
    if task["suite"] in swe.SUITES:
        return swe.make_prompt(task)
    if task["suite"] == gradle_fixtures.SUITE:
        return ("Write a complete Gradle 9.1.0 "+task["dsl"]+" DSL build script for Java 25. No external dependencies or plugins; offline execution. Return only the full build script.\n"+task["prompt"])
    if task["suite"] in godot.SUITES:
        return task["prompt"]+"\nReturn only complete GDScript source for "+task["file"]+"; no prose or other files."
    if task["suite"] in EXERCISE_SUITES:
        return ("Implement this "+task["language"]+" exercise. Return the entire replacement source file only; preserve its public API.\n\n"+task["prompt"]+"\n\nInitial source:\n"+task["stub"])
    if task["suite"] == "aider-polyglot":
        return ("Implement this Python exercise. Return the entire replacement source file only, "
                "without explanation. Preserve its public API.\n\n" + task["prompt"] +
                "\n\nInitial source:\n" + task["stub"])
    if task["suite"] in EVALPLUS_SUITES:
        return ("Complete the following Python function. Return the complete Python source, including "
                "the function signature and imports, without explanation.\n\n" + task["prompt"])
    return task["prompt"]


def extract_code(task, answer):
    if not isinstance(answer, str) or not answer.strip() or len(answer.encode()) > 256 * 1024:
        return None
    # Only strip a single surrounding fenced block. Never extract arbitrary code from prose.
    fenced = re.fullmatch(r"\s*" + chr(96)*3 + r"(?:python|javascript|js|java|typescript|ts|gdscript|gd|groovy|kotlin|kts|gradle|diff|patch)?[ \t]*\r?\n(.*?)\r?\n" +
                          chr(96)*3 + r"\s*", answer, re.S)
    code = fenced.group(1) if fenced else answer
    if task["suite"] in MULTIPLE_SUITES:
        if code.startswith(task["prompt"]):
            code = code[len(task["prompt"]):]
        for stop in task["stop_tokens"]:
            if isinstance(stop, str) and stop and stop in code:
                code = code.split(stop, 1)[0]
    return code if code.strip() else None


def docker(*args, timeout=30):
    try:
        result = subprocess.run(["docker", *args], capture_output=True, text=True,
                                timeout=timeout, check=True)
        return result.stdout.strip()
    except (OSError, subprocess.SubprocessError) as exc:
        raise InfrastructureError("Docker command failed: " + str(exc)) from exc


def image_id(image):
    result = docker("image", "inspect", "--format", "{{.Id}}", image)
    if not re.fullmatch(r"sha256:[a-f0-9]{64}", result):
        raise InfrastructureError("Expected one locally installed image ID.")
    return result


def sandbox_args(image, task, name):
    if not re.fullmatch(r"sha256:[a-f0-9]{64}", image):
        raise ValueError("Use an inspected local image ID.")
    is_js = task["suite"] in ("multipl-e", "multipl-e-typescript")
    is_exercise = task["suite"] in EXERCISE_SUITES
    is_godot = task["suite"] in godot.SUITES
    is_gradle = task["suite"] == gradle_fixtures.SUITE
    is_swe = task["suite"] in swe.SUITES
    worker = (HERE / ("swe_worker.py" if is_swe else "gradle_worker.py" if is_gradle else "godot_worker.py" if is_godot else "exercise_worker.py" if is_exercise else "worker.js" if is_js else "worker.py")).read_text(encoding="utf-8")
    ownership = []
    if _PRIVATE_SANDBOX_SESSION is not None:
        if not re.fullmatch(r"[a-f0-9]{32}", _PRIVATE_SANDBOX_SESSION):
            raise InfrastructureError("Invalid functional sandbox owner token.")
        ownership = ["--label", "ollama-benchmark.functional-session=" + _PRIVATE_SANDBOX_SESSION]
    return ["create", "--name", name, *ownership,
            "--label", "ollama-benchmark.evaluation-name="+name, "--interactive", "--pull=never",
            "--network=none", "--read-only", "--tmpfs", (f"/tmp:rw,noexec,nosuid,nodev,size={swe.TMPFS_MIB}m,mode=1777" if is_swe else "/tmp:rw,noexec,nosuid,nodev,size=768m,mode=1777" if is_gradle else "/tmp:rw,noexec,nosuid,nodev,size=64m,mode=1777"),
            "--workdir=/tmp", "--user=65534:65534", "--cap-drop=ALL",
            "--security-opt=no-new-privileges", (f"--memory={swe.MEMORY_MIB}m" if is_swe else "--memory=1536m" if is_gradle else "--memory=768m"), (f"--memory-swap={swe.MEMORY_MIB}m" if is_swe else "--memory-swap=1536m" if is_gradle else "--memory-swap=768m"),
            "--cpus=1", ("--pids-limit=128" if is_gradle or is_swe else "--pids-limit=64"), "--ulimit", ("fsize=536870912:536870912" if is_gradle or is_swe else "fsize=16777216:16777216"),
            "--log-driver=none", "--env", "HOME=/tmp", "--env", "XDG_CACHE_HOME=/tmp",
            "--env", "OPENBLAS_NUM_THREADS=1", "--env", "OMP_NUM_THREADS=1",
            "--entrypoint", "node" if is_js else ("python3" if is_swe or is_gradle or is_exercise or task["suite"] == "multipl-e-java" else "python"), image,
            *(["-e", worker] if is_js else ["-I", "-c", worker])]


def bounded_attach(container, payload, timeout):
    """Bound captured output even if candidate code writes directly to stdout."""
    proc = subprocess.Popen(["docker", "start", "-a", "-i", container],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL)
    output = bytearray()
    def reader():
        try:
            while True:
                chunk = proc.stdout.read(4096)
                if not chunk:
                    return
                output.extend(chunk)
                if len(output) > MAX_WORKER_OUTPUT:
                    proc.kill()
                    return
        except OSError:
            return
    def writer():
        try:
            with proc.stdin:
                proc.stdin.write(payload)
        except OSError:
            pass
    threads = [threading.Thread(target=reader, daemon=True), threading.Thread(target=writer, daemon=True)]
    for thread in threads:
        thread.start()
    deadline = time.monotonic() + timeout
    timed_out = False
    try:
        while proc.poll() is None:
            guard_emergency_memory()
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                timed_out = True
                break
            try:
                proc.wait(timeout=min(0.5, remaining))
            except subprocess.TimeoutExpired:
                continue
        guard_emergency_memory()
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=10)
        for thread in threads:
            thread.join(timeout=2)
        if not threads[0].is_alive():
            proc.stdout.close()
    if timed_out:
        return None, "EVAL_TIMEOUT"
    if any(thread.is_alive() for thread in threads) or len(output) > MAX_WORKER_OUTPUT:
        raise InfrastructureError("Sandbox output exceeded limit or stream did not close.")
    if proc.returncode != 0:
        raise InfrastructureError("Sandbox attachment failed; do not score infrastructure failures.")
    try:
        result = json.loads(output)
        if not isinstance(result, dict):
            raise ValueError("Worker result is not an object")
    except ValueError as exc:
        raise InfrastructureError("Malformed sandbox result.") from exc
    return result, None


def cleanup_evaluation(name, image, created_id):
    """Remove only a proven owned container, even after a lost create reply."""
    if not re.fullmatch(r"ollama-quality-[a-f0-9]{32}",name):
        raise InfrastructureError("Invalid evaluation cleanup identity.")
    filters=("ps","-aq","--no-trunc","--filter","name=^/"+name+"$")
    existing=docker(*filters)
    if existing:
        if (not re.fullmatch(r"[a-f0-9]{64}",existing)
                or (created_id is not None and created_id!=existing)):
            raise InfrastructureError("Sandbox cleanup identity could not be confirmed.")
        data=json.loads(docker("inspect","--format","{{json .}}",existing))
        labels=data.get("Config",{}).get("Labels") or {}
        if (data.get("Id")!=existing or data.get("Name")!="/"+name
                or data.get("Image")!=image
                or labels.get("ollama-benchmark.evaluation-name")!=name
                or (_PRIVATE_SANDBOX_SESSION is not None and
                    labels.get("ollama-benchmark.functional-session")!=_PRIVATE_SANDBOX_SESSION)):
            raise InfrastructureError("Sandbox cleanup ownership could not be confirmed.")
        docker("rm","-f",existing)
    if docker(*filters):
        raise InfrastructureError("Sandbox cleanup could not be confirmed.")


def evaluate(task, solution, image, timeout=120):
    name = "ollama-quality-" + uuid.uuid4().hex
    if task["suite"] in swe.SUITES:
        if image!=task["image_id"]:
            raise InfrastructureError("SWE image does not match verified task.")
        swe.inspect_image(docker,image)
        task={k:v for k,v in task.items() if k not in ("reference","controls")}
    payload = json.dumps({"task": task, "solution": solution}).encode()
    if len(payload) > MAX_BODY:
        raise InfrastructureError("Sandbox payload too large.")
    container = None
    try:
        container = docker(*sandbox_args(image, task, name))
        if not re.fullmatch(r"[a-f0-9]{64}", container):
            raise InfrastructureError("Invalid container identity.")
        result, failure = bounded_attach(container, payload, timeout)
        if failure:
            return {"status": failure}
        if result.get("status") not in TERMINAL - {"INVALID_OUTPUT"}:
            raise InfrastructureError("Evaluator did not report a valid candidate result: " + str(result.get("reason", "")))
        if task["suite"] in swe.SUITES:
            try:
                swe.validate_result(task, result)
            except ValueError as exc:
                raise InfrastructureError(str(exc)) from exc
        if task["suite"] in EVALPLUS_SUITES and result["status"] in ("PASS", "FAIL"):
            if (type(result.get("base_pass")) is not bool or type(result.get("plus_pass")) is not bool
                    or (result["status"] == "PASS") != (result["base_pass"] and result["plus_pass"])):
                raise InfrastructureError("EvalPlus result is inconsistent.")
        return result
    finally:
        # Exact name, ID, image and ownership labels are all required.
        cleanup_evaluation(name,image,container if isinstance(container,str)
                           and re.fullmatch(r"[a-f0-9]{64}",container) else None)


def free_gib():
    if os.name == "nt":
        class MemoryStatus(ctypes.Structure):
            _fields_ = [("length", ctypes.c_ulong), ("load", ctypes.c_ulong)] + [
                (n, ctypes.c_ulonglong) for n in ("total", "available", "page_total", "page_available",
                                                 "virtual_total", "virtual_available", "extended")]
        status = MemoryStatus()
        status.length = ctypes.sizeof(status)
        if not ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)):
            raise InfrastructureError("Unable to measure available RAM.")
        return status.available / 2**30
    if sys.platform.startswith("linux"):
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemAvailable:"):
                return int(line.split()[1]) / 2**20
    raise InfrastructureError("Unsupported host memory probe.")


def require_memory(extra_gib=0.0):
    """Admission reserve plus explicit separate estimated workload budget."""
    if free_gib() < RAM_RESERVE_GIB + extra_gib:
        raise InfrastructureError("Insufficient physical RAM for reserve and planned workload.")


def guard_emergency_memory():
    if free_gib() < RAM_EMERGENCY_GIB:
        raise InfrastructureError("Emergency physical RAM floor reached.")


@contextlib.contextmanager
def exclusive_lock(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    if os.name == "nt":
        # Match the PowerShell hardware runner's FileShare.None lock semantics.
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        create = kernel.CreateFileW
        create.argtypes = [ctypes.c_wchar_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p,
                           ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p]
        create.restype = ctypes.c_void_p
        kernel.CloseHandle.argtypes = [ctypes.c_void_p]
        handle = create(str(path.resolve()), 0xC0000000, 0, None, 4, 0x80, None)
        if handle == ctypes.c_void_p(-1).value or handle is None:
            raise InfrastructureError("Another benchmark owns the lock.")
        try:
            yield
        finally:
            kernel.CloseHandle(handle)
    else:
        import fcntl
        with path.open("a+b") as stream:
            try:
                fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as exc:
                raise InfrastructureError("Another benchmark owns the lock.") from exc
            yield


def installed_digest(model):
    rows = api("/api/tags").get("models")
    if not isinstance(rows, list):
        raise InfrastructureError("Invalid model inventory.")
    matches = [m.get("digest") for m in rows if m.get("name") == model]
    if len(matches) != 1 or not matches[0]:
        raise InfrastructureError("Model must already be installed under its exact tag.")
    return matches[0]


def require_idle():
    rows = api("/api/ps").get("models")
    if not isinstance(rows, list) or rows:
        raise InfrastructureError("Ollama must be idle; close other chats and stop cached models explicitly.")


def adaptive_settings(args, model_digest):
    """Revalidate trusted local qualification evidence; not a signature or remote attestation."""
    path = args.adaptive_admission.resolve()
    raw = path.read_bytes()
    if len(raw) > 16 * 1024 * 1024:
        raise InfrastructureError("Adaptive admission exceeds metadata budget.")
    data = json.loads(raw.decode("utf-8-sig"))
    q = data["qualification"]
    private = getattr(args, "private_broker", False)
    replay = private_replay.validate_replay(data, args.model, model_digest) if private else None
    def normalize(value):
        if not isinstance(value, str):
            raise InfrastructureError("Missing model digest.")
        value = value.removeprefix("sha256:")
        if not re.fullmatch(r"[a-f0-9]{64}", value):
            raise InfrastructureError("Invalid model digest.")
        return value
    frontier = q.get("Methodology") == benchmark_policy.METHODOLOGY
    if q.get("Methodology") and not frontier:
        raise InfrastructureError("Incompatible benchmark methodology.")
    quality_context = q.get("QualityContext")
    if frontier:
        try:
            policy = benchmark_policy.load_policy()
        except (OSError, ValueError) as exc:
            raise InfrastructureError("Cannot load benchmark policy.") from exc
        if (policy["RamReserveBytes"] != _SAFETY_POLICY["RamReserveBytes"]
                or policy["RamEmergencyBytes"] != _SAFETY_POLICY["RamEmergencyBytes"]
                or q.get("PolicySha256") != policy["PolicySha256"]
                or private and (replay.get("PolicySha256") != policy["PolicySha256"]
                                or replay.get("Cache") not in policy["KvCaches"])):
            raise InfrastructureError("Benchmark policy identity mismatch.")
        allowed_contexts = allowed_max = policy["Contexts"]
        minimum_rate = policy["MinimumTokensPerSecond"]
    else:
        # Historical qualification reader; not the current A/B/C policy.
        allowed_contexts = (16384,)
        allowed_max = (16384, 32768, 65536)
        minimum_rate = 10
    if (data.get("schema") != (2 if private else 1) or data.get("protocol") != "3.8"
            or not isinstance(data.get("ollama"), str) or not data["ollama"]
            or q.get("Name") != args.model or normalize(q.get("Digest")) != normalize(model_digest)
            or q.get("QualityEligible") is not True or quality_context not in allowed_contexts
            or q.get("MaximumQualifiedContext") not in allowed_max
            or (frontier and quality_context != q.get("MaximumQualifiedContext"))
            or q.get("Prune") is not False):
        raise InfrastructureError("No compatible qualified adaptive admission.")
    expected = tuple(ctx for ctx in allowed_contexts if ctx <= quality_context) if frontier else (2048, 4096, 8192, 16384)
    rungs = q["ContextResults"][:len(expected)]
    if frontier and quality_context == policy["MinimumContext"] and any(row.get("Context") == policy["TargetContext"] and row.get("Outcome") == "QUALIFIED" for row in q["ContextResults"]):
        raise InfrastructureError("Functional context is not the largest qualified frontier.")
    if frontier and tuple(row.get("Context") for row in q["ContextResults"]) not in (allowed_contexts[:1], allowed_contexts):
        raise InfrastructureError("Invalid frontier context sequence.")
    if tuple(row.get("Context") for row in rungs) != expected:
        raise InfrastructureError("Missing sequential qualification rungs.")
    for ctx, rung in zip(expected, rungs):
        probe = rung["BestSettings"]
        input_target = int(ctx * policy["PromptFraction"]) if frontier else (512 if ctx == 2048 else int(ctx * .65))
        output_target = policy["OutputTokens"] if frontier else (64 if ctx == 2048 else 192)
        repeats = policy["Repeats"] if frontier else 2
        retrieval = frontier or ctx != 2048
        if (rung.get("Outcome") != "QUALIFIED" or probe.get("Context") != ctx
                or (frontier and probe.get("PolicySha256") != policy["PolicySha256"])
                or probe.get("Thinking") is not False or probe.get("Repeats") != repeats
                or probe.get("InputTarget") != input_target
                or probe.get("OutputTarget") != output_target
                or probe.get("Retrieval") is not retrieval):
            raise InfrastructureError("Unexpected adaptive workload or rung.")
        recorded = [p for p in q["Probes"] if p.get("Id") == probe.get("Id")]
        measured = [m for m in q["Measurements"] if m.get("Id") == probe.get("Id")]
        if len(recorded) != 1 or recorded[0] != probe or len(measured) != 1:
            raise InfrastructureError("Missing or ambiguous winning measurement.")
        m = measured[0]
        if (m.get("Context") != ctx or m.get("Status") != "OK" or m.get("Stable") is not True
                or (retrieval and (not frontier or policy["RetrievalDecisionEnabled"]) and m.get("RetrievalPassed") is not True)
                or len(m.get("Samples", [])) < repeats):
            raise InfrastructureError("Unstable or incomplete adaptive measurement.")
        if private:
            evidence = m.get("EffectiveProfile", {})
            if (evidence.get("Status") != "VERIFIED"
                    or evidence.get("EffectiveKvCache") != replay["Cache"]
                    or evidence.get("FlashAttention") is not True
                    or ("UseMMap" in probe and (type(probe["UseMMap"]) is not bool
                                                or evidence.get("MMapEnabled") is not probe["UseMMap"]))):
                raise InfrastructureError("Private rung effective settings not verified.")
            if "DraftNumPredict" in probe:
                n = probe["DraftNumPredict"]
                if type(n) is not int or n not in (0, 2, 4, 8) or evidence.get("DraftTokens") != n:
                    raise InfrastructureError("Private draft count not verified.")
                external = probe.get("DraftKind")
                expected_type = "draft-mtp"
                if external is not None:
                    expected_type = {"EXTERNAL_STANDARD": "draft-simple", "EXTERNAL_EAGLE3": "draft-eagle3"}.get(external)
                    target = probe.get("TargetBlobDigest")
                    auxiliary = probe.get("DraftBlobDigest")
                    if (expected_type is None or not isinstance(target, str) or not isinstance(auxiliary, str)
                            or not re.fullmatch(r"[a-f0-9]{64}", target) or not re.fullmatch(r"[a-f0-9]{64}", auxiliary)
                            or target == auxiliary or evidence.get("TargetBlobDigest") != target
                            or (n > 0 and (evidence.get("DraftKind") != external or evidence.get("DraftBlobDigest") != auxiliary))):
                        raise InfrastructureError("External draft blob identity not verified.")
                elif any(key in probe for key in ("TargetBlobDigest", "DraftBlobDigest")):
                    raise InfrastructureError("Incomplete external draft identity.")
                if n == 0:
                    if evidence.get("DraftState") != "DISABLED" or evidence.get("DraftGenerated") != 0 or evidence.get("DraftObservations") != 0:
                        raise InfrastructureError("Private draft-off baseline not verified.")
                else:
                    generated, accepted, observations = (evidence.get(k) for k in ("DraftGenerated", "DraftAccepted", "DraftObservations"))
                    if (evidence.get("SpecType") != expected_type or evidence.get("DraftState") != "USED"
                            or evidence.get("DraftCache") != replay["Cache"]
                            or any(type(v) is not int for v in (generated, accepted, observations))
                            or observations < probe["Repeats"] or generated < observations or not 0 <= accepted <= generated):
                        raise InfrastructureError("Private speculative usage not verified.")
        if private and probe.get("DraftNumPredict", 0) > 0:
            for counter in ("DraftObservations", "DraftGenerated", "DraftAccepted"):
                if any(type(sample.get(counter)) is not int for sample in m["Samples"]) or sum(
                        sample[counter] for sample in m["Samples"]) > evidence[counter]:
                    raise InfrastructureError("Private speculative sample counters not verified.")
        for sample in m["Samples"]:
            if private and probe.get("DraftNumPredict", 0) > 0:
                if not 1 <= sample["DraftObservations"] <= sample["DraftGenerated"] or not 0 <= sample["DraftAccepted"] <= sample["DraftGenerated"]:
                    raise InfrastructureError("Private speculative sample missing draft activity.")
            rate = sample.get("Rate")
            if frontier:
                input_count, output_count = sample.get("InputTokens"), sample.get("OutputTokens")
                if (type(input_count) is not int or type(output_count) is not int
                        or input_count < 0 or output_count < 0 or input_count + output_count > ctx):
                    raise InfrastructureError("Invalid adaptive context token evidence.")
            if (sample.get("Status") != "OK" or sample.get("DoneReason") not in ("stop", "length")
                    or type(rate) not in (int, float) or not math.isfinite(rate) or rate < minimum_rate
                    or sample.get("InputTokens", 0) < int(probe["InputTarget"] * 0.8)
                    or sample.get("OutputTokens", 0) < probe["OutputTarget"]):
                raise InfrastructureError("Adaptive performance threshold not confirmed.")
    winner = rungs[-1]["BestSettings"]
    if q.get("QualitySettings") != winner:
        raise InfrastructureError("Functional settings differ from the qualified context winner.")
    gpu, threads, batch = (winner.get(k) for k in ("Gpu", "Threads", "Batch"))
    if any(type(n) is not int for n in (gpu, threads, batch)) or gpu < -1 or threads < 0 or batch < 0:
        raise InfrastructureError("Invalid winning options.")
    # Fail closed for future knobs until exact replay is supported.
    allowed = {"Id", "Gpu", "Threads", "Context", "Batch", "Kind", "InputTarget",
               "OutputTarget", "Repeats", "Retrieval", "Thinking"}
    if frontier:
        allowed.add("PolicySha256")
    if private and "UseMMap" in winner and type(winner["UseMMap"]) is bool:
        allowed.add("UseMMap")
    if private and "DraftNumPredict" in winner and type(winner["DraftNumPredict"]) is int and winner["DraftNumPredict"] in (0, 2, 4, 8):
        allowed.add("DraftNumPredict")
        if winner.get("DraftKind") in ("EXTERNAL_STANDARD", "EXTERNAL_EAGLE3"):
            allowed.update(("DraftKind", "TargetBlobDigest", "DraftBlobDigest"))
    if set(winner) != allowed:
        raise InfrastructureError("Unsupported adaptive option profile.")
    options = {"temperature": 0, "seed": 42, "num_ctx": quality_context, "num_gpu": gpu, "num_predict": 1024}
    if threads:
        options["num_thread"] = threads
    if batch:
        options["num_batch"] = batch
    provenance = {"protocol": "3.8", "admission_sha256": hashlib.sha256(raw).hexdigest(),
                  "qualified_context": quality_context, "ollama": data["ollama"]}
    if frontier:
        provenance["benchmark_policy_sha256"] = policy["PolicySha256"]
    if private:
        if "UseMMap" in winner:
            options["use_mmap"] = winner["UseMMap"]
        if "DraftNumPredict" in winner:
            options["draft_num_predict"] = winner["DraftNumPredict"]
            provenance["draft_num_predict"] = winner["DraftNumPredict"]
            if "DraftKind" in winner:
                provenance.update({"draft_kind": winner["DraftKind"], "target_blob_digest": winner["TargetBlobDigest"],
                                   "draft_blob_digest": winner["DraftBlobDigest"]})
        provenance.update({"transport": "PRIVATE_PARENT_STDIO_V1", "replay_sha256": data["replay_sha256"],
                           "performance_sha256": replay["PerformanceSha256"], "campaign": replay["Campaign"],
                           "queue": replay["Queue"], "effective_kv_cache": replay["Cache"], "flash_attention": True})
    return options, provenance


def settings(args, model_digest):
    if getattr(args, "adaptive_admission", None):
        if args.campaign or any(getattr(args, key) is not None for key in ("ctx", "gpu", "threads", "batch")):
            raise InfrastructureError("Adaptive admission cannot be combined with legacy campaign or overrides.")
        return adaptive_settings(args, model_digest)
    options = {"temperature": 0, "seed": 42, "num_ctx": 8192, "num_gpu": -1, "num_predict": 1024}
    provenance = {}
    if args.campaign:
        root = args.campaign.resolve()
        state = json.loads((root / "state.json").read_text(encoding="utf-8-sig"))
        if state.get("Completed") is not True:
            raise InfrastructureError("Finish the hardware campaign before running functional tests.")
        with (root / "configurations.csv").open(encoding="utf-8-sig", newline="") as stream:
            rows = list(csv.DictReader(stream))
        candidates = [r for r in rows if r["Model"] == args.model and r["Digest"] == model_digest and
                      r["Status"] == "OK" and r.get("ScoreSec") and
                      r["Phase"] in ("Final", "Screen", "Pilot", "Fallback", "Batch", "Context", "ContextPilot") and
                      r.get("Thinking", "").lower() != "true"]
        if not candidates:
            raise InfrastructureError("No compatible measured configuration for this model digest.")
        def decimal(value):
            return float(value.replace(",", "."))
        row = min(candidates, key=lambda r: decimal(r["ScoreSec"]))
        for source, target in (("Context", "num_ctx"), ("GpuLayers", "num_gpu"),
                               ("Threads", "num_thread"), ("Batch", "num_batch")):
            if row.get(source) and (source not in ("Threads", "Batch") or int(row[source]) > 0):
                options[target] = int(row[source])
        provenance = {"run_id": state["RunId"], "protocol": state.get("ProtocolVersion", state["Version"]),
                      "source_config_sha256": digest(row)}
    for attr, key in (("ctx", "num_ctx"), ("gpu", "num_gpu"), ("threads", "num_thread"), ("batch", "num_batch")):
        value = getattr(args, attr)
        if value is not None:
            if key in ("num_thread", "num_batch") and value == 0:
                options.pop(key, None)
            else:
                options[key] = value
    return options, provenance


def guarded_generate_request(payload, timeout):
    if _PRIVATE_BROKER is not None:
        return _PRIVATE_BROKER.request("/api/generate", payload, timeout)
    # Separate trusted HTTP transport, not candidate execution. Killing the
    # client closes its connection. Server-side cancellation is not guaranteed;
    # a failed request stops the session and is never scored as a wrong answer.
    transport = ("import sys, urllib.request as u; "
                 "data=sys.stdin.buffer.read(); "
                 "opener=u.build_opener(u.ProxyHandler({})); "
                 "r=opener.open(u.Request('http://127.0.0.1:11434/api/generate',"
                 "data=data,headers={'Content-Type':'application/json'}),timeout="+str(timeout)+"); "
                 "sys.stdout.buffer.write(r.read("+str(MAX_BODY+1)+"))")
    # Do not follow redirects, even from a misconfigured local service.
    transport = ("import urllib.request as u\n"
                 "class NoRedirect(u.HTTPRedirectHandler):\n"
                 " def redirect_request(self,*args,**kwargs): return None\n" +
                 transport.replace("u.ProxyHandler({})", "u.ProxyHandler({}),NoRedirect()"))
    proc = subprocess.Popen([sys.executable, "-I", "-c", transport],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    deadline = time.monotonic() + timeout
    data = json.dumps(payload).encode()
    try:
        while True:
            guard_emergency_memory()
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise InfrastructureError("Inference request timed out; inspect Ollama before resuming.")
            try:
                raw, _ = proc.communicate(input=data, timeout=min(0.5, remaining))
                break
            except subprocess.TimeoutExpired:
                data = None
        guard_emergency_memory()
        if proc.returncode != 0 or len(raw) > MAX_BODY:
            raise InfrastructureError("Local inference transport failed or exceeded response limit.")
        response = json.loads(raw)
        if not isinstance(response, dict) or response.get("error"):
            raise InfrastructureError("Invalid inference response.")
        return response
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate(timeout=10)


def generate(task, model, options, thinking_supported, timeout, keep_alive=0):
    opts = dict(options)
    raw = task["suite"] in MULTIPLE_SUITES
    if raw:
        opts["stop"] = task["stop_tokens"]
    payload = {"model": model, "prompt": make_prompt(task), "options": opts, "raw": raw,
               "stream": False, "keep_alive": keep_alive}
    if thinking_supported:
        payload["think"] = False
    result = guarded_generate_request(payload, timeout)
    if result.get("done") is not True:
        raise InfrastructureError("Ollama did not return final generation metrics.")
    reason = result.get("done_reason")
    if reason not in ("stop", "length"):
        raise InfrastructureError("Unknown generation termination reason.")
    answer = result.get("response")
    if not isinstance(answer, str) or result.get("thinking"):
        raise InfrastructureError("Missing generation text.")
    return {"answer": answer, "done_reason": reason,
            "prompt_tokens": result.get("prompt_eval_count"), "output_tokens": result.get("eval_count"),
            "generation_ns": result.get("eval_duration"), "prompt_ns": result.get("prompt_eval_duration")}


def summarize(tasks, records, adaptive=False):
    report = {}
    for suite in ALL_SUITES:
        selected = [t for t in tasks if t["suite"] == suite]
        if not selected:
            continue
        rows = [records[(t["suite"], t["id"])] for t in selected if (t["suite"], t["id"]) in records]
        passed = sum(r["status"] == "PASS" for r in rows)
        report[suite] = {"scheduled": len(selected), "attempted": len(rows), "passed": passed,
                         "failed": sum(r["status"] == "FAIL" for r in rows),
                         "timeouts": sum(r["status"] == "EVAL_TIMEOUT" for r in rows),
                         "invalid_output": sum(r["status"] == "INVALID_OUTPUT" for r in rows),
                         "pass_at_1": passed / len(selected) if len(rows) == len(selected) else None}
        if suite in EVALPLUS_SUITES:
            report[suite]["base_passed"] = sum(r.get("base_pass") is True for r in rows)
    if adaptive:
        for suite, d in adaptive_policy.decisions(tasks, records).items():
            report[suite].update(d)
            report[suite]["observed_pass_fraction"] = d["passed"] / d["attempted"] if d["attempted"] else None
    return report


def running_owned(model, model_digest):
    rows = api("/api/ps").get("models")
    if not isinstance(rows, list):
        raise InfrastructureError("Unable to verify loaded model inventory.")
    if not rows:
        return False
    if (len(rows) != 1 or rows[0].get("name") != model
            or str(rows[0].get("digest", "")).removeprefix("sha256:") != model_digest.removeprefix("sha256:")):
        raise InfrastructureError("Unexpected running model; no unload attempted.")
    return True


def unload_owned(model, model_digest):
    # Only after an initially idle, exclusively benchmark-controlled server.
    # Never unload an unexpected model. A transport failure is not cleanup.
    if running_owned(model, model_digest):
        api("/api/generate", {"model": model, "keep_alive": 0, "stream": False}, timeout=15)
    for _ in range(20):
        if not running_owned(model, model_digest):
            require_memory()
            return
        time.sleep(0.5)
    raise InfrastructureError("Unable to confirm owned model unload.")


def evaluation_image(task, images):
    return task["image_id"] if task["suite"] in swe.SUITES else images[task["suite"]]


def adaptive_batches(tasks, records, campaign, manifest, args, options, model_digest,
                     capabilities, images, deadline, save_summary):
    def task_key(task):
        return digest({"manifest": digest(manifest), "task": task})

    def generated_path(task):
        return campaign / (task_key(task) + ".generated.json")

    def load_generated(task):
        path = generated_path(task)
        if not path.exists():
            return None
        row = json.loads(path.read_text(encoding="utf-8"))
        if (row.get("key") != task_key(task) or row.get("sha256") != digest(row.get("generation"))
                or row.get("generation", {}).get("done_reason") not in ("stop", "length")
                or not isinstance(row.get("generation", {}).get("answer"), str)):
            raise InfrastructureError("Invalid pending generation checkpoint; preserve and inspect.")
        return row["generation"]

    while True:
        batch = adaptive_policy.next_batch(tasks, records)
        if not batch:
            save_summary()
            return 0
        if deadline - time.monotonic() < args.generation_timeout + evaluation_timeout(args, batch[0]) + 90:
            save_summary()
            return 2
        require_idle()
        require_memory()
        pending = []
        started = False
        try:
            for task in batch:
                existing = load_generated(task)
                if existing is None:
                    # Reserve evaluation and cleanup time before every generation.
                    if deadline - time.monotonic() < args.generation_timeout + sum(evaluation_timeout(args,t) for t,_ in pending) + evaluation_timeout(args,task) + 90:
                        break
                    require_memory()
                    if installed_digest(args.model) != model_digest:
                        raise InfrastructureError("Model identity changed.")
                    if started:
                        running_owned(args.model, model_digest)
                    else:
                        require_idle()
                    started = True
                    existing = generate(task, args.model, options, "thinking" in capabilities,
                                        args.generation_timeout, keep_alive="5m")
                    running_owned(args.model, model_digest)
                    write_json(generated_path(task), {"key": task_key(task), "generation": existing,
                                                      "sha256": digest(existing)})
                pending.append((task, existing))
        finally:
            if started:
                unload_owned(args.model, model_digest)
        require_idle()
        require_memory()
        if not pending:
            save_summary()
            return 2
        for task, generated in pending:
            if deadline - time.monotonic() < evaluation_timeout(args,task) + 60:
                save_summary()
                return 2
            require_idle()
            require_memory()
            if installed_digest(args.model) != model_digest:
                raise InfrastructureError("Model identity changed after generation.")
            code = extract_code(task, generated["answer"])
            if code is None or generated["done_reason"] != "stop":
                result = {"status": "INVALID_OUTPUT"}
            else:
                require_memory(evaluator_budget(task))
                result = evaluate(task, code, evaluation_image(task,images), evaluation_timeout(args,task))
                require_memory()
            key = task_key(task)
            row = {"key": key, "suite": task["suite"], "task_id": task["id"],
                   "generation": generated, **result}
            write_json(campaign / (key + ".json"), row)
            records[(task["suite"], task["id"])] = row
            save_summary()
            print(f"{task['suite']} | {task['id']} | {row['status']}", flush=True)


def run(args):
    private = getattr(args, "private_broker", False)
    if private != (_PRIVATE_BROKER is not None):
        raise InfrastructureError("Private transport must be exclusively parent-mediated.")
    if private and (not args.adaptive_admission or args.campaign):
        raise InfrastructureError("Private transport requires explicit adaptive admission.")
    # Convert the parent's absolute UTC budget to monotonic time before
    # any bundle/image preparation; do not reset the clock afterward.
    private_deadline = (time.monotonic() + min(args.hours * 3600,
                        args.private_deadline_epoch - time.time() - 60)) if private else None
    bundle = load_bundle(args.tasks)
    adaptive = getattr(args, "adaptive_admission", None)
    if adaptive and (args.limit != 15 or args.suite):
        raise InfrastructureError("V3.8 initial cohort requires exactly 15 tasks per supported suite.")
    profile = bundle.get("cohort_profile", "initial")
    profiles = {"initial": SUITES, "expanded-v1": EXPANDED_SUITES, "expanded-v2": EXERCISE_PROFILE_SUITES, "expanded-v3": GODOT_PROFILE_SUITES, "expanded-v4": GROOVY_PROFILE_SUITES, "expanded-v5": GRADLE_PROFILE_SUITES, "expanded-v6": ALL_SUITES}
    if profile not in profiles:
        raise InfrastructureError("Unknown cohort profile.")
    required = profiles[profile]
    tasks = select_tasks(bundle, args.suite or required, args.limit)
    if adaptive and any(sum(t["suite"] == suite for t in tasks) != 15 for suite in required):
        raise InfrastructureError("Incomplete 15-task adaptive cohort; prepare the trusted datasets.")
    lock = (args.campaign.resolve().parent if args.campaign else args.hardware_output.resolve()) / "benchmark.lock"
    with contextlib.ExitStack() as stack:
        if adaptive and not private:
            # Share the historical lock as well, so a V3.7 run cannot overlap.
            # The adaptive campaign must release its lock before this handoff.
            stack.enter_context(exclusive_lock(HERE.parent / "ollama-benchmark-overnight" / "benchmark.lock"))
            if lock != HERE.parent / "ollama-benchmark-adaptive" / "benchmark.lock":
                raise InfrastructureError("Adaptive quality requires the canonical adaptive lock.")
        # Private mode never reaches a network endpoint. The trusted parent
        # must hold the global locks for the entire stdio session.
        if not private:
            stack.enter_context(exclusive_lock(lock))
        stack.enter_context(exclusive_lock(args.output / "quality.lock"))
        require_idle()
        require_memory()
        if adaptive and not private:
            # Direct adaptive handoff also owns Docker containers. The
            # imported helper receives this exact runtime module (including
            # when this file is executed as __main__) for session labeling.
            import verify_swe
            stack.enter_context(verify_swe.control_ownership(
                HERE.parent / "ollama-benchmark-adaptive",
                runtime=sys.modules[__name__], campaign="functional-standalone"))
        if docker("info", "--format", "{{.OSType}}") != "linux":
            raise InfrastructureError("Linux containers are required.")
        images = {}
        for suite in {t["suite"] for t in tasks}:
            if suite in swe.SUITES:
                # No automatic pull or requirement to keep all 105 images installed simultaneously.
                for task in (t for t in tasks if t["suite"]==suite):
                    images[suite+"/"+task["id"]]=task["image_id"]
                continue
            image = {"multipl-e": args.js_image, "multipl-e-java": getattr(args, "java_image", "ollama-quality-java:25"),
                     "multipl-e-typescript": getattr(args, "ts_image", "ollama-quality-typescript:24")}.get(suite, args.python_image)
            if suite in EXERCISE_SUITES:
                image = getattr(args, "java_image", "ollama-quality-java:25") if exercise.SUITES[suite] == "java" else getattr(args, "exercise_node_image", "ollama-quality-exercise-node:24")
            if suite == "exercism-groovy":
                image = getattr(args,"groovy_image","ollama-quality-groovy:4.0.24")
            if suite in godot.SUITES:
                image = getattr(args,"godot_image","ollama-quality-godot:4.7.2")
            if suite == gradle_fixtures.SUITE:
                image = getattr(args,"gradle_image","ollama-quality-gradle:9.1.0")
            images[suite] = image_id(image)
        model_digest = installed_digest(args.model)
        options, provenance = settings(args, model_digest)
        version = api("/api/version").get("version")
        if not version:
            raise InfrastructureError("Ollama version unavailable.")
        if adaptive and version != provenance["ollama"]:
            raise InfrastructureError("Ollama version changed since qualification.")
        capabilities = api("/api/show", {"model": args.model}).get("capabilities", [])
        if not isinstance(capabilities, list):
            raise InfrastructureError("Invalid model capabilities.")
        code_hashes = evaluator_code_hashes(HERE)
        hardware = {}
        if args.campaign:
            hardware_file = args.campaign / "hardware.json"
            if not hardware_file.is_file():
                raise InfrastructureError("Hardware inventory is required for linked functional results.")
            inventory = json.loads(hardware_file.read_text(encoding="utf-8-sig"))
            hardware = {key: inventory.get(key) for key in ("CPU", "GPU", "RamBytes", "OS")}
            hardware["DedicatedGPU"] = [{key: row.get(key) for key in ("Name", "DedicatedGiB", "DriverVersion", "Source")}
                                         for row in inventory.get("DedicatedGPU", [])]
        manifest = {"schema": 1, "protocol": "functional-adaptive-v2" if adaptive else "functional-subset-v1", "model": args.model, "digest": model_digest,
                    "ollama": version, "options": options, "thinking_disabled": "thinking" in capabilities,
                    "bundle_sha256": bundle["sha256"], "selected": [(t["suite"], t["id"]) for t in tasks],
                    "images": images, "source": provenance, "code_hashes": code_hashes,
                    "host": {"system": platform.system(), "release": platform.release(),
                             "machine": platform.machine(), "processor": platform.processor(), "logical_cpus": os.cpu_count(),
                             "local_host_hash": hashlib.sha256(platform.node().encode()).hexdigest()},
                    "hardware_inventory": hardware,
                    "generation_timeout": args.generation_timeout, "evaluation_timeout": args.evaluation_timeout,
                    "memory_policy": {"reserve_gib": RAM_RESERVE_GIB, "emergency_gib": RAM_EMERGENCY_GIB,
                                      "evaluator_budget_gib": EVALUATOR_BUDGET_GIB, "gradle_evaluator_budget_gib": GRADLE_EVALUATOR_BUDGET_GIB,
                                      "gradle_evaluation_min_seconds": GRADLE_EVALUATION_MIN_SECONDS,
                                      "swe_evaluator_budget_gib":swe.BUDGET_GIB,"swe_evaluation_min_seconds":swe.MIN_TIMEOUT}}
        if adaptive:
            manifest["adaptive_quality_policy"] = adaptive_policy.POLICY
        campaign = args.output / digest(manifest)
        campaign.mkdir(parents=True, exist_ok=True)
        write_json(campaign / "manifest.json", manifest)
        records = {}
        deadline = private_deadline if private else time.monotonic() + args.hours * 3600
        def save_summary():
            write_json(campaign / "summary.json", {"manifest": manifest, "results": summarize(tasks, records, adaptive=bool(adaptive))})
        for task in tasks:
            identity = (task["suite"], task["id"])
            key = digest({"manifest": digest(manifest), "task": task})
            path = campaign / (key + ".json")
            if path.exists():
                row = json.loads(path.read_text(encoding="utf-8"))
                if (row.get("key") != key or row.get("status") not in TERMINAL or
                        row.get("suite") != task["suite"] or row.get("task_id") != task["id"]):
                    raise InfrastructureError("Invalid checkpoint; preserve and inspect " + str(path))
                records[identity] = row
        save_summary()
        if adaptive:
            result = adaptive_batches(tasks, records, campaign, manifest, args, options, model_digest,
                                      capabilities, images, deadline, save_summary)
            print("Results:", campaign / "summary.json")
            if private:
                summary_path = campaign / "summary.json"
                write_json(args.private_result, {"schema": 1, "admission_sha256": provenance["admission_sha256"],
                           "run": campaign.name, "summary_sha256": hashlib.sha256(summary_path.read_bytes()).hexdigest(),
                           "exit_code": result, "cohort_profile": profile})
            return result
        for task in tasks:
            identity = (task["suite"], task["id"])
            if identity in records:
                continue
            remaining = deadline - time.monotonic()
            if remaining < args.generation_timeout + evaluation_timeout(args,task) + 90:
                print("Session budget reached; rerun the same command to resume.")
                break
            require_idle()
            require_memory()
            if installed_digest(args.model) != model_digest:
                raise InfrastructureError("Model identity changed.")
            generated = generate(task, args.model, options, "thinking" in capabilities, args.generation_timeout)
            # Never evaluate code while the inference model is still loaded.
            for _ in range(20):
                if api("/api/ps").get("models") == []:
                    break
                time.sleep(0.5)
            require_idle()
            require_memory()
            if installed_digest(args.model) != model_digest:
                raise InfrastructureError("Model identity changed after generation.")
            code = extract_code(task, generated["answer"])
            if code is None or generated["done_reason"] != "stop":
                result = {"status": "INVALID_OUTPUT"}
            else:
                require_memory(evaluator_budget(task))
                result = evaluate(task, code, evaluation_image(task,images), evaluation_timeout(args,task))
                require_memory()  # do not continue until reserve is recovered
            key = digest({"manifest": digest(manifest), "task": task})
            row = {"key": key, "suite": task["suite"], "task_id": task["id"],
                   "generation": generated, **result}
            write_json(campaign / (key + ".json"), row)
            records[identity] = row
            save_summary()
            print(f"{task['suite']} | {task['id']} | {row['status']}", flush=True)
        print("Results:", campaign / "summary.json")
        return 0 if len(records) == len(tasks) else 2


def main():
    global _PRIVATE_BROKER, _PRIVATE_SANDBOX_SESSION
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", required=True, help="Exact installed model tag")
    p.add_argument("--tasks", type=Path, default=Path("quality-data/tasks.json"))
    p.add_argument("--suite", action="append", choices=ALL_SUITES)
    p.add_argument("--limit", type=int, help="Tasks per suite; adaptive 15, legacy 5; legacy 0 selects all")
    p.add_argument("--adaptive-admission", type=Path, help="Trusted local V3.8 qualification evidence")
    p.add_argument("--private-broker", action="store_true", help=argparse.SUPPRESS)
    p.add_argument("--private-result", type=Path, help=argparse.SUPPRESS)
    p.add_argument("--private-deadline-epoch", type=int, help=argparse.SUPPRESS)
    p.add_argument("--campaign", type=Path, help="Completed hardware run directory")
    p.add_argument("--hardware-output", type=Path, default=Path("ollama-benchmark-overnight"))
    p.add_argument("--output", type=Path, default=Path("quality-results"))
    p.add_argument("--python-image", default="ollama-quality-evalplus:0.3.1")
    p.add_argument("--js-image", default="node:24-bookworm-slim")
    p.add_argument("--java-image", default="ollama-quality-java:25")
    p.add_argument("--ts-image", default="ollama-quality-typescript:24")
    p.add_argument("--exercise-node-image", default="ollama-quality-exercise-node:24")
    p.add_argument("--gradle-image", default="ollama-quality-gradle:9.1.0")
    p.add_argument("--groovy-image", default="ollama-quality-groovy:4.0.24")
    p.add_argument("--godot-image", default="ollama-quality-godot:4.7.2")
    p.add_argument("--ctx", type=int)
    p.add_argument("--gpu", type=int)
    p.add_argument("--threads", type=int)
    p.add_argument("--batch", type=int)
    p.add_argument("--generation-timeout", type=int, default=420)
    p.add_argument("--evaluation-timeout", type=int, default=120)
    p.add_argument("--hours", type=float, default=12)
    args = p.parse_args()
    if args.limit is None:
        args.limit = 15 if args.adaptive_admission else 5
    if args.adaptive_admission:
        args.hardware_output = HERE.parent / "ollama-benchmark-adaptive"
    if (args.limit < 0 or args.suite and len(set(args.suite)) != len(args.suite)
            or args.ctx is not None and args.ctx < 2048 or args.gpu is not None and args.gpu < -1
            or args.threads is not None and args.threads < 0 or args.batch is not None and args.batch < 0
            or not 1 <= args.generation_timeout <= 1800 or not 1 <= args.evaluation_timeout <= 600
            or not 0 < args.hours <= 12):
        p.error("Invalid limits or repeated suite.")
    original_stdout = sys.stdout
    if (args.private_result or args.private_deadline_epoch is not None) and not args.private_broker:
        p.error("Private result/deadline requires broker mode.")
    if args.private_broker:
        if (not args.adaptive_admission or not args.private_result or args.private_deadline_epoch is None
                or not 0 < args.private_deadline_epoch - time.time() <= 12 * 3600):
            p.error("Private broker requires adaptive admission, result receipt and valid absolute deadline.")
        match = re.fullmatch(r"invocation-([a-f0-9]{32})\.json", args.private_result.name)
        if not match:
            p.error("Private result requires the parent's unique invocation identity.")
        _PRIVATE_SANDBOX_SESSION = match.group(1)
        _PRIVATE_BROKER = private_replay.Broker(sys.stdin.buffer, original_stdout.buffer)
        # Protocol frames alone use stdout. Human-readable output goes to stderr.
        sys.stdout = sys.stderr
    try:
        return run(args)
    except (InfrastructureError, private_replay.BrokerError, ValueError, OSError, KeyError) as exc:
        print("Stopped safely; completed checkpoints are preserved:", exc, file=sys.stderr)
        return 1
    finally:
        sys.stdout = original_stdout
        _PRIVATE_BROKER = None
        _PRIVATE_SANDBOX_SESSION = None


if __name__ == "__main__":
    sys.exit(main())
