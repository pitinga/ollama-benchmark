import os
from pathlib import Path
import sys
import unittest
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import godot
import run
class GodotTests(unittest.TestCase):
    def test_assets_and_no_oracle_prompt(self):
        tasks=godot.all_tasks()
        self.assertEqual(len(tasks),30)
        for task in tasks:
            godot.validate(task)
            self.assertNotIn(task["check"],run.make_prompt(task))
            self.assertNotIn(task["reference"],run.make_prompt(task))
    @unittest.skipUnless(os.environ.get("RUN_DOCKER_TESTS")=="1","Docker opt-in")
    def test_all_godot_controls(self):
        image=run.image_id("ollama-quality-godot:4.7.2")
        for task in godot.all_tasks():
            with self.subTest(id=task["id"],suite=task["suite"]):
                self.assertEqual(run.evaluate(task,task["reference"],image,120)["status"],"PASS")
                self.assertNotEqual(run.evaluate(task,"extends Node\n",image,120)["status"],"PASS")
