
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import prepare
import run
from test_quality import EVAL, TASKS

JAVA = {"id": "synthetic-java", "suite": "multipl-e-java", "language": "java",
        "source": {"revision": "a"*40}, "prompt": "class Problem { static int inc(int x) {\n",
        "tests": "}\npublic static void main(String[] args) { assert inc(2) == 3; }\n}",
        "stop_tokens": ["\n    }\n"]}
TS = {"id": "synthetic-ts", "suite": "multipl-e-typescript", "language": "typescript",
      "source": {"revision": "a"*40}, "prompt": "declare var require: any;\nconst assert = require('node:assert');\nfunction inc(x: number): number {\n",
      "tests": "}\nassert.equal(inc(2),3);", "stop_tokens": ["\n}"]}
MBPP = {**EVAL, "id": "Mbpp/999", "suite": "evalplus-mbpp", "problem": {**EVAL["problem"], "task_id": "Mbpp/999"}}


class ExpandedTests(unittest.TestCase):
    def test_bundle_and_routing(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "tasks.json"
            bundle = {"schema": 1, "cohort_profile": "expanded-v1", "tasks": TASKS+[MBPP,JAVA,TS]}
            bundle["sha256"] = prepare.digest(bundle)
            prepare.write_json(path, bundle)
            loaded = run.load_bundle(path)
            self.assertEqual(len(run.select_tasks(loaded, run.EXPANDED_SUITES, 1)), 6)
        for task in (JAVA,TS):
            self.assertEqual(run.make_prompt(task), task["prompt"])
            self.assertEqual(run.extract_code(task, task["prompt"]+"return x+1;"), "return x+1;")
            args = run.sandbox_args("sha256:"+"a"*64, task, "test")
            self.assertIn("--network=none", args)
            self.assertIn("node" if task is TS else "python3", args)
        self.assertEqual(len(run.summarize([JAVA,TS,MBPP], {})), 3)

    def test_multipl_e_language_configs(self):
        import types
        def loader(dataset, config, **kwargs):
            lang = config.split("-")[-1]
            return [{"language": lang, "name": "one", "prompt": "prefix", "tests": "suffix", "stop_tokens": []}]
        with patch.dict(sys.modules, {"datasets": types.SimpleNamespace(load_dataset=loader)}):
            self.assertEqual(prepare.multiple_tasks("b"*40, "java")[0]["suite"], "multipl-e-java")
            self.assertEqual(prepare.multiple_tasks("b"*40, "ts")[0]["language"], "typescript")

    @unittest.skipUnless(os.environ.get("RUN_DOCKER_TESTS") == "1", "Docker opt-in")
    def test_real_sandbox_positive_and_negative_controls(self):
        for task, image, good, bad in (
            (JAVA, "ollama-quality-java:25", "return x+1;", "return x-1;"),
            (TS, "ollama-quality-typescript:24", "return x+1;", "return x-1;"),
            (MBPP, "ollama-quality-evalplus:0.3.1", "def inc(x): return x+1", "def inc(x): return x-1"),
        ):
            with self.subTest(suite=task["suite"]):
                ident=run.image_id(image)
                self.assertEqual(run.evaluate(task,good,ident)["status"],"PASS")
                self.assertEqual(run.evaluate(task,bad,ident)["status"],"FAIL")
