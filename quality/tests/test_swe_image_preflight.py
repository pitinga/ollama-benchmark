import json
from pathlib import Path
import subprocess
import sys
import time
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import swe_image_preflight as preflight

class PreflightTests(unittest.TestCase):
    def test_real_pin_contract(self):
        row={"suite":"swe-polybench-java","id":"google__gson-2549","repo":"google/gson",
             "language":"java","pull_number":2549,"base_commit":"a"*40,
             "registry_digest":"sha256:"+"b"*64}
        row["pinned_reference"]="ghcr.io/timesler/swe-polybench.eval.x86_64.google__gson-2549@"+row["registry_digest"]
        self.assertEqual(preflight.valid_pin(row),row["pinned_reference"])
        with self.assertRaises(ValueError):
            preflight.valid_pin(dict(row,pinned_reference="evil.example/x@"+row["registry_digest"]))
        with self.assertRaises(ValueError):
            preflight.valid_pin(dict(row,pinned_reference=row["pinned_reference"].replace("b"*64,"c"*64)))
        def no_command(*args,**kwargs):
            raise AssertionError("No Docker access before disk admission")
        result=preflight.probe(row,time.monotonic()+600,no_command,lambda: 1)
        self.assertEqual(result["status"],"DISK_PREPARATION_DEFERRED")
        self.assertFalse(result["controls_verified"])

    def test_probe_positive_and_exact_release(self):
        row={"suite":"multi-swe-bench-java","id":"mockito__mockito_3173","repo":"mockito/mockito",
             "language":"java","pull_number":3173,"base_commit":"a"*40,
             "registry_digest":"sha256:"+"b"*64}
        ref="docker.io/mswebench/mockito_m_mockito@"+row["registry_digest"]
        row["pinned_reference"]=ref
        calls=[]; state={"present":False}
        image={"Id":"sha256:"+"c"*64,"Os":"linux","Architecture":"amd64","Size":preflight.GIB,
               "RepoDigests":[ref],"Config":{"WorkingDir":"/home/mockito","Volumes":None}}
        def command(*args,**kwargs):
            calls.append(args)
            if args[:2]==("image","inspect"):
                return subprocess.CompletedProcess(args,0 if state["present"] else 1,
                    json.dumps([image]) if state["present"] else "","")
            if args[0]=="pull":
                state["present"]=True
                return subprocess.CompletedProcess(args,0,"","")
            if args[0]=="run":
                self.assertIn("--network=none",args)
                self.assertIn("--read-only",args)
                self.assertIn("--user=65534:65534",args)
                self.assertNotIn("--privileged",args)
                return subprocess.CompletedProcess(args,0,"/home/mockito\n"+"a"*40+"\n" if "git" in args else "git\npython3\n","")
            if args[0]=="ps":
                return subprocess.CompletedProcess(args,0,"","")
            if args[:2]==("image","rm"):
                self.assertEqual(args[2],ref)
                state["present"]=False
                return subprocess.CompletedProcess(args,0,"","")
            raise AssertionError(args)
        result=preflight.probe(row,time.monotonic()+600,command,lambda: 30*preflight.GIB)
        self.assertEqual(result["status"],"BASE_COMMIT_CONFIRMED_RECIPE_REQUIRED")
        self.assertFalse(result["controls_verified"])
        self.assertFalse(result["runtime_ready"])
        self.assertFalse(state["present"])
        self.assertIn(("image","rm",ref),calls)

    def test_candidate_paths_and_exact_root(self):
        paths=preflight.repository_candidates({"repo":"mui/material-ui"},"/workspace")
        self.assertEqual(paths[0],"/workspace")
        self.assertIn("/testbed",paths)
        self.assertIn("/app/material-ui",paths)
        self.assertIn("/home/material-ui",paths)
        self.assertEqual(len(paths),len(set(paths)))
        self.assertNotIn("/unsafe/../repo",preflight.repository_candidates(
            {"repo":"mui/material-ui"},"/unsafe/../repo"))
        commit="a"*40
        self.assertEqual(preflight.git_observation("/testbed","/testbed\n"+commit+"\n"),commit)
        self.assertIsNone(preflight.git_observation("/testbed/subdir","/testbed\n"+commit+"\n"))
        self.assertIsNone(preflight.git_observation("/testbed",commit+"\n"))
        self.assertIsNone(preflight.git_observation("/testbed","/testbed\n"+"bad"+"\n"))

    def test_git_probe_diagnostics_and_non_root_identity(self):
        denied=subprocess.CompletedProcess([],128,"","fatal: permission denied")
        missing=subprocess.CompletedProcess([],128,"","fatal: not a git repository")
        self.assertEqual(preflight.git_failure(denied),"GIT_ACCESS_DENIED")
        self.assertEqual(preflight.git_failure(missing),"GIT_REPOSITORY_NOT_FOUND")
        calls=[]
        def command(*args,**kwargs):
            calls.append(args)
            return subprocess.CompletedProcess(args,0,"","")
        preflight.isolated("sha256:"+"a"*64,"probe","/","git",["--version"],command,uid=1000)
        self.assertIn("--user=1000:1000",calls[0])
        self.assertIn("--read-only",calls[0])
        self.assertIn("--network=none",calls[0])
        with self.assertRaises(ValueError):
            preflight.isolated("sha256:"+"a"*64,"probe","/","git",[],command,uid=0)
        self.assertEqual(len(calls),1)
