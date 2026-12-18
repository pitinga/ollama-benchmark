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

    def test_pytest_exact_file_class_and_skip(self):
        self.put('<testsuite><testcase file="test/test_utils.py" classname="test.test_utils.TestUtil" name="test_base_url"/><testcase file="test/test_utils.py" classname="test.test_utils" name="test_other[x-1]"><failure/></testcase><testcase file="test/test_utils.py" classname="test.test_utils" name="test_skip"><skipped/></testcase></testsuite>')
        self.assertEqual(results.pytest_junit(self.report),{
            results.raw_id("test/test_utils.py","TestUtil","test_base_url"):"PASS",
            results.raw_id("test/test_utils.py","None","test_other[x-1]"):"FAIL"})
        for xml in (
            '<testsuite><testcase classname="test.test_utils" name="test_x"/></testsuite>',
            '<testsuite><testcase file="../outside.py" classname="outside" name="test_x"/></testsuite>',
            '<testsuite><testcase file="test/test_utils.py" classname="wrong.Class" name="test_x"/></testsuite>',
            '<testsuite><testcase file="test/test_utils.py" classname="test.test_utils" name="test_x"><error/></testcase></testsuite>',
        ):
            with self.assertRaises(ValueError):
                results.pytest_junit(self.put(xml))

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
        with patch.object(runner,"command_result",side_effect=fake) as command:
            self.assertEqual(runner.execute(recipe,self.root),{"tests":{"upstream":"PASS"}})
            command.assert_called_once()
            with self.assertRaises(ValueError):
                runner.execute(recipe,self.root)
            command.assert_called_once()
        recipe["report_globs"]=["../outside.xml"]
        with self.assertRaises(ValueError):
            runner.validate(recipe)

    def test_bounded_command_diagnostics_do_not_return_raw_output(self):
        import os
        result=runner.command_result([sys.executable,"-c",
            "import sys; print('x'*200000); print('Cannot find module hidden-secret'); sys.exit(1)"],
            self.root,os.environ.copy(),10)
        self.assertEqual(result.returncode,1)
        self.assertEqual(result.diagnostic,29)
        self.assertNotIn("hidden-secret",repr(result))
        self.assertEqual(runner.diagnostic_code(b"EACCES: permission denied"),30)
        self.assertEqual(runner.diagnostic_code(b"Unknown option --abc"),31)
        self.assertEqual(runner.diagnostic_code(b"Unsupported class file major version 65"),34)
        self.assertEqual(runner.diagnostic_code(b"no tests found"),33)
        self.assertEqual(runner.diagnostic_code(b"ordinary failure"),0)
        with self.assertRaises(runner.subprocess.TimeoutExpired):
            runner.command_result([sys.executable,"-c","import time; time.sleep(5)"],
                                  self.root,os.environ.copy(),0.1)

    def test_missing_report_reports_specific_infrastructure_category(self):
        recipe={"schema":1,"argv":["python","-m","pytest"],"report_format":"junit",
                "report_globs":["result.xml"],"test_ids":{results.raw_id("a","b"):"upstream"}}
        with patch.object(runner,"command_result",return_value=type("P",(),{"returncode":1,"diagnostic":29})()):
            with self.assertRaises(runner.RecipeFailure) as caught:
                runner.execute(recipe,self.root)
        self.assertEqual(caught.exception.code,29)
        self.assertFalse(self.report.exists())

    def test_maven_missing_reports_distinguishes_exit_and_specific_failure(self):
        recipe={"schema":1,"argv":["mvn","-B","-o","test"],"report_format":"junit",
                "report_globs":["**/target/surefire-reports/TEST-*.xml"],
                "test_ids":{results.raw_id("a.B","testA"):"upstream"}}
        for rc,diagnostic,want in ((0,0,55),(1,0,56),(-9,0,70),(1,57,57),
                                   (1,29,29),(0,68,68),(1,46,46)):
            with self.subTest(rc=rc,diagnostic=diagnostic),patch.object(
                    runner,"command_result",return_value=type("P",(),{"returncode":rc,"diagnostic":diagnostic})()):
                with self.assertRaises(runner.RecipeFailure) as caught:
                    runner.execute(recipe,self.root)
                self.assertEqual(caught.exception.code,want)

    @unittest.skipIf(sys.platform=="win32","POSIX process fixture")
    def test_maven_diagnostics_are_bounded_streamed_and_do_not_leak(self):
        import os
        fake=self.root/"mvn"
        fake.write_text('#!'+sys.executable+'\nimport sys\nprint(sys.argv[1])\nprint("x"*200000)\nraise SystemExit(1)\n')
        fake.chmod(0o755)
        env=dict(os.environ,PATH=str(self.root)+os.pathsep+os.environ.get("PATH",""))
        cases=(
            ("The forked VM terminated without properly saying goodbye",57),
            ("java.lang.OutOfMemoryError: Java heap space",58),
            ("unable to create native thread: hidden-secret",59),
            ("No space left on device",60),
            ("FATAL ERROR in native method: processing of -javaagent failed",61),
            ("Failed to execute goal org.apache.maven.plugins:maven-surefire-plugin:2.19.1:test",62),
            ("Failed to execute goal maven-compiler-plugin:3.1:testCompile",63),
            ("Failed to execute goal com.mycila:license-maven-plugin:3.0:check",64),
            ("Failed to execute goal maven-checkstyle-plugin:2.17:check",65),
            ("Failed to execute goal org.jacoco:jacoco-maven-plugin:0.7.8:prepare-agent",66),
            ("Failed to execute goal org.example:other-plugin:1.0:run",67),
            ("disableXmlReport = true",68),
            ("Could not create the Java Virtual Machine",69),
            ("java.lang.NoClassDefFoundError: hidden-secret",71),
            ("Failed to execute goal maven-resources-plugin:3.0.2:resources",73),
            ("Failed to execute goal maven-surefire-plugin:2.19.1:test: cannot find symbol",46),
        )
        for msg,want in cases:
            with self.subTest(want=want):
                value=runner.command_result(["mvn",msg],self.root,env,10)
                self.assertEqual(value.returncode,1)
                self.assertEqual(value.diagnostic,want)
                self.assertNotIn("hidden-secret",repr(value))

    @unittest.skipIf(sys.platform=="win32","POSIX process fixture")
    def test_surefire_2191_root_cause_diagnostics(self):
        import os
        fake=self.root/"mvn"
        fake.write_text('#!'+sys.executable+'\nimport sys\nprint(sys.argv[1])\nprint("x"*200000)\nraise SystemExit(1)\n')
        fake.chmod(0o755)
        env=dict(os.environ,PATH=str(self.root)+os.pathsep+os.environ.get("PATH",""))
        goal="[ERROR] Failed to execute goal org.apache.maven.plugins:maven-surefire-plugin:2.19.1:test (default-test) on project rocketmq-client: "
        cases=(
            (goal+"No tests were executed!",33),
            (goal+"No tests to run!",33),
            (goal+"Error creating properties files for forking",57),
            (goal+"Error while executing forked tests.",57),
            (goal+"Error creating archive file",57),
            (goal+"Unable to create classloader to find test suites",57),
            (goal+"java.lang.instrument.IllegalClassFormatException: Error while instrumenting hidden-secret",61),
            (goal+"java.lang.instrument.IllegalClassFormatException: org.jacoco.agent.rt.internal.Probe",61),
            (goal+"java.lang.OutOfMemoryError: Java heap space",58),
            (goal+"\nKilled\n",70),
            (goal+"Unable to generate classpath: hidden-secret",74),
            (goal+"Unable to locate surefire-booter in the list of plugin artifacts",74),
            (goal+'Parameter "skipAfterFailureCount" expects JUnit Version 4.0 or higher.',75),
            (goal+"There are test failures.",76),
            (goal+"java.lang.NoSuchMethodError: hidden-secret",77),
            (goal+"\n[INFO] No tests to run.\n",62),
            (goal+"\n[INFO] org.apache.maven.surefire.booter.ForkedBooter\n",62),
            (goal+"\n[INFO] testNameKilledByUser\n",62),
            (goal+"\n\x1b[31mNo tests to run!\x1b[0m",33),
            (goal+"\n[ERROR] There are test failures.\nCaused by: java.lang.OutOfMemoryError",58),
        )
        for msg,want in cases:
            with self.subTest(want=want,msg=msg):
                value=runner.command_result(["mvn",msg],self.root,env,10)
                self.assertEqual(value.returncode,1)
                self.assertEqual(value.diagnostic,want)
                self.assertNotIn("hidden-secret",repr(value))

    def test_maven_stacktrace_option_is_diagnostic_only(self):
        recipe={"schema":1,"argv":["mvn","-B","-o","test"],"report_format":"junit",
                "report_globs":["result.xml"],"test_ids":{results.raw_id("a.B","testA"):"upstream"}}
        calls=[]
        def fake(argv,*args,**kwargs):
            calls.append(argv)
            self.put('<testsuite><testcase classname="a.B" name="testA"/></testsuite>')
            return type("P",(),{"returncode":0,"diagnostic":0})()
        with patch.object(runner,"command_result",side_effect=fake):
            self.assertEqual(runner.execute(recipe,self.root),{"tests":{"upstream":"PASS"}})
        self.assertEqual(calls,[["mvn","-e","-B","-o","test"]])
        self.assertEqual(recipe["argv"],["mvn","-B","-o","test"])

    def test_maven_real_xml_still_requires_consistent_result(self):
        recipe={"schema":1,"argv":["mvn","test"],"report_format":"junit",
                "report_globs":["result.xml"],"test_ids":{results.raw_id("a.B","testA"):"upstream"}}
        def fake(*args,**kwargs):
            self.put('<testsuite><testcase classname="a.B" name="testA"><failure/></testcase></testsuite>')
            return type("P",(),{"returncode":1,"diagnostic":62})()
        with patch.object(runner,"command_result",side_effect=fake):
            self.assertEqual(runner.execute(recipe,self.root),{"tests":{"upstream":"FAIL"}})

    def test_dayjs_leaf_suite_mapping_and_repeated_phases(self):
        data={"testResults":[{"name":str(self.root/"test/sample.test.js"),
            "status":"failed","assertionResults":[
                {"title":"works: detail","fullName":"group works: detail","status":"passed"},
                {"title":"fails","fullName":"group fails","status":"failed"},
                {"title":"ignored","fullName":"group ignored","status":"pending"}]}]}
        self.put(json.dumps(data))
        expected={results.raw_id("test/sample.test.js"):"FAIL",
                  results.raw_id("test/sample.test.js","works: detail"):"PASS",
                  results.raw_id("test/sample.test.js","fails"):"FAIL"}
        self.assertEqual(results.jest(self.report,self.root,leaf=True),expected)
        other=self.root/"other.json"
        other.write_text(json.dumps(data),encoding="utf-8")
        self.assertEqual(results.merge([self.report,other],"jest-leaf",self.root,True),expected)
        with self.assertRaises(ValueError):
            results.merge([self.report,other],"jest-leaf",self.root)
        data["testResults"][0]["assertionResults"][1]["status"]="passed"
        data["testResults"][0]["status"]="passed"
        other.write_text(json.dumps(data),encoding="utf-8")
        with self.assertRaisesRegex(ValueError,"Conflicting"):
            results.merge([self.report,other],"jest-leaf",self.root,True)
        self.put('{"testResults":[],"testResults":[]}')
        with self.assertRaisesRegex(ValueError,"Duplicate JSON"):
            results.jest(self.report,self.root,leaf=True)

    def test_dayjs_same_leaf_title_matches_upstream_set_semantics(self):
        data={"testResults":[{"name":str(self.root/"test/repeat.test.js"),
            "status":"passed","assertionResults":[
                {"title":"works","fullName":"group one works","status":"passed"},
                {"title":"works","fullName":"group two works","status":"passed"}]}]}
        expected={results.raw_id("test/repeat.test.js"):"PASS",
                  results.raw_id("test/repeat.test.js","works"):"PASS"}
        self.assertEqual(results.jest(self.put(json.dumps(data)),self.root,leaf=True),expected)
        data["testResults"][0]["status"]="failed"
        data["testResults"][0]["assertionResults"][1]["status"]="failed"
        with self.assertRaises(results.ReportContractError) as caught:
            results.jest(self.put(json.dumps(data)),self.root,leaf=True)
        self.assertEqual(caught.exception.code,44)
        data["testResults"][0]["assertionResults"]=[]
        with self.assertRaises(results.ReportContractError) as caught:
            results.jest(self.put(json.dumps(data)),self.root,leaf=True)
        self.assertEqual(caught.exception.code,43)
        data["testResults"][0]["assertionResults"]=[{"title":"works","status":"failed"}]
        data["testResults"].append(dict(data["testResults"][0]))
        with self.assertRaises(results.ReportContractError) as caught:
            results.jest(self.put(json.dumps(data)),self.root,leaf=True)
        self.assertEqual(caught.exception.code,41)

    def test_dayjs_skipped_suites_not_counted_and_setup_errors_rejected(self):
        ok={"name":str(self.root/"test/ok.test.js"),"status":"passed",
            "assertionResults":[{"title":"works","status":"passed"}]}
        skipped={"name":str(self.root/"test/skip.test.js"),"status":"skipped",
                 "assertionResults":[{"title":"skip","status":"pending"}]}
        data={"testResults":[ok,skipped]}
        self.assertEqual(results.jest(self.put(json.dumps(data)),self.root,leaf=True),
                         {results.raw_id("test/ok.test.js"):"PASS",
                          results.raw_id("test/ok.test.js","works"):"PASS"})
        skipped["assertionResults"][0]["status"]="passed"
        with self.assertRaises(results.ReportContractError) as caught:
            results.jest(self.put(json.dumps(data)),self.root,leaf=True)
        self.assertEqual(caught.exception.code,42)
        data["testResults"]=[dict(ok,status="failed")]
        with self.assertRaises(results.ReportContractError) as caught:
            results.jest(self.put(json.dumps(data)),self.root,leaf=True)
        self.assertEqual(caught.exception.code,43)

    def test_command_diagnostic_survives_long_later_output(self):
        import os
        process=runner.command_result([sys.executable,"-c",
            "print('cannot find symbol'); print('x'*200000); raise SystemExit(1)"],
            self.root,os.environ.copy(),10)
        self.assertEqual(process.diagnostic,46)
        self.assertEqual(runner.diagnostic_code(b"invalid target release: 8"),47)
        self.assertEqual(runner.diagnostic_code(b"protoc permission denied"),48)
        self.assertEqual(runner.diagnostic_code(b"Tests are skipped"),49)

    def test_dayjs_blank_leaf_title_and_invalid_json_diagnostics(self):
        data={"testResults":[{"name":str(self.root/"test/blank.test.js"),
            "status":"passed","assertionResults":[
                {"title":"","status":"passed"},{"title":"works","status":"passed"}]}]}
        self.assertEqual(results.jest(self.put(json.dumps(data)),self.root,leaf=True),
                         {results.raw_id("test/blank.test.js"):"PASS",
                          results.raw_id("test/blank.test.js","works"):"PASS"})
        data["testResults"][0]["assertionResults"][0]["title"]=None
        with self.assertRaises(results.ReportContractError) as caught:
            results.jest(self.put(json.dumps(data)),self.root,leaf=True)
        self.assertEqual(caught.exception.code,51)
        assertion=data["testResults"][0]["assertionResults"][0]
        del assertion["title"]
        with self.assertRaises(results.ReportContractError) as caught:
            results.jest(self.put(json.dumps(data)),self.root,leaf=True)
        self.assertEqual(caught.exception.code,52)
        for value,code in ((123,53),(True,53),([],54),({"secret":"value"},54)):
            assertion["title"]=value
            with self.assertRaises(results.ReportContractError) as caught:
                results.jest(self.put(json.dumps(data)),self.root,leaf=True)
            self.assertEqual(caught.exception.code,code)
            self.assertNotIn("secret",str(caught.exception))
        with self.assertRaises(results.ReportContractError) as caught:
            results.jest(self.put("{broken"),self.root,leaf=True)
        self.assertEqual(caught.exception.code,50)

    def test_dayjs_oversized_extra_title_cannot_hide_failure(self):
        suite={"name":str(self.root/"test/large.test.js"),"status":"failed",
            "assertionResults":[{"title":"x"*5000,"status":"failed"},
                                {"title":"expected","status":"passed"}]}
        rows=results.jest(self.put(json.dumps({"testResults":[suite]})),self.root,leaf=True)
        mapping={results.raw_id("test/large.test.js"):"suite",
                 results.raw_id("test/large.test.js","expected"):"expected"}
        self.assertEqual(results.normalize(rows,mapping,1),{"suite":"FAIL","expected":"PASS"})
        with self.assertRaises(ValueError):
            results.normalize(rows,mapping,0)
        suite["status"]="passed"
        with self.assertRaises(results.ReportContractError):
            results.jest(self.put(json.dumps({"testResults":[suite]})),self.root,leaf=True)
        suite["status"]="failed"
        suite["assertionResults"][0]["title"]=None
        with self.assertRaises(results.ReportContractError):
            results.jest(self.put(json.dumps({"testResults":[suite]})),self.root,leaf=True)

    def test_dayjs_legacy_timezone_profile_is_exact(self):
        recipe={"schema":1,"layout":"dayjs","timezone_profile":"legacy-three",
                "argv":list(runner.DAYJS_ARGV),"report_format":"jest-leaf",
                "report_globs":list(runner.dayjs_reports("legacy-three")),
                "test_ids":{results.raw_id("test/timezone.test.js"):"test/timezone.test.js"}}
        runner.validate(recipe)
        self.assertEqual(len(recipe["report_globs"]),4)
        with self.assertRaises(ValueError):
            runner.validate(dict(recipe,report_globs=list(runner.DAYJS_REPORTS)))
        with self.assertRaises(ValueError):
            runner.validate(dict(recipe,timezone_profile="arbitrary"))
        if sys.platform=="win32":
            return
        deps=self.root/"deps"
        (deps/"jest/bin").mkdir(parents=True)
        (deps/"jest/bin/jest.js").write_text("")
        calls=[]
        def fake(argv,**kwargs):
            calls.append(kwargs["env"]["TZ"])
            output=next(a.split("=",1)[1] for a in argv if a.startswith("--outputFile="))
            value={"testResults":[{"name":str(self.root/"test/timezone.test.js"),
                "status":"passed","assertionResults":[{"title":"timezone","status":"passed"}]}]}
            (self.root/output).write_text(json.dumps(value),encoding="utf-8")
            return type("Process",(),{"returncode":0})()
        with patch.object(runner,"DAYJS_DEPENDENCIES",deps),patch.object(runner,"command_result",side_effect=fake):
            self.assertEqual(runner.execute(recipe,self.root),{"tests":{"test/timezone.test.js":"PASS"}})
        self.assertEqual(calls,["Pacific/Auckland","Europe/London","UTC","UTC"])

    def test_dayjs_phase_contract_and_timeout_budget(self):
        recipe={"schema":1,"layout":"dayjs","argv":list(runner.DAYJS_ARGV),
                "report_format":"jest-leaf","report_globs":list(runner.DAYJS_REPORTS),
                "test_ids":{results.raw_id("test/timezone.test.js"):"test/timezone.test.js"}}
        runner.validate(recipe)
        with self.assertRaises(ValueError):
            runner.validate(dict(recipe,argv=["node","other.js"]))
        with self.assertRaises(ValueError):
            runner.validate(dict(recipe,report_globs=["other.json"]))
        if sys.platform=="win32":
            return  # symlink creation requires Windows-specific privileges
        deps=self.root/"deps"
        (deps/"jest/bin").mkdir(parents=True)
        (deps/"jest/bin/jest.js").write_text("")
        calls=[]
        def fake(argv,**kwargs):
            calls.append((argv,kwargs))
            file=next(a.split("=",1)[1] for a in argv if a.startswith("--outputFile="))
            data={"testResults":[{"name":str(self.root/"test/timezone.test.js"),"status":"passed",
                    "assertionResults":[{"title":"timezone","status":"passed"}]}]}
            (self.root/file).write_text(json.dumps(data),encoding="utf-8")
            return type("Process",(),{"returncode":0})()
        with patch.object(runner,"DAYJS_DEPENDENCIES",deps),patch.object(runner,"command_result",side_effect=fake):
            self.assertEqual(runner.execute(recipe,self.root),{"tests":{"test/timezone.test.js":"PASS"}})
        self.assertEqual([kwargs["env"]["TZ"] for _,kwargs in calls],list(runner.DAYJS_TIMEZONES)+["UTC"])
        self.assertTrue(all(argv[-1]=="test/timezone.test" for argv,_ in calls[:-1]))
        self.assertTrue(all(0<kw["timeout"]<=480 for _,kw in calls))
        self.assertTrue((self.root/"node_modules").is_symlink())

if __name__=="__main__":
    unittest.main()

    def test_dayjs_reviewed_array_titles_follow_jest_verbose_coercion(self):
        path="test/plugin/arraySupport.test.js"
        suite={"name":str(self.root/path),"status":"passed","assertionResults":[
            {"title":[2010,1,14,15,25,50,125],"status":"passed"},
            {"title":[2010],"status":"passed"},
            {"title":[2010,6],"status":"passed"},
            {"title":[2010,6,10],"status":"passed"},
            {"title":[2010,6],"status":"passed"}]}
        def parsed():
            return results.jest(self.put(json.dumps({"testResults":[suite]})),self.root,leaf=True)
        rows=parsed()
        self.assertEqual(rows,{results.raw_id(path):"PASS",
            **{results.raw_id(path,t):"PASS" for t in
               ("2010,1,14,15,25,50,125","2010","2010,6","2010,6,10")}})
        self.assertEqual(results.normalize(rows,{results.raw_id(path):path},0),{path:"PASS"})
        suite["status"]="failed"
        suite["assertionResults"][-1]["status"]="failed"
        with self.assertRaises(results.ReportContractError) as caught:
            parsed()
        self.assertEqual(caught.exception.code,44)
        suite["status"]="passed"
        suite["assertionResults"][-1]["status"]="passed"
        for title in ([True],[2010,7],[2010.0],[],[{"private":"value"}]):
            suite["assertionResults"][-1]["title"]=title
            with self.assertRaises(results.ReportContractError) as caught:
                parsed()
            self.assertEqual(caught.exception.code,54)
        suite["assertionResults"][-1]["title"]=[2010,6]
        suite["name"]=str(self.root/"test/other.test.js")
        with self.assertRaises(results.ReportContractError) as caught:
            parsed()
        self.assertEqual(caught.exception.code,54)
