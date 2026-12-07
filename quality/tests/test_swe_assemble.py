import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import swe
import swe_assemble as assembly
import swe_catalog
from test_swe import normalized

class AssemblyTests(unittest.TestCase):
    def test_exact_shards_preserve_evidence_and_require_all_cohorts(self):
        catalog={}
        tasks=[]
        for i,suite in enumerate(swe.SUITES):
            for j in range(15):
                task=normalized(suite)
                task.update(id=f"case-{i}-{j}",repo=f"demo/repo-{i}",pull_number=j+1)
                catalog[(suite,task["id"])]={k:v for k,v in task.items()
                                             if k not in ("context","editable_paths","image_id")}
                task["controls"]={"identity":swe.key(task),"base":"FAIL","base_transitions_verified":True,
                    "reference":"PASS","expected_tests":2,"base_passed_tests":1,"reference_passed_tests":2}
                tasks.append(task)
        def write(path,rows):
            value={"schema":1,"tasks":rows}
            value["sha256"]=swe_catalog.digest(value)
            path.write_text(json.dumps(value),encoding="utf-8")
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            a,b=root/"a.json",root/"b.json"
            write(a,tasks[:15])
            write(b,tasks[14:])
            result,progress,ready=assembly.assemble(catalog,[a])
            self.assertFalse(ready)
            self.assertEqual(len(result["tasks"]),15)
            with self.assertRaisesRegex(ValueError,"Incomplete verified"):
                assembly.assemble(catalog,[a],complete=True)
            result,progress,ready=assembly.assemble(catalog,[a,b],complete=True)
            self.assertTrue(ready)
            self.assertEqual(len(result["tasks"]),105)
            self.assertEqual(result,assembly.assemble(catalog,[b,a],complete=True)[0])
            result_path=root/"combined.json"
            result_path.write_text(json.dumps(result),encoding="utf-8")
            self.assertEqual(len(swe.load_verified(result_path)),105)
            # A historical receipt or an edited image cannot be promoted by assembly.
            broken=dict(tasks[14],image_id="sha256:"+"d"*64)
            write(b,[broken])
            with self.assertRaises(ValueError):
                assembly.assemble(catalog,[a,b])
            broken=dict(tasks[14],image_id="sha256:"+"d"*64)
            broken["controls"]=dict(broken["controls"],identity=swe.key(broken))
            write(b,[broken])
            with self.assertRaisesRegex(ValueError,"Conflicting"):
                assembly.assemble(catalog,[a,b])

    def test_empty_or_missing_shards_refused(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaises(ValueError):
                assembly.assemble({},[])
            with self.assertRaises(ValueError):
                assembly.assemble({},[Path(temp)/"missing"])
