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

    def test_denied_git_copy_probe_is_unprivileged_and_exact(self):
        row={"suite":"swe-polybench-javascript","id":"sveltejs__svelte-906","repo":"sveltejs/svelte",
             "language":"javascript","pull_number":906,"base_commit":"a"*40,
             "registry_digest":"sha256:"+"b"*64}
        ref="ghcr.io/timesler/swe-polybench.eval.x86_64.sveltejs__svelte-906@"+row["registry_digest"]
        row["pinned_reference"]=ref
        image={"Id":"sha256:"+"c"*64,"Os":"linux","Architecture":"amd64","Size":preflight.GIB,
               "RepoDigests":[ref],"Config":{"WorkingDir":"/testbed","Volumes":None}}
        derived=dict(image,Id="sha256:"+"d"*64)
        state={"tag":None}
        calls=[]
        def command(*args,**kwargs):
            calls.append(args)
            if args[:2]==("image","inspect"):
                item=derived if args[2]==state["tag"] else None
                return subprocess.CompletedProcess(args,0 if item else 1,json.dumps([item]) if item else "","")
            if args[0]=="build":
                self.assertIn("--network=none",args)
                self.assertIn("--pull=false",args)
                dockerfile=(Path(args[-1])/"Dockerfile").read_text()
                self.assertIn("FROM "+ref+" AS upstream",dockerfile)
                self.assertIn("COPY --from=upstream --chown=65534:65534 --chmod=0700 /testbed/.git/",dockerfile)
                self.assertNotIn("RUN ",dockerfile)
                state["tag"]=args[args.index("-t")+1]
                return subprocess.CompletedProcess(args,0,"","")
            if args[0]=="run":
                self.assertIn(derived["Id"],args)
                self.assertIn("--read-only",args)
                self.assertIn("--network=none",args)
                self.assertIn("--user=65534:65534",args)
                return subprocess.CompletedProcess(args,0,"/opt/benchmark-git-probe\n"+"a"*40+"\n","")
            if args[0]=="ps":
                return subprocess.CompletedProcess(args,0,"","")
            if args[:2]==("image","rm"):
                self.assertEqual(args[2],state["tag"])
                state["tag"]=None
                return subprocess.CompletedProcess(args,0,"","")
            raise AssertionError(args)
        result=preflight.copied_git_probe(row,image,["/testbed","/testbed"],
            time.monotonic()+900,"probe",command,lambda:40*preflight.GIB)
        self.assertEqual(result["status"],"BASE_GIT_COPY_CONFIRMED_RECIPE_REQUIRED")
        self.assertEqual(result["observed_base_commit"],row["base_commit"])
        self.assertIsNone(state["tag"])
        count=len(calls)
        result=preflight.copied_git_probe(row,image,["/testbed","/home/svelte"],
            time.monotonic()+900,"probe",command,lambda:40*preflight.GIB)
        self.assertEqual(result["status"],"GIT_COPY_PATH_UNCONFIRMED")
        self.assertEqual(len(calls),count)
        result=preflight.copied_git_probe(row,dict(image,Config={"OnBuild":["RUN anything"]}),["/testbed"],
            time.monotonic()+900,"probe",command,lambda:40*preflight.GIB)
        self.assertEqual(result["status"],"GIT_COPY_ONBUILD_UNSUPPORTED")
        self.assertEqual(len(calls),count)

    def test_cleanup_auto_remove_race_and_foreign_refusal(self):
        name="ollama-swe-image-probe-"+"a"*32
        ident="c"*64
        def reply(code=0,stdout=""):
            return subprocess.CompletedProcess([],code,stdout,"")
        from unittest.mock import Mock
        # A disappearing auto-remove container is not a surviving container.
        command=Mock(side_effect=[reply(stdout=ident),reply(1),reply()])
        preflight.release_probe_container(name,command)
        self.assertFalse(any(c.args[0]=="rm" for c in command.call_args_list))
        data={"Id":ident,"Name":"/"+name,
              "Config":{"Labels":{"ollama-benchmark.image-probe":name}}}
        command=Mock(side_effect=[reply(stdout=ident),reply(stdout=json.dumps(data)),reply(1),reply()])
        preflight.release_probe_container(name,command)
        self.assertTrue(any(c.args==("rm","-f",ident) for c in command.call_args_list))
        command=Mock(side_effect=[reply(stdout=ident),reply(stdout=json.dumps(dict(data,Config={"Labels":{}})))])
        with self.assertRaisesRegex(RuntimeError,"unverified"):
            preflight.release_probe_container(name,command)
        self.assertFalse(any(c.args[0]=="rm" for c in command.call_args_list))
