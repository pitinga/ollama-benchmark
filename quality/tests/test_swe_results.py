import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import swe_results as results
import swe_recipe_runner as runner

class ReportTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name).resolve()
        self.report=self.root/"result.xml"

    def put(self, value):
        self.report.write_text(value,encoding="utf-8")
        return self.report

    def test_junit_and_mapping(self):
        self.put('<testsuite><testcase classname="a.B" name="ok"/><testcase classname="a.B" name="bad"><failure/></testcase><testcase classname="a.B" name="skip"><skipped/></testcase></testsuite>')
        rows=results.junit(self.report)
        mapping={results.raw_id("a.B","ok"):"upstream.ok",
                 results.raw_id("a.B","bad"):"upstream.bad",
                 results.raw_id("a.B","skip"):"upstream.skip",
                 results.raw_id("a.B","new"):"upstream.new"}
        self.assertEqual(results.normalize(rows,mapping,1),
                         {"upstream.ok":"PASS","upstream.bad":"FAIL","upstream.skip":"SKIP"})
        with self.assertRaises(ValueError):
            results.normalize(rows,mapping,0)
        with self.assertRaises(ValueError):
            results.normalize(rows,{"a":"x","b":"x"},1)

    def test_reject_ambiguous_junit(self):
        for raw in ('<testsuite/>','<!DOCTYPE x [<!ENTITY a "x">]><testsuite/>',
                    '<testsuite><testcase classname="a" name="b"/><testcase classname="a" name="b"/></testsuite>',
                    '<testsuite><testcase classname="a" name="b"><skipped/><error/></testcase></testsuite>'):
            with self.subTest(raw=raw),self.assertRaises(ValueError):
                results.junit(self.put(raw))

    def test_jest(self):
        test=self.root/"src"/"sample.test.js"
        data={"testResults":[{"name":str(test),"assertionResults":[
            {"fullName":"group works","status":"passed"},{"fullName":"group fails","status":"failed"}]}]}
        self.put(json.dumps(data))
        rows=results.jest(self.report,self.root)
        self.assertEqual(rows,{results.raw_id("src/sample.test.js","group works"):"PASS",
                               results.raw_id("src/sample.test.js","group fails"):"FAIL"})
        data["testResults"][0]["name"]=str(self.root.parent/"outside.js")
        with self.assertRaises(ValueError):
            results.jest(self.put(json.dumps(data)),self.root)

    def test_recipe_exec_and_stale_reports(self):
        recipe={"schema":1,"argv":["python","-m","pytest"],"report_format":"junit",
                "report_globs":["result.xml"],"test_ids":{results.raw_id("a","b"):"upstream"}}
        def fake(*args,**kwargs):
            self.put('<testsuite><testcase classname="a" name="b"/></testsuite>')
            return type("Process",(),{"returncode":0})()
        with patch.object(runner.subprocess,"run",side_effect=fake) as command:
            self.assertEqual(runner.execute(recipe,self.root),{"tests":{"upstream":"PASS"}})
            command.assert_called_once()
            with self.assertRaises(ValueError):
                runner.execute(recipe,self.root)
            command.assert_called_once()
        recipe["report_globs"]=["../outside.xml"]
        with self.assertRaises(ValueError):
            runner.validate(recipe)

if __name__=="__main__":
    unittest.main()
