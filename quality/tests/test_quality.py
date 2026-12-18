import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import prepare
import run

IMAGE = "sha256:" + "a" * 64
EVAL = {
    "id": "HumanEval/synthetic", "suite": "evalplus", "language": "python",
    "source": {"package": "0.3.1", "dataset": "synthetic"},
    "prompt": "def inc(x):\n    \"\"\"Return x plus one.\"\"\"\n",
    "problem": {
        "task_id": "HumanEval/synthetic", "prompt": "def inc(x):\n    \"\"\"Return x plus one.\"\"\"\n",
        "canonical_solution": "    return x + 1\n", "entry_point": "inc", "atol": 0,
        "base_input": [[1], [2]], "plus_input": [[0], [-3]],
    },
}
AIDER = {
    "id": "synthetic", "suite": "aider-polyglot", "language": "python",
    "source": {"revision": "a" * 40}, "prompt": "Return x plus one.",
    "stub": "def inc(x):\n    pass\n", "module": "increment",
    "tests": "import unittest\nfrom increment import inc\nclass Check(unittest.TestCase):\n"
             "    def test_inc(self):\n        self.assertEqual(inc(2), 3)\n",
}
MULTI = {
    "id": "synthetic-js", "suite": "multipl-e", "language": "javascript",
    "source": {"revision": "b" * 40}, "prompt": "function inc(x) {\n",
    "tests": "}\nconst assert = require('node:assert/strict');\nassert.equal(inc(2), 3);",
    "stop_tokens": ["\n}"],
}
TASKS = [EVAL, AIDER, MULTI]


class QualityTests(unittest.TestCase):
    def test_bundle_tamper_and_duplicates(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "tasks.json"
            bundle = {"schema": 1, "tasks": TASKS}
            bundle["sha256"] = prepare.digest(bundle)
            prepare.write_json(path, bundle)
            self.assertEqual(run.load_bundle(path)["sha256"], bundle["sha256"])
            bundle["schema"] = 2
            prepare.write_json(path, bundle)
            with self.assertRaises(ValueError):
                run.load_bundle(path)
            bundle = {"schema": 1, "tasks": [AIDER, AIDER]}
            bundle["sha256"] = prepare.digest(bundle)
            prepare.write_json(path, bundle)
            with self.assertRaises(ValueError):
                run.load_bundle(path)

    def test_selection_order_and_missing_suite(self):
        bundle = {"tasks": TASKS}
        self.assertEqual(run.select_tasks(bundle, run.SUITES, 1), TASKS)
        self.assertEqual(run.select_tasks(bundle, ["multipl-e"], 0), [MULTI])
        with self.assertRaises(ValueError):
            run.select_tasks({"tasks": [AIDER]}, ["evalplus"], 1)

    def test_prompts_do_not_include_private_tests_or_oracles(self):
        for task in TASKS:
            prompt = run.make_prompt(task)
            self.assertIn(task["prompt"], prompt)
            self.assertNotIn(task.get("tests", "canonical_solution"), prompt)
        self.assertNotIn(EVAL["problem"]["canonical_solution"], run.make_prompt(EVAL))

    def test_extract_code_and_stop_tokens(self):
        fence = chr(96) * 3
        self.assertEqual(run.extract_code(AIDER, fence + "python\nx=1\n" + fence), "x=1")
        self.assertEqual(run.extract_code(MULTI, "return x+1;\n}\nignored"), "return x+1;")
        self.assertIsNone(run.extract_code(AIDER, ""))
        self.assertIsNone(run.extract_code(AIDER, "x" * 300000))

    def test_v38_memory_boundaries_and_evaluator_budget(self):
        for available, extra in ((1.0, 0.0), (2.0, 1.0), (3.0, 1.0)):
            with patch.object(run, "free_gib", return_value=available):
                run.require_memory(extra)
        for available, extra in ((1.0 - 2**-30, 0.0), (2.0 - 2**-30, 1.0)):
            with patch.object(run, "free_gib", return_value=available):
                with self.assertRaises(run.InfrastructureError):
                    run.require_memory(extra)
        with patch.object(run, "free_gib", return_value=0.5):
            run.guard_emergency_memory()
        with patch.object(run, "free_gib", return_value=0.5 - 2**-30):
            with self.assertRaises(run.InfrastructureError):
                run.guard_emergency_memory()

    def test_sandbox_policy(self):
        args = run.sandbox_args(IMAGE, AIDER, "test")
        for value in ("--network=none", "--read-only", "--cap-drop=ALL", "--user=65534:65534",
                      "--security-opt=no-new-privileges", "--memory=768m", "--memory-swap=768m",
                      "--cpus=1", "--pids-limit=64", "--pull=never", "--log-driver=none"):
            self.assertIn(value, args)
        for forbidden in ("--privileged", "-v", "--volume", "--mount", "--pid=host", "--network=host"):
            self.assertNotIn(forbidden, args)
        self.assertEqual(run.sandbox_args(IMAGE, MULTI, "test")[-4], "node")
        with self.assertRaises(ValueError):
            run.sandbox_args("latest", AIDER, "test")

    def test_summary_partial_and_denominator(self):
        extra = dict(AIDER, id="second")
        report = run.summarize([AIDER, extra], {("aider-polyglot", AIDER["id"]): {"status": "PASS"}})
        self.assertIsNone(report["aider-polyglot"]["pass_at_1"])
        rows = {("aider-polyglot", AIDER["id"]): {"status": "PASS"},
                ("aider-polyglot", extra["id"]): {"status": "EVAL_TIMEOUT"}}
        self.assertEqual(run.summarize([AIDER, extra], rows)["aider-polyglot"]["pass_at_1"], .5)

    def test_generation_options_and_truncated_response(self):
        reply = {"done": True, "done_reason": "length", "response": "return x + 1;"}
        with patch.object(run, "guarded_generate_request", return_value=reply) as request:
            result = run.generate(MULTI, "test:1b", {"num_ctx": 8192}, True, 30)
            payload = request.call_args.args[0]
            self.assertTrue(payload["raw"])
            self.assertFalse(payload["think"])
            self.assertEqual(payload["keep_alive"], 0)
            self.assertEqual(payload["options"]["stop"], MULTI["stop_tokens"])
            self.assertNotIn(MULTI["tests"], payload["prompt"])
            self.assertEqual(result["done_reason"], "length")

    def test_no_score_for_api_failure(self):
        with patch.object(run, "guarded_generate_request", return_value={"done": False}):
            with self.assertRaises(run.InfrastructureError):
                run.generate(AIDER, "test:1b", {}, False, 30)

    def test_private_sandbox_has_exact_owner_label(self):
        with patch.object(run, "_PRIVATE_SANDBOX_SESSION", "a" * 32):
            args = run.sandbox_args(IMAGE, AIDER, "test")
            self.assertEqual(args[args.index("--label")+1],
                             "ollama-benchmark.functional-session=" + "a" * 32)
        with patch.object(run, "_PRIVATE_SANDBOX_SESSION", "invalid"):
            with self.assertRaises(run.InfrastructureError):
                run.sandbox_args(IMAGE, AIDER, "test")

    def test_container_cleanup_even_on_error(self):
        def fake(*args, **kwargs):
            if args[0] == "create":
                fake.name=args[args.index("--name")+1]
                return "c" * 64
            if args[0] == "ps":
                self.assertIn("--no-trunc",args)
                return "" if fake.removed else "c" * 64
            if args[0] == "inspect":
                return json.dumps({"Id":"c"*64,"Name":"/"+fake.name,"Image":IMAGE,
                    "Config":{"Labels":{"ollama-benchmark.evaluation-name":fake.name}}})
            if args[0] == "rm":
                self.assertEqual(args[-1],"c"*64)
                fake.removed = True
                return ""
            raise AssertionError(args)
        fake.removed = False
        with patch.object(run, "docker", side_effect=fake), patch.object(run, "bounded_attach",
                return_value=({"status": "HARNESS_ERROR"}, None)):
            with self.assertRaises(run.InfrastructureError):
                run.evaluate(AIDER, "x=1", IMAGE)
        self.assertTrue(fake.removed)

    def test_cleanup_refuses_foreign_container_or_changed_identity(self):
        name="ollama-quality-"+"a"*32
        ident="c"*64
        data={"Id":ident,"Name":"/"+name,"Image":IMAGE,
              "Config":{"Labels":{"ollama-benchmark.evaluation-name":name}}}
        for altered in (dict(data,Image="sha256:"+"e"*64),
                        dict(data,Name="/other"),
                        dict(data,Config={"Labels":{}})):
            with patch.object(run,"docker",side_effect=[ident,json.dumps(altered)]) as command:
                with self.assertRaises(run.InfrastructureError):
                    run.cleanup_evaluation(name,IMAGE,ident)
                self.assertEqual(command.call_count,2)
                self.assertNotIn("rm",[c.args[0] for c in command.call_args_list])
        with patch.object(run,"docker",side_effect=[ident]) as command:
            with self.assertRaises(run.InfrastructureError):
                run.cleanup_evaluation(name,IMAGE,"d"*64)
            command.assert_called_once()
        with patch.object(run,"docker",side_effect=[ident,json.dumps(data),"",""]) as command:
            run.cleanup_evaluation(name,IMAGE,None)
            self.assertIn(unittest.mock.call("rm","-f",ident),command.call_args_list)

    def test_model_identity_and_idle(self):
        with patch.object(run, "api", return_value={"models": [{"name": "other:1b", "digest": "x"}]}):
            with self.assertRaises(run.InfrastructureError):
                run.installed_digest("test:1b")
            with self.assertRaises(run.InfrastructureError):
                run.require_idle()

    def test_aider_import_reads_committed_files_only(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            directory = root / "python/exercises/practice/sample"
            (directory / ".docs").mkdir(parents=True)
            (directory / ".docs/instructions.md").write_text("Implement inc", encoding="utf-8")
            (directory / ".docs/instructions.append.md").write_text("Extra requirement", encoding="utf-8")
            (directory / "sample.py").write_text(AIDER["stub"], encoding="utf-8")
            (directory / "sample_test.py").write_text(AIDER["tests"], encoding="utf-8")
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            for command in (["add", "."], ["-c", "user.name=CI", "-c", "user.email=ci@example.invalid",
                                             "commit", "-qm", "fixture"]):
                subprocess.run(["git", "-C", str(root), *command], check=True)
            revision = prepare.git_text(root, "rev-parse", "HEAD").strip()
            (directory / "sample.py").write_text("PRIVATE WORKING COPY", encoding="utf-8")
            rows = prepare.aider_tasks(root, revision)
            self.assertEqual(len(rows), 1)
            self.assertIn("Extra requirement", rows[0]["prompt"])
            self.assertNotIn("PRIVATE", rows[0]["stub"])

    def test_adaptive_admission_exact_settings_and_gate(self):
        from copy import deepcopy
        model_digest = "a" * 64
        q = {"Name": "mock:1b", "Digest": model_digest, "QualityEligible": True,
             "QualityContext": 16384, "MaximumQualifiedContext": 16384, "Prune": False,
             "ContextResults": [], "Probes": [], "Measurements": []}
        for ctx in (2048, 4096, 8192, 16384):
            p = {"Id": str(ctx), "Gpu": -1, "Threads": 6, "Context": ctx, "Batch": 256,
                 "Kind": "Screen" if ctx == 2048 else "Context", "InputTarget": 512 if ctx == 2048 else int(ctx * 0.65),
                 "OutputTarget": 64 if ctx == 2048 else 192, "Repeats": 2, "Retrieval": ctx != 2048, "Thinking": False}
            q["Probes"].append(p)
            q["ContextResults"].append({"Context": ctx, "Outcome": "QUALIFIED", "BestSettings": p})
            q["Measurements"].append({"Id": str(ctx), "Context": ctx, "Status": "OK", "Stable": True,
                                      "RetrievalPassed": True, "Samples": [
                                          {"Status": "OK", "DoneReason": "length", "Rate": 10,
                                           "InputTokens": p["InputTarget"], "OutputTokens": p["OutputTarget"]} for _ in range(2)]})
        q["QualitySettings"] = q["Probes"][-1]
        admission = {"schema": 1, "protocol": "3.8", "ollama": "0.40.21", "qualification": q}
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "admission.json"
            args = argparse.Namespace(adaptive_admission=path, model="mock:1b", campaign=None,
                                      ctx=None, gpu=None, threads=None, batch=None)
            prepare.write_json(path, admission)
            opts, source = run.settings(args, "sha256:" + model_digest)
            self.assertEqual(opts["num_ctx"], 16384)
            self.assertEqual(opts["num_batch"], 256)
            self.assertEqual(source["qualified_context"], 16384)
            args.ctx = 8192
            with self.assertRaises(run.InfrastructureError):
                run.settings(args, model_digest)
            args.ctx = None
            with self.assertRaises(run.InfrastructureError):
                run.settings(args, "b" * 64)
            for mutation in ("speed", "retrieval", "missing_rung", "quality_settings"):
                bad = deepcopy(admission)
                v = bad["qualification"]
                if mutation == "speed":
                    v["Measurements"][-1]["Samples"][0]["Rate"] = 9.99
                elif mutation == "retrieval":
                    v["Measurements"][-1]["RetrievalPassed"] = False
                elif mutation == "missing_rung":
                    v["ContextResults"].pop(1)
                else:
                    v["QualitySettings"] = deepcopy(v["QualitySettings"])
                    v["QualitySettings"]["Batch"] = 512
                prepare.write_json(path, bad)
                with self.assertRaises(run.InfrastructureError):
                    run.settings(args, model_digest)

    def test_resume_full_runner_with_mocked_services(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bundle = {"schema": 1, "tasks": TASKS}
            bundle["sha256"] = prepare.digest(bundle)
            prepare.write_json(root / "tasks.json", bundle)
            args = argparse.Namespace(tasks=root / "tasks.json", suite=None, limit=1,
                                      campaign=None, hardware_output=root / "hardware", output=root / "results",
                                      model="mock:1b", ctx=None, gpu=None, threads=None, batch=None,
                                      generation_timeout=30, evaluation_timeout=30, hours=1,
                                      python_image="mock", js_image="mock")
            def fake_api(path, *a, **kw):
                return {"/api/tags": {"models": [{"name": "mock:1b", "digest": "digest"}]},
                        "/api/ps": {"models": []}, "/api/version": {"version": "mock"},
                        "/api/show": {"capabilities": []}}[path]
            with patch.object(run, "api", side_effect=fake_api), patch.object(run, "free_gib", return_value=8), \
                 patch.object(run, "docker", return_value="linux"), patch.object(run, "image_id", return_value=IMAGE), \
                 patch.object(run, "generate", return_value={"answer": "return x+1;", "done_reason": "stop"}) as gen, \
                 patch.object(run, "evaluate", return_value={"status": "PASS"}) as evaluate:
                self.assertEqual(run.run(args), 0)
                self.assertEqual(gen.call_count, 3)
                self.assertEqual(evaluate.call_count, 3)
                self.assertEqual(run.run(args), 0)
                self.assertEqual(gen.call_count, 3)
                summaries = list(args.output.glob("*/summary.json"))
                self.assertEqual(len(summaries), 1)
                self.assertTrue(all(r["pass_at_1"] == 1 for r in
                                    json.loads(summaries[0].read_text())["results"].values()))


@unittest.skipUnless(os.environ.get("RUN_DOCKER_TESTS") == "1", "Docker smoke tests explicitly enabled")
class DockerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.python_image = run.image_id("ollama-quality-evalplus:0.3.1")
        cls.js_image = run.image_id("node:24-bookworm-slim")

    def test_evalplus_base_and_plus(self):
        correct = run.evaluate(EVAL, "def inc(x):\n    return x + 1\n", self.python_image)
        self.assertEqual(correct, {"status": "PASS", "base_pass": True, "plus_pass": True})
        wrong = run.evaluate(EVAL, "def inc(x):\n    return x+1 if x>0 else 99\n", self.python_image)
        self.assertEqual(wrong, {"status": "FAIL", "base_pass": True, "plus_pass": False})

    def test_aider_positive_and_negative(self):
        self.assertEqual(run.evaluate(AIDER, "def inc(x):\n    return x+1", self.python_image)["status"], "PASS")
        self.assertEqual(run.evaluate(AIDER, "def inc(x):\n    return 0", self.python_image)["status"], "FAIL")

    def test_multipl_e_positive_and_negative(self):
        self.assertEqual(run.evaluate(MULTI, "return x+1;", self.js_image)["status"], "PASS")
        self.assertEqual(run.evaluate(MULTI, "return 0;", self.js_image)["status"], "FAIL")

    def test_read_only_root_and_no_host_socket(self):
        solution = ("def inc(x):\n"
                    "    import os\n"
                    "    assert os.getuid() != 0\n"
                    "    assert not os.path.exists('/var/run/docker.sock')\n"
                    "    try:\n        open('/probe.txt','w').close()\n"
                    "    except OSError:\n        return x+1\n"
                    "    return 0\n")
        self.assertEqual(run.evaluate(AIDER, solution, self.python_image)["status"], "PASS")

    def test_hard_wall_timeout_cleanup(self):
        self.assertEqual(run.evaluate(MULTI, "while(true) {}", self.js_image, timeout=3)["status"], "EVAL_TIMEOUT")
        self.assertEqual(run.docker("ps", "-aq", "--filter", "name=ollama-quality-"), "")


if __name__ == "__main__":
    unittest.main()
