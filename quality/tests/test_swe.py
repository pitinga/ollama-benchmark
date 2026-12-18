import json
import os
from pathlib import Path
import sys
import tempfile
import subprocess
import time
import uuid
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import run
import swe
import swe_catalog as cat
import verify_swe

BASE="a"*40
IMAGE="sha256:"+"b"*64
PATCH="diff --git a/answer.py b/answer.py\n--- a/answer.py\n+++ b/answer.py\n@@ -1 +1 @@\n-returned = 1\n+returned = 2\n"
TEST_PATCH="diff --git a/test_answer.py b/test_answer.py\nnew file mode 100644\n--- /dev/null\n+++ b/test_answer.py\n@@ -0,0 +1 @@\n+assert True\n"
def normalized(suite="swe-polybench-python"):
    return {"suite":suite,"id":"demo__repo-1","language":suite.rsplit("-",1)[-1],"repo":"demo/repo","pull_number":1,
            "base_commit":BASE,"prompt":"Fix the wrong answer","reference":PATCH,"test_patch":TEST_PATCH,
            "baseline":{"fix":"FAIL","regression":"PASS"},"source":{"dataset":cat.POLY_DATASET if suite.startswith("swe-polybench") else cat.MULTI_DATASET,
            "revision":cat.POLY_REVISION if suite.startswith("swe-polybench") else cat.MULTI_REVISION,"asset_sha256":"c"*64},
            "image_id":IMAGE,"context":{"answer.py":"returned = 1\n"},"editable_paths":["answer.py"]}

class SWETests(unittest.TestCase):
    def test_dataset_normalization_all_seven(self):
        for lang in cat.LANGUAGES:
            row={"language":lang,"repo":"demo/repo","pull_number":"1.0","base_commit":BASE,"problem_statement":"Issue",
                 "patch":PATCH,"test_patch":TEST_PATCH,"P2P":'["regression"]',"F2P":'["fix"]',"instance_id":"demo__repo-1"}
            t=cat.normalize(row,cat.POLY_DATASET,cat.POLY_REVISION,"c"*64,"test.csv")
            self.assertEqual(t["suite"],"swe-polybench-"+lang)
            self.assertEqual(t["baseline"],{"fix":"FAIL","regression":"PASS"})
        for lang,repos in cat.MULTI_REPOS.items():
            org,repo=repos[0].split("/")
            row={"org":org,"repo":repo,"number":1,"base":{"sha":BASE},"title":"PR title","body":"PR description",
                 "resolved_issues":[{"title":"Issue","body":"Fix"}],"fix_patch":PATCH,"test_patch":TEST_PATCH,
                 "p2p_tests":{"regression":{}},"f2p_tests":{"fix":{}},"s2p_tests":{"skip":{}},"n2p_tests":{"new":{}},
                 "instance_id":org+"__"+repo+"-1"}
            t=cat.normalize(row,cat.MULTI_DATASET,cat.MULTI_REVISION,"c"*64,"asset.jsonl",lang)
            self.assertEqual(t["suite"],"multi-swe-bench-"+lang)
            self.assertEqual(t["baseline"]["new"],"MISSING")
            self.assertNotIn("PR description",t["prompt"])

    def test_polybench_python_style_test_names(self):
        self.assertEqual(cat.test_names("['regression', 'fix', 'fix']"),["fix","regression"])
        self.assertEqual(cat.test_names("[]"),[])
        for invalid in ("[1]", "[call()]", "[[1]]", "'plain'"):
            with self.assertRaises(ValueError):
                cat.test_names(invalid)

    def test_controls_and_prompt_separation(self):
        task=normalized()
        swe.validate(task,require_controls=False)
        with self.assertRaises(ValueError):
            swe.validate(task)
        task["controls"]={"identity":swe.key(task),"base":"FAIL","base_transitions_verified":True,"reference":"PASS","expected_tests":2,"base_passed_tests":1,"reference_passed_tests":2}
        swe.validate(task)
        prompt=run.make_prompt(task)
        for secret in (PATCH,TEST_PATCH,"regression"):
            self.assertNotIn(secret,prompt)
        self.assertIn(task["context"]["answer.py"],prompt)
        self.assertIn("--memory=3072m",run.sandbox_args(IMAGE,task,"test"))
        self.assertIn("--network=none",run.sandbox_args(IMAGE,task,"test"))
        self.assertEqual(run.evaluator_budget(task),3.5)
        task["context"]["answer.py"]="changed"
        with self.assertRaises(ValueError):
            swe.validate(task)
        task=normalized()
        task["context"]["tests/test_answer.py"]="bad"
        task["editable_paths"]=["tests/test_answer.py"]
        with self.assertRaises(ValueError):
            swe.validate(task,require_controls=False)

    def test_preflight_requires_baseline_transition_not_just_fail(self):
        task=normalized()
        with patch.object(swe,"inspect_image"),patch.object(run,"require_idle"),patch.object(run,"require_memory"), \
                patch.object(run,"evaluate",side_effect=[{"status":"FAIL","baseline_ok":False,"expected_tests":2,"passed_tests":1}]):
            with self.assertRaises(run.InfrastructureError):
                verify_swe.verify_task(task)
        with patch.object(swe,"inspect_image"),patch.object(run,"require_idle"),patch.object(run,"require_memory"), \
                patch.object(run,"evaluate",side_effect=[{"status":"FAIL","baseline_ok":True,"expected_tests":2,"passed_tests":1},{"status":"PASS","baseline_ok":False,"expected_tests":2,"passed_tests":2}]):
            verified=verify_swe.verify_task(task)
            swe.validate(verified)
            self.assertEqual(verified["controls"]["expected_tests"],2)
            self.assertEqual(verified["controls"]["base_passed_tests"],1)
            self.assertEqual(verified["controls"]["reference_passed_tests"],2)
        with patch.object(swe,"inspect_image"),patch.object(run,"require_idle"),patch.object(run,"require_memory"), \
                patch.object(run,"evaluate",side_effect=[
                    {"status":"FAIL","baseline_ok":True,"expected_tests":2,"passed_tests":1},{"status":"PASS"}]):
            with self.assertRaises(run.InfrastructureError):
                verify_swe.verify_task(normalized())

    def test_control_infrastructure_preserves_phase_and_confirmed_base(self):
        task=normalized()
        base={"status":"FAIL","baseline_ok":True,"expected_tests":2,"passed_tests":1}
        with patch.object(swe,"inspect_image"),patch.object(run,"require_idle"),patch.object(run,"require_memory"), \
                patch.object(run,"evaluate",side_effect=[base,run.InfrastructureError(
                    "Evaluator did not report a valid candidate result: SWE_DEPENDENCY_UNAVAILABLE")]):
            with self.assertRaises(verify_swe.ControlInfrastructure) as caught:
                verify_swe.verify_task(task)
        self.assertEqual(caught.exception.phase,"GOLD")
        self.assertEqual(caught.exception.reason,"SWE_DEPENDENCY_UNAVAILABLE")
        self.assertEqual(caught.exception.base_evidence,base)
        with patch.object(run,"evaluate",side_effect=run.InfrastructureError("private raw output")):
            with self.assertRaises(verify_swe.ControlInfrastructure) as caught:
                verify_swe.evaluate_control(task,"","BASE")
        self.assertEqual(caught.exception.reason,"EVALUATOR_INFRASTRUCTURE")
        self.assertNotIn("private raw",str(caught.exception))

    def test_gold_rejection_preserves_confirmed_base_without_untrusted_reason(self):
        task=normalized()
        base={"status":"FAIL","baseline_ok":True,"expected_tests":2,"passed_tests":1}
        gold={"status":"FAIL","reason":"PATCH_OUTSIDE_REVIEWED_SOURCE"}
        with patch.object(swe,"inspect_image"),patch.object(run,"require_idle"),patch.object(run,"require_memory"), \
                patch.object(run,"evaluate",side_effect=[base,gold]):
            with self.assertRaises(verify_swe.ControlMismatch) as caught:
                verify_swe.verify_task(task)
        self.assertEqual(caught.exception.phase,"GOLD")
        self.assertEqual(caught.exception.base_evidence,base)
        self.assertEqual(caught.exception.evidence,gold)
        self.assertEqual(verify_swe.control_evidence({"status":"FAIL","reason":"untrusted"}),{"status":"FAIL"})

    def test_swe_result_arithmetic_is_fail_closed(self):
        task=normalized()
        base={"status":"FAIL","baseline_ok":True,"expected_tests":2,"passed_tests":1}
        gold={"status":"PASS","baseline_ok":False,"expected_tests":2,"passed_tests":2}
        for result in (base,gold):
            swe.validate_result(task,result,require_counts=True)
        for result in ({"status":"PASS"},dict(gold,passed_tests=1),
                       dict(gold,expected_tests=1),dict(gold,baseline_ok=True),
                       dict(base,passed_tests=0),dict(base,passed_tests=True),
                       dict(base,expected_tests=3),dict(base,status="PASS")):
            with self.assertRaises(ValueError):
                swe.validate_result(task,result,require_counts=True)
        swe.validate_result(task,{"status":"FAIL","reason":"INVALID_PATCH"})
        with self.assertRaises(ValueError):
            swe.validate_result(task,{"status":"FAIL","reason":"INVALID_PATCH"},require_counts=True)

    def test_receipt_counts_fail_closed(self):
        task=normalized()
        receipt={"identity":swe.key(task),"base":"FAIL","base_transitions_verified":True,
                 "reference":"PASS","expected_tests":2,"base_passed_tests":1,"reference_passed_tests":2}
        task["controls"]=receipt
        swe.validate(task)
        for key in ("expected_tests","base_passed_tests","reference_passed_tests"):
            task["controls"]={k:v for k,v in receipt.items() if k!=key}
            with self.assertRaises(ValueError):
                swe.validate(task)
            task["controls"]=dict(receipt,**{key:True})
            with self.assertRaises(ValueError):
                swe.validate(task)
            task["controls"]=dict(receipt,**{key:0})
            with self.assertRaises(ValueError):
                swe.validate(task)

    def test_transition_diagnostics_consistency(self):
        import swe_worker
        task=normalized()
        result=swe_worker.score(task["baseline"],{"fix":"FAIL","regression":"PASS"})
        swe.validate_result(task,result,require_counts=True)
        result["transition_counts"]["FAIL"]["MISSING"]=1
        with self.assertRaises(ValueError):
            swe.validate_result(task,result,require_counts=True)

    def test_existing_controls_exact_catalog_and_no_duplicate(self):
        task=normalized()
        row={k:v for k,v in task.items() if k not in ("image_id","context","editable_paths")}
        ident=(task["suite"],task["id"])
        task["controls"]={"identity":swe.key(task),"base":"FAIL","base_transitions_verified":True,"reference":"PASS","expected_tests":2,"base_passed_tests":1,"reference_passed_tests":2}
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp)/"verified.json"
            def put(tasks):
                value={"schema":1,"tasks":tasks}
                value["sha256"]=cat.digest(value)
                path.write_text(json.dumps(value),encoding="utf-8")
            put([task])
            self.assertEqual(verify_swe.read_existing_controls(path,{ident:row})[ident],task)
            put([task,task])
            with self.assertRaises(ValueError):
                verify_swe.read_existing_controls(path,{ident:row})
            put([task])
            with self.assertRaises(ValueError):
                verify_swe.read_existing_controls(path,{ident:dict(row,prompt="changed")})
            with self.assertRaises(ValueError):
                verify_swe.read_existing_controls(path,{})

    def test_standalone_controls_durable_ownership(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            journal=root/"swe-preparation"/"functional-ownership.json"
            engine="engine-123|linux"
            with patch.object(run,"docker",side_effect=[engine,engine,""]):
                with verify_swe.control_ownership(root):
                    record=json.loads(journal.read_text())
                    self.assertEqual(record["State"],"OWNED_INTENT")
                    self.assertEqual(record["Token"],run._PRIVATE_SANDBOX_SESSION)
                self.assertEqual(json.loads(journal.read_text())["State"],"CLEARED")
                self.assertIsNone(run._PRIVATE_SANDBOX_SESSION)
            with patch.object(run,"docker",side_effect=[engine,engine,"leftover"]):
                with self.assertRaises(run.InfrastructureError):
                    with verify_swe.control_ownership(root):
                        pass
            self.assertEqual(json.loads(journal.read_text())["State"],"OWNED_INTENT")
            self.assertIsNone(run._PRIVATE_SANDBOX_SESSION)
            with patch.object(run,"docker") as command:
                with self.assertRaises(run.InfrastructureError):
                    with verify_swe.control_ownership(root):
                        pass
                command.assert_not_called()

    def test_direct_adaptive_ownership_uses_exact_runtime(self):
        import types
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            journal=root/"functional-standalone"/"functional-ownership.json"
            replies=iter(["engine-123|linux","engine-123|linux",""])
            runtime=types.SimpleNamespace(docker=lambda *args:next(replies),
                                          _PRIVATE_SANDBOX_SESSION=None)
            with verify_swe.control_ownership(root,runtime=runtime,campaign="functional-standalone"):
                record=json.loads(journal.read_text())
                self.assertEqual(record["Token"],runtime._PRIVATE_SANDBOX_SESSION)
                self.assertIsNone(run._PRIVATE_SANDBOX_SESSION)
            self.assertIsNone(runtime._PRIVATE_SANDBOX_SESSION)
            self.assertEqual(json.loads(journal.read_text())["State"],"CLEARED")

    def test_standalone_controls_engine_change_preserves_intent(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            with patch.object(run,"docker",side_effect=["engine-123|linux","engine-456|linux"]):
                with self.assertRaises(run.InfrastructureError):
                    with verify_swe.control_ownership(root):
                        pass
            record=json.loads((root/"swe-preparation"/"functional-ownership.json").read_text())
            self.assertEqual(record["State"],"OWNED_INTENT")

    def test_explicit_hosted_control_environment(self):
        with patch.dict(os.environ,{},clear=True):
            self.assertFalse(verify_swe.hosted_control_environment())
        with patch.dict(os.environ,{"GITHUB_ACTIONS":"true","RUNNER_ENVIRONMENT":"self-hosted"},clear=True):
            self.assertFalse(verify_swe.hosted_control_environment())
        with patch.dict(os.environ,{"GITHUB_ACTIONS":"true","RUNNER_ENVIRONMENT":"github-hosted"},clear=True):
            with patch.object(sys,"platform","win32"):
                self.assertFalse(verify_swe.hosted_control_environment())
            with patch.object(sys,"platform","linux"):
                self.assertTrue(verify_swe.hosted_control_environment())
        task=normalized()
        idle=unittest.mock.Mock()
        with patch.object(swe,"inspect_image"),patch.object(run,"require_idle") as local_idle, \
                patch.object(run,"require_memory"),patch.object(run,"evaluate",side_effect=[
                    {"status":"FAIL","baseline_ok":True,"expected_tests":2,"passed_tests":1},{"status":"PASS","baseline_ok":False,"expected_tests":2,"passed_tests":2}]):
            verify_swe.verify_task(task,idle_check=idle)
            idle.assert_called_once()
            local_idle.assert_not_called()

    def test_reviewed_excerpt_from_exact_committed_blob(self):
        import hashlib
        task=normalized()
        row={k:v for k,v in task.items() if k not in ("context","editable_paths","image_id")}
        raw=b"first\nreturned = 1\nlast\n"
        entry={"suite":row["suite"],"id":row["id"],"checkout":"checkout",
               "context_paths":["answer.py"],"editable_paths":["answer.py"],"image_id":IMAGE,
               "context_ranges":{"answer.py":[2,2]}}
        def git(root,*args):
            if args[0]=="rev-parse":
                return (BASE+"\n").encode()
            if args[0]=="ls-tree":
                return ("100644 blob "+"c"*40+"\tanswer.py\n").encode()
            if args[:2]==("cat-file","-s"):
                return str(len(raw)).encode()
            if args[:2]==("cat-file","blob"):
                return raw
            raise AssertionError(args)
        with patch.object(verify_swe,"git_read",side_effect=git):
            reviewed=verify_swe.reviewed_task(row,entry)
            self.assertEqual(reviewed["context"],{"answer.py":"returned = 1\n"})
            self.assertEqual(reviewed["context_slices"]["answer.py"],
                             {"start_line":2,"end_line":2,"file_sha256":hashlib.sha256(raw).hexdigest()})
            self.assertIn("reviewed excerpt, lines 2–2",swe.make_prompt(reviewed))
            self.assertNotIn("first\n",swe.make_prompt(reviewed))
            self.assertNotIn(hashlib.sha256(raw).hexdigest(),swe.make_prompt(reviewed))
            for ranges in ({"answer.py":[0,2]},{"answer.py":[2,4]},{"unknown.py":[1,2]},
                           {"answer.py":[True,2]}):
                with self.assertRaises(ValueError):
                    verify_swe.reviewed_task(row,dict(entry,context_ranges=ranges))
        reviewed["context_slices"]["answer.py"]["end_line"]=3
        with self.assertRaises(ValueError):
            swe.validate(reviewed,require_controls=False)

    def test_duplicate_plan_and_unknown_case(self):
        task=normalized()
        ident=(task["suite"],task["id"])
        entry={"suite":ident[0],"id":ident[1],"checkout":"checkout",
               "context_paths":["answer.py"],"editable_paths":["answer.py"],"image_id":IMAGE}
        self.assertEqual(verify_swe.validate_plan([entry],{ident:task}),[entry])
        with self.assertRaises(ValueError):
            verify_swe.validate_plan([entry,entry],{ident:task})
        with self.assertRaises(ValueError):
            verify_swe.validate_plan([entry],{})

    def test_control_infrastructure_is_not_rejection(self):
        task=normalized()
        with patch.object(swe,"inspect_image"),patch.object(run,"require_idle"),patch.object(run,"require_memory"), \
                patch.object(run,"evaluate",return_value={"status":"EVAL_TIMEOUT"}):
            with self.assertRaises(run.InfrastructureError) as caught:
                verify_swe.verify_task(task)
            self.assertNotIsInstance(caught.exception,verify_swe.ControlMismatch)

    @unittest.skipUnless(os.environ.get("RUN_SWE_TESTS")=="1" and sys.platform.startswith("linux"),
                         "Real Linux Docker interruption control")
    def test_real_daemon_survivor_blocks_new_control_session(self):
        image=run.image_id("ollama-quality-swe-fixture:1")
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            journal=root/"swe-preparation"/"functional-ownership.json"
            name="ollama-quality-recovery-"+uuid.uuid4().hex
            child_code="""
import sys,time
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import run,verify_swe
root=Path(sys.argv[2])
with verify_swe.control_ownership(root):
    token=run._PRIVATE_SANDBOX_SESSION
    container=run.docker("create","--name",sys.argv[4],
        "--label","ollama-benchmark.functional-session="+token,
        "--network=none","--read-only","--pull=never","--user=65534:65534",
        "--cap-drop=ALL","--security-opt=no-new-privileges","--memory=64m",
        "--pids-limit=16","--log-driver=none","--entrypoint","/bin/sh",
        sys.argv[3],"-c","sleep 120")
    run.docker("start",container)
    if len(container)!=64:
        raise RuntimeError("Invalid created container identity")
    ready=root/"ready"
    pending=root/"ready.tmp"
    pending.write_text(container,encoding="ascii")
    pending.replace(ready)
    time.sleep(120)
"""
            child=subprocess.Popen([sys.executable,"-c",child_code,
                str(Path(verify_swe.__file__).parent),str(root),image,name],
                stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            try:
                until=time.monotonic()+30
                while not (root/"ready").exists() and time.monotonic()<until and child.poll() is None:
                    time.sleep(0.1)
                self.assertTrue((root/"ready").is_file(),"Child did not start its Docker workload")
                container=(root/"ready").read_text().strip()
                self.assertRegex(container,r"^[a-f0-9]{64}$")
                child.kill()
                child.wait(timeout=10)
                record=json.loads(journal.read_text(encoding="utf-8"))
                self.assertEqual(record["State"],"OWNED_INTENT")
                self.assertEqual(verify_swe.control_engine(),record["Engine"])
                self.assertEqual(run.docker("inspect","--format","{{.State.Running}}",container),"true")
                with self.assertRaises(run.InfrastructureError):
                    with verify_swe.control_ownership(root):
                        self.fail("Unresolved daemon session must block")
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=10)
                # Never remove by a broad name or label. Check the exact
                # generated name, recorded owner label and same daemon.
                if journal.is_file():
                    record=json.loads(journal.read_text(encoding="utf-8"))
                    self.assertEqual(verify_swe.control_engine(),record["Engine"])
                    found=run.docker("ps","-aq","--no-trunc","--filter","name=^/"+name+"$")
                    if found:
                        self.assertRegex(found,r"^[a-f0-9]{64}$")
                        self.assertEqual(run.docker("inspect","--format",
                            '{{ index .Config.Labels "ollama-benchmark.functional-session" }}',found),record["Token"])
                        run.docker("rm","-f",found)
                        self.assertFalse(run.docker("ps","-aq","--filter","name=^/"+name+"$"))
            self.assertEqual(json.loads(journal.read_text())["State"],"OWNED_INTENT")
            with self.assertRaises(run.InfrastructureError):
                with verify_swe.control_ownership(root):
                    self.fail("Cleanup alone must not silently clear the intent")

    @unittest.skipUnless(os.environ.get("RUN_SWE_TESTS")=="1","SWE Docker opt-in")
    def test_repository_sandbox_base_gold_negative_and_protected(self):
        image=run.image_id("ollama-quality-swe-fixture:1")
        task=normalized()
        task["image_id"]=image
        # Inspect trusted synthetic base; no candidate code executed.
        task["base_commit"]=run.docker("run","--rm","--pull=never","--network=none","--read-only","--cap-drop=ALL",
            "--security-opt=no-new-privileges","--user=65534:65534","--entrypoint","git",image,
            "-c","safe.directory=/opt/quality-repo","-C","/opt/quality-repo","rev-parse","HEAD")
        self.assertEqual(run.evaluate(task,"",image,120)["baseline_ok"],True)
        self.assertEqual(run.evaluate(task,PATCH,image,120)["status"],"PASS")
        self.assertEqual(run.evaluate(task,PATCH.replace("+returned = 2","+returned = 3"),image,120)["status"],"FAIL")
        self.assertEqual(run.evaluate(task,TEST_PATCH,image,120)["status"],"FAIL")
