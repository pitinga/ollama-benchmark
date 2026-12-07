import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import recover_functional as recovery
import run

class RecoveryTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name).resolve()
        self.campaign="a"*64
        self.path=self.root/"ollama-benchmark-adaptive"/self.campaign/"functional-ownership.json"
        self.path.parent.mkdir(parents=True)
        self.record={"Schema":1,"Campaign":self.campaign,"State":"OWNED_INTENT",
                     "Token":"b"*32,"Engine":"engine-123|linux"}
        self.raw=json.dumps(self.record).encode()
        self.path.write_bytes(self.raw)
        self.digest=hashlib.sha256(self.raw).hexdigest()
        self.commands=[]
        self.engine=self.record["Engine"]
        self.ids=""
    def query(self,*args):
        self.commands.append(args)
        if args[0]=="info":
            return self.engine
        if args[0]=="ps":
            self.assertIn("label=ollama-benchmark.functional-session="+self.record["Token"],args)
            return self.ids
        self.fail("Unexpected Docker mutation")
    def test_inspection_and_explicit_recovery(self):
        self.assertEqual(recovery.recover(self.root,self.campaign,query=self.query)["State"],"INSPECTION_ONLY")
        self.assertEqual(self.path.read_bytes(),self.raw)
        self.assertEqual(recovery.recover(self.root,self.campaign,self.digest,self.query)["State"],"CLEARED")
        cleared=json.loads(self.path.read_text())
        self.assertEqual(cleared["RecoverySha256"],self.digest)
        self.assertEqual((self.path.parent/cleared["RecoveryArchive"]).read_bytes(),self.raw)
        self.assertEqual(cleared["State"],"CLEARED")
    def test_reject_survivor_changed_engine_or_hash(self):
        self.ids="c"*64
        with self.assertRaises(run.InfrastructureError):
            recovery.recover(self.root,self.campaign,self.digest,self.query)
        self.ids=""
        self.engine="engine-456|linux"
        with self.assertRaises(run.InfrastructureError):
            recovery.recover(self.root,self.campaign,self.digest,self.query)
        self.engine=self.record["Engine"]
        with self.assertRaises(ValueError):
            recovery.recover(self.root,self.campaign,"d"*64,self.query)
        self.assertEqual(self.path.read_bytes(),self.raw)
    def test_recheck_after_archive(self):
        queries=iter([self.engine,"",self.engine,"c"*64])
        with self.assertRaises(run.InfrastructureError):
            recovery.recover(self.root,self.campaign,self.digest,lambda *a:next(queries))
        self.assertEqual(self.path.read_bytes(),self.raw)
    def test_reject_invalid_campaign_or_list(self):
        with self.assertRaises(ValueError):
            recovery.recover(self.root,"../escape",query=self.query)
        self.ids="not-an-id"
        with self.assertRaises(run.InfrastructureError):
            recovery.recover(self.root,self.campaign,query=self.query)
