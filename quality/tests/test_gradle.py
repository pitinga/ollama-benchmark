import os
from pathlib import Path
import sys
import unittest
from types import SimpleNamespace
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import gradle_fixtures as gradle
import run

class GradleTests(unittest.TestCase):
    def test_fixtures_and_resource_policy(self):
        tasks=gradle.tasks()
        self.assertEqual(len(tasks),15)
        self.assertEqual(sum(t["dsl"]=="kotlin" for t in tasks),3)
        for task in tasks:
            gradle.validate(task)
            self.assertNotIn(task["reference"],run.make_prompt(task))
            self.assertIn(task["prompt"],run.make_prompt(task))
            args=run.sandbox_args("sha256:"+"a"*64,task,"test")
            for flag in ("--pull=never","--network=none","--read-only","--memory=1536m","--memory-swap=1536m","--user=65534:65534"):
                self.assertIn(flag,args)
            self.assertEqual(run.evaluator_budget(task),2)
            self.assertEqual(run.evaluation_timeout(SimpleNamespace(evaluation_timeout=120),task),240)
        invalid=dict(tasks[0],steps=[{"args":["help"],"write":{"../escape":"bad"}}])
        with self.assertRaises(ValueError):
            gradle.validate(invalid)

    @unittest.skipUnless(os.environ.get("RUN_GRADLE_TESTS")=="1","Gradle Docker opt-in")
    def test_all_reference_and_negative_controls(self):
        image=run.image_id("ollama-quality-gradle:9.1.0")
        for task in gradle.tasks():
            with self.subTest(id=task["id"]):
                self.assertEqual(run.evaluate(task,task["reference"],image,240)["status"],"PASS")
                self.assertEqual(run.evaluate(task,"// empty candidate\n",image,240)["status"],"FAIL")
