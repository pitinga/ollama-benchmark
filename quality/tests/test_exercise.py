import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import exercise
import run

def fixture(suite,lang):
    if lang=="java":
        return {"suite":suite,"language":lang,"id":"fixture","source":{},"prompt":"Implement add.",
                "solution_path":"src/main/java/Add.java","stub":"class Add { int add(int x){return 0;} }",
                "test_files":{"src/test/java/AddTest.java":"import org.junit.jupiter.api.Test; import static org.junit.jupiter.api.Assertions.*; class AddTest { @Test void works(){ assertEquals(3,new Add().add(2)); } }"},
                "reference":"class Add { int add(int x){return x+1;} }"}
    if lang=="groovy":
        return {"suite":suite,"language":lang,"id":"fixture","source":{},"prompt":"Implement add.",
                "solution_path":"src/main/groovy/Add.groovy","stub":"class Add { int add(int x){0} }",
                "test_files":{"src/test/groovy/AddSpec.groovy":"import spock.lang.Specification\nclass AddSpec extends Specification { def 'adds one'() { expect: new Add().add(2)==3 } }"},
                "reference":"class Add { int add(int x){x+1} }"}
    ext=".ts" if lang=="typescript" else ".js"
    stub="export function add(x"+(": number" if lang=="typescript" else "")+") { return 0; }"
    return {"suite":suite,"language":lang,"id":"fixture","source":{},"prompt":"Implement add.",
            "solution_path":"add"+ext,"stub":stub,
            "test_files":{"add.test"+ext:"import {add} from './add'; test('works',()=>expect(add(2)).toBe(3));"},
            "reference":stub.replace("return 0","return x+1")}

class ExerciseTests(unittest.TestCase):
    def test_validation_and_prompt(self):
        for suite,lang in exercise.SUITES.items():
            task=fixture(suite,lang)
            exercise.validate(task)
            prompt=run.make_prompt(task)
            self.assertNotIn(task["reference"],prompt)
            self.assertNotIn(next(iter(task["test_files"].values())),prompt)
            with self.assertRaises(ValueError):
                exercise.validate(dict(task,solution_path="../escape"+exercise.EXTENSIONS[lang]))

    def test_enable_learning_tests(self):
        self.assertEqual(exercise.enabled_tests('  @Disabled("Remove to run test")\n@Test','java'),'@Test')
        self.assertEqual(exercise.enabled_tests("xtest('a',()=>{});","javascript"),"test('a',()=>{});")

        self.assertEqual(exercise.enabled_tests("  @Ignore\nclass X {}","groovy"),"class X {}")

    @unittest.skipUnless(os.environ.get("RUN_DOCKER_TESTS")=="1","Docker opt-in")
    def test_exercise_sandbox_controls(self):
        for suite,lang in (("aider-java","java"),("aider-javascript","javascript"),("exercism-typescript","typescript"),("exercism-groovy","groovy")):
            with self.subTest(suite=suite):
                task=fixture(suite,lang)
                image=run.image_id({"java":"ollama-quality-java:25","groovy":"ollama-quality-groovy:4.0.24"}.get(lang,"ollama-quality-exercise-node:24"))
                self.assertEqual(run.evaluate(task,task["reference"],image)["status"],"PASS")
                self.assertEqual(run.evaluate(task,task["stub"],image)["status"],"FAIL")
