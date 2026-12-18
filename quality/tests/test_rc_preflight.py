import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import rc_preflight as rc
import run

class RcPreflightTests(unittest.TestCase):
    def setUp(self):
        self.bundle={"cohort_profile":"expanded-v5","sha256":"a"*64,
                     "tasks":[{"suite":suite,"id":str(i)} for suite in run.GRADLE_PROFILE_SUITES for i in range(15)]}
        self.calls=[]
    def docker(self,*args):
        self.calls.append(args)
        if args[0]=="info":
            return "engine-123|linux"
        if args[:2]==("image","inspect"):
            return json.dumps([{"Id":"sha256:"+"b"*64,"Os":"linux","Architecture":"amd64","Config":{}}])
        raise AssertionError("Unexpected Docker operation")
    def inspect(self,docker=None):
        with patch.object(run,"load_bundle",return_value=self.bundle):
            return rc.preflight(Path("unused"),docker or self.docker)
    def test_exact_subset_is_not_full_quality(self):
        value=self.inspect()
        self.assertEqual(value["scheduled"],225)
        self.assertEqual(value["cohorts"],15)
        self.assertEqual(value["swe_deferred"],105)
        self.assertFalse(value["full_quality_complete"])
        self.assertEqual(len(value["images"]),8)
        self.assertEqual(len(self.calls),10)
        self.assertTrue(all(c[0] in ("info","image") for c in self.calls))
    def test_reject_incomplete_or_wrong_profile_before_docker(self):
        self.bundle["tasks"].pop()
        with self.assertRaises(ValueError):
            self.inspect()
        self.assertEqual(self.calls,[])
        self.bundle["cohort_profile"]="expanded-v6"
        with self.assertRaises(ValueError):
            self.inspect()
        self.assertEqual(self.calls,[])
    def test_refuse_unsafe_image_and_engine_change(self):
        def bad(*args):
            if args[0]=="info":
                return "engine-123|linux"
            return json.dumps([{"Id":"sha256:"+"b"*64,"Os":"linux","Architecture":"amd64","Config":{"Volumes":{"/tmp":{}}}}])
        with self.assertRaisesRegex(ValueError,"Incompatible evaluator"):
            self.inspect(bad)
        def changed(*args):
            if args[0]=="info" and self.calls:
                return "engine-456|linux"
            return self.docker(*args)
        with self.assertRaisesRegex(ValueError,"engine changed"):
            self.inspect(changed)
