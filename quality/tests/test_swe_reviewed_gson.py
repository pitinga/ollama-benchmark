import hashlib
import json
from unittest import mock
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import swe_reviewed_gson as reviewed
import swe_results

class ReviewedGsonTests(unittest.TestCase):
    def test_rocketmq_symbol_conflict_requires_exact_input(self):
        base = b"class Validators { public static final int CHARACTER_MAX_LENGTH = 255; }"
        blob = hashlib.sha1(b"blob " + str(len(base)).encode("ascii") + b"\x00" + base).hexdigest()
        row = dict(reviewed.REVIEWS["apache__rocketmq-1636"],
                   source={"dataset": reviewed.swe_catalog.POLY_DATASET,
                           "revision": reviewed.swe_catalog.POLY_REVISION,
                           "asset_path": "test.csv", "asset_sha256": reviewed.swe_catalog.POLY_SHA256},
                   test_patch="+assertEquals(Validators.TOPIC_MAX_LENGTH, n);")
        with mock.patch.object(reviewed, "ROCKETMQ_1636_BASE_BLOB", blob):
            self.assertTrue(reviewed.rocketmq_1636_symbol_conflict(row, base))
            self.assertFalse(reviewed.rocketmq_1636_symbol_conflict(
                dict(row, test_patch="+assertEquals(Validators.CHARACTER_MAX_LENGTH, n);"), base))
            for patch in ("+// assertEquals(Validators.TOPIC_MAX_LENGTH, n);",
                          '+assertEquals("Validators.TOPIC_MAX_LENGTH", n);',
                          "+/* assertEquals(Validators.TOPIC_MAX_LENGTH, n); */",
                          "+int TOPIC_MAX_LENGTH = 255;\n+assertEquals(Validators.TOPIC_MAX_LENGTH, n);"):
                self.assertFalse(reviewed.rocketmq_1636_symbol_conflict(
                    dict(row, test_patch=patch), base))
            self.assertFalse(reviewed.rocketmq_1636_symbol_conflict(
                dict(row, id="another-case"), base))
            with self.assertRaises(ValueError):
                reviewed.rocketmq_1636_symbol_conflict(row, base + b" ")
            with self.assertRaises(ValueError):
                reviewed.rocketmq_1636_symbol_conflict(dict(row, source={}), base)

    def test_rocketmq_repair_variant_preserves_original_and_binds_identity(self):
        base = b"class Validators { public static final int CHARACTER_MAX_LENGTH = 255; }"
        blob = hashlib.sha1(b"blob " + str(len(base)).encode("ascii") + b"\x00" + base).hexdigest()
        path = "client/src/test/java/org/apache/rocketmq/client/ValidatorsTest.java"
        patch = (f"diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n@@ -1,4 +1,4 @@\n"
                 "     public void testCheckTopic_TooLongTopic() {\n"
                 '-        String tooLongTopic = StringUtils.rightPad("TooLongTopic", Validators.CHARACTER_MAX_LENGTH + 1, "_");\n'
                 "-        assertThat(tooLongTopic.length()).isGreaterThan(Validators.CHARACTER_MAX_LENGTH);\n"
                 '+        String tooLongTopic = StringUtils.rightPad("TooLongTopic", Validators.TOPIC_MAX_LENGTH + 1, "_");\n'
                 "+        assertThat(tooLongTopic.length()).isGreaterThan(Validators.TOPIC_MAX_LENGTH);\n"
                 "     }\n")
        row = dict(reviewed.REVIEWS["apache__rocketmq-1636"],
                   source={"dataset": reviewed.swe_catalog.POLY_DATASET,
                           "revision": reviewed.swe_catalog.POLY_REVISION,
                           "asset_path": "test.csv", "asset_sha256": reviewed.swe_catalog.POLY_SHA256},
                   reference="unchanged reference", test_patch=patch,
                   baseline={"org.apache.rocketmq.client.ValidatorsTest.testCheckTopic_TooLongTopic": "FAIL",
                             "org.apache.rocketmq.client.ValidatorsTest.other": "PASS"})
        original = json.loads(json.dumps(row))
        with mock.patch.object(reviewed, "ROCKETMQ_1636_BASE_BLOB", blob):
            variant = reviewed.rocketmq_1636_repair_variant(row, base)
            self.assertEqual(row, original)
            self.assertEqual(variant["id"], "apache__rocketmq-1636-repair-v1")
            self.assertEqual(variant["baseline"], row["baseline"])
            self.assertEqual(variant["reference"], row["reference"])
            self.assertEqual(variant["test_patch"], patch.replace("Validators.TOPIC_MAX_LENGTH", "127"))
            self.assertEqual(variant["source"]["original_row_sha256"], reviewed.swe_catalog.digest(row))
            self.assertEqual(variant["source"]["original_test_patch_sha256"], hashlib.sha256(patch.encode()).hexdigest())
            self.assertEqual(variant["source"]["repaired_test_patch_sha256"], hashlib.sha256(variant["test_patch"].encode()).hexdigest())
            self.assertNotEqual(reviewed.swe_catalog.digest(variant), reviewed.swe_catalog.digest(row))
            for wrong in (dict(row, id="other"), dict(row, source={}),
                          dict(row, baseline={"other": "FAIL"}),
                          dict(row, test_patch=patch.replace(path, "other.java")),
                          dict(row, test_patch=patch.replace("testCheckTopic_TooLongTopic", "differentTest")),
                          dict(row, test_patch=patch.replace("Validators.TOPIC_MAX_LENGTH + 1", "Validators.TOPIC_MAX_LENGTH + 2")),
                          dict(row, test_patch=patch + patch),
                          dict(row, test_patch=patch + "+assertTrue(Validators.TOPIC_MAX_LENGTH > 0);\n")):
                with self.assertRaises(ValueError):
                    reviewed.rocketmq_1636_repair_variant(wrong, base)
            with self.assertRaises(ValueError):
                reviewed.rocketmq_1636_repair_variant(row, base + b" ")

    def test_maven_exact_mapping(self):
        a="com.google.gson.FooTest.testCase"
        b="com.google.gson.FooTest.testParameter[java.lang.String]"
        ids=reviewed.maven_ids({a:"PASS",b:"FAIL"})
        self.assertEqual(ids,{swe_results.raw_id("com.google.gson.FooTest","testCase"):a,
            swe_results.raw_id("com.google.gson.FooTest","testParameter[java.lang.String]"):b})
        for bad in ("Foo#method","method","com.google.gson.Test.","com.google.gson.Test.test name"):
            with self.assertRaises(ValueError):
                reviewed.maven_ids({bad:"FAIL"})

    def test_exact_review_inventory(self):
        row={key:reviewed.REVIEW[key] for key in ("suite","id","repo","base_commit","pinned_reference")}
        row.update(language="java",pull_number=2549,
                   registry_digest=row["pinned_reference"].split("@")[1])
        self.assertEqual(reviewed.checked_review({"tasks":[row]}),row)
        for rows in ([],[row,row],[dict(row,base_commit="a"*40)],
                     [dict(row,pinned_reference=row["pinned_reference"].replace("sha256:","sha512:"))]):
            with self.assertRaises(ValueError):
                reviewed.checked_review({"tasks":rows})

    def test_derived_build_only_uses_reviewed_base_git(self):
        with tempfile.TemporaryDirectory() as temp:
            work=Path(temp)
            checkout=work/"checkout"
            (checkout/".git").mkdir(parents=True)
            (checkout/".git"/"HEAD").write_text("ref: refs/heads/benchmark-base")
            context, checksum=reviewed.build_recipe(
                {"baseline":{"com.google.gson.FooTest.testCase":"FAIL"}},work,checkout)
            dockerfile=(context/"Dockerfile").read_text()
            self.assertIn("COPY base-git /opt/quality-repo/.git",dockerfile)
            self.assertNotIn("COPY --from=upstream /testbed/.git",dockerfile)
            self.assertIn("RUN rm -rf /testbed /home/fix.patch /home/test.patch",dockerfile)
            self.assertIn("USER 65534:65534",dockerfile)
            self.assertEqual((context/"base-git"/"HEAD").read_text(),"ref: refs/heads/benchmark-base")
            self.assertRegex(checksum,r"^[a-f0-9]{64}$")

    def test_second_review_uses_independent_pin_and_context(self):
        second=reviewed.REVIEWS["google__gson-2475"]
        self.assertNotEqual(second["base_commit"],reviewed.REVIEW["base_commit"])
        self.assertNotEqual(second["pinned_reference"],reviewed.REVIEW["pinned_reference"])
        self.assertTrue(second["context_paths"][0].endswith("/JsonWriter.java"))
        row={key:second[key] for key in ("suite","id","repo","base_commit","pinned_reference")}
        row.update(language="java",pull_number=2475,
                   registry_digest=row["pinned_reference"].split("@")[1])
        self.assertEqual(reviewed.checked_review({"tasks":[row]},second),row)
        with self.assertRaises(ValueError):
            reviewed.checked_review({"tasks":[row]},reviewed.REVIEW)

    def test_all_expected_class_selection_is_bounded(self):
        baseline={"org.apache.FooTest.testA":"FAIL",
                  "org.apache.FooTest.testB":"PASS",
                  "org.apache.BarTest.testA":"PASS"}
        mapping=reviewed.maven_ids(baseline)
        self.assertEqual(reviewed.expected_class_selection(mapping),[
            "-Dtest=org.apache.BarTest,org.apache.FooTest",
            "-Dsurefire.failIfNoSpecifiedTests=false","-DfailIfNoTests=false"])
        with self.assertRaises(ValueError):
            reviewed.expected_class_selection({swe_results.raw_id("org.apache.*","test"): "x"})
        with self.assertRaises(ValueError):
            reviewed.expected_class_selection({})
        with self.assertRaises(ValueError):
            reviewed.expected_class_selection(reviewed.maven_ids(
                {"org.apache.Test"+str(n)+".method":"PASS" for n in range(101)}))

    def test_rocketmq_review_is_separate_and_selects_every_expected_class(self):
        review=reviewed.REVIEWS["apache__rocketmq-1636"]
        self.assertEqual(review["repo"],"apache/rocketmq")
        self.assertEqual(len(review["context_paths"]),4)
        self.assertEqual(len(review["context_ranges"]),3)
        with tempfile.TemporaryDirectory() as temp:
            work=Path(temp)
            checkout=work/"checkout"
            (checkout/".git").mkdir(parents=True)
            (checkout/".git"/"HEAD").write_text("ref: refs/heads/benchmark-base")
            context,_=reviewed.build_recipe(
                {"baseline":{"org.apache.A.testA":"FAIL","org.apache.B.testB":"PASS"}},
                work,checkout,review)
            recipe=json.loads((context/"recipe.json").read_text())
            self.assertIn("-Dtest=org.apache.A,org.apache.B",recipe["argv"])
            self.assertEqual(recipe["argv"][-1],"test")
            self.assertEqual(recipe["report_globs"],["**/target/surefire-reports/TEST-*.xml"])

    def test_dayjs_preparation_exact_leaf_and_suite_ids(self):
        import swe_dayjs
        review=reviewed.REVIEWS["iamkun__dayjs_1008"]
        row={key:review[key] for key in ("suite","id","repo","base_commit","pinned_reference")}
        row.update(language="javascript",pull_number=1008,
                   registry_digest=row["pinned_reference"].split("@")[1])
        self.assertEqual(reviewed.checked_review({"tasks":[row]},review),row)
        baseline={"test/plugin/duration.test.js":"FAIL",
                  "test/plugin/duration.test.js:works: detail":"PASS"}
        self.assertEqual(swe_dayjs.test_ids(baseline),{
            swe_results.raw_id("test/plugin/duration.test.js"):"test/plugin/duration.test.js",
            swe_results.raw_id("test/plugin/duration.test.js","works: detail"):"test/plugin/duration.test.js:works: detail"})
        for invalid in ("../outside.js","test/../escape.js","test/a.js:","test/a.js:line\nbreak"):
            with self.assertRaises(ValueError):
                swe_dayjs.test_ids({invalid:"FAIL"})
        with tempfile.TemporaryDirectory() as temp:
            work=Path(temp)
            checkout=work/"checkout"
            (checkout/".git").mkdir(parents=True)
            (checkout/".git"/"HEAD").write_text("ref: refs/heads/benchmark-base")
            context,_=reviewed.build_recipe({"baseline":baseline},work,checkout,review)
            dockerfile=(context/"Dockerfile").read_text()
            self.assertIn("COPY --from=upstream /home/dayjs/node_modules /opt/quality-node-modules",dockerfile)
            self.assertIn("RUN rm -rf /home/dayjs /home/fix.patch /home/test.patch",dockerfile)
            self.assertNotIn("COPY --from=upstream /home/dayjs/.git",dockerfile)
            self.assertEqual(json.loads((context/"recipe.json").read_text())["layout"],"dayjs")

    def test_dayjs_workdir_matches_observed_pinned_image_metadata(self):
        from unittest.mock import patch
        review=reviewed.REVIEWS["iamkun__dayjs_1008"]
        pin=review["pinned_reference"]
        image={"Id":"sha256:"+"c"*64,"RepoDigests":[pin],"Config":{"WorkingDir":"/home"}}
        with patch.object(reviewed.preflight,"inspect",return_value=image), \
                patch.object(reviewed.swe,"inspect_image"):
            self.assertEqual(reviewed.image_contract(pin,review),image["Id"])
            image["Config"]["WorkingDir"]="/home/dayjs"
            with self.assertRaises(ValueError):
                reviewed.image_contract(pin,review)

    def test_all_reviewed_pins_and_catalog_identity(self):
        rows=[]
        for ident,review in reviewed.REVIEWS.items():
            self.assertEqual(ident,review["id"])
            self.assertRegex(review["pinned_reference"],r"@sha256:[a-f0-9]{64}$")
            row={key:review[key] for key in ("suite","id","repo","base_commit","pinned_reference")}
            row.update(language=review["suite"].rsplit("-",1)[-1],
                       pull_number=int(ident.rsplit("-",1)[-1].rsplit("_",1)[-1]),
                       registry_digest=row["pinned_reference"].split("@")[1])
            rows.append(row)
        self.assertEqual(reviewed.validate_review_table({"tasks":rows}),len(rows))
        rows[0]["base_commit"]="e"*40
        with self.assertRaisesRegex(ValueError,"base_commit"):
            reviewed.validate_review_table({"tasks":rows})

    def test_pytest_review_selects_all_expected_files_and_exact_source_excerpt(self):
        import swe_pytest
        review=swe_pytest.REVIEW
        baseline={"test/test_utils.py:TestUtil:test_base_url":"FAIL",
                  "test/test_utils.py:TestUtil:test_urljoin":"PASS",
                  "test/test_other.py:None:test_example[x-1]":"PASS"}
        recipe=swe_pytest.recipe({"baseline":baseline})
        self.assertEqual(recipe["report_format"],"pytest-junit")
        self.assertEqual(recipe["argv"][-2:],["test/test_other.py","test/test_utils.py"])
        self.assertEqual(recipe["test_ids"][swe_results.raw_id("test/test_utils.py","TestUtil","test_base_url")],
                         "test/test_utils.py:TestUtil:test_base_url")
        for invalid in ("../x.py:None:test_x","test/../x.py:None:test_x","test/x.py:Bad.Class:test_x",
                        "test/x.py:None:test_x[a,b]","test.test_utils.TestUtil:test_x:"):
            with self.assertRaises(ValueError):
                swe_pytest.recipe({"baseline":{invalid:"FAIL"}})
        self.assertEqual(review["context_ranges"]["yt_dlp/utils.py"],[2476,2497])
        with tempfile.TemporaryDirectory() as temp:
            work=Path(temp)
            checkout=work/"checkout"
            (checkout/".git").mkdir(parents=True)
            (checkout/".git"/"HEAD").write_text("ref: refs/heads/benchmark-base")
            context,_=reviewed.build_recipe({"baseline":baseline},work,checkout,review)
            dockerfile=(context/"Dockerfile").read_text()
            self.assertIn("COPY base-git /opt/quality-repo/.git",dockerfile)
            self.assertNotIn("/opt/quality-m2",dockerfile)
            self.assertIn("USER 65534:65534",dockerfile)
            self.assertEqual(json.loads((context/"recipe.json").read_text())["report_format"],"pytest-junit")

    def test_rocketmq_explicit_non_skipping_test_flags(self):
        for ident in ("apache__rocketmq-1636","apache__rocketmq-7964"):
            argv=reviewed.REVIEWS[ident]["argv"]
            self.assertIn("-Dmaven.test.skip=false",argv)
            self.assertIn("-DskipTests=false",argv)
            self.assertIn("-Dsurefire.skipAfterFailureCount=0",argv)
            self.assertNotIn("-Dmaven.test.failure.ignore=true",argv)

    def test_additional_dayjs_reviews_bind_original_issue_and_distinct_bases(self):
        import swe_dayjs
        for ident,issue,base,path in (
            ("iamkun__dayjs_882","881","bcea06730da2d19ddbad844de3557ee077af821c","src/plugin/customParseFormat/index.js"),
            ("iamkun__dayjs_1470","1465","0fdac93ff2531542301b76952be9b084b2e2dfa0","src/index.js"),
        ):
            review=swe_dayjs.REVIEWS[ident]
            self.assertTrue(review["issue"].endswith("/issues/"+issue))
            self.assertEqual(review["base_commit"],base)
            self.assertIn(path,review["context_paths"])
            self.assertEqual(review["layout"],"dayjs")
            self.assertRegex(review["pinned_reference"],r"@sha256:[a-f0-9]{64}$")

    def test_dayjs_legacy_review_and_additional_utc_cases(self):
        import swe_dayjs
        row={"baseline":{"test/timezone.test.js:works":"PASS"}}
        legacy=swe_dayjs.REVIEWS["iamkun__dayjs_589"]
        recipe=swe_dayjs.recipe(row,legacy)
        self.assertEqual(recipe["timezone_profile"],"legacy-three")
        self.assertEqual(len(recipe["report_globs"]),4)
        for ident in ("iamkun__dayjs_957","iamkun__dayjs_872"):
            review=swe_dayjs.REVIEWS[ident]
            self.assertIn("src/plugin/utc/index.js",review["context_paths"])
            self.assertNotIn("timezone_profile",swe_dayjs.recipe(row,review))
        self.assertIn("types/index.d.ts",swe_dayjs.REVIEWS["iamkun__dayjs_882"]["context_paths"])
        self.assertIn("src/plugin/utc/index.js",swe_dayjs.REVIEWS["iamkun__dayjs_882"]["context_paths"])

    def test_committed_inventory_matches_original_artifact(self):
        path=Path(__file__).resolve().parents[1]/'data'/'swe-image-inventory-2026-12-07.json'
        inventory,sha=reviewed.swe_plan.read_bound(path,'UPSTREAM_IMAGE_INVENTORY_NOT_VERIFIED')
        self.assertEqual(sha,reviewed.INVENTORY_SHA)
        self.assertEqual(len(inventory['tasks']),105)
        self.assertEqual(reviewed.validate_review_table(inventory),len(reviewed.REVIEWS))
        self.assertTrue(all(not row['controls_verified'] and not row['local_image_ready'] for row in inventory['tasks']))

    def test_rocketmq_7964_uses_original_reactor_and_exact_test_class(self):
        review=reviewed.REVIEWS["apache__rocketmq-7964"]
        cls=review["exact_test_class"]
        with tempfile.TemporaryDirectory() as temp:
            work=Path(temp)
            checkout=work/"checkout"
            (checkout/".git").mkdir(parents=True)
            (checkout/".git"/"HEAD").write_text("ref: refs/heads/benchmark-base")
            context,_=reviewed.build_recipe({"baseline":{cls+".testUpdateConsumerOffset_GroupNotExist":"FAIL"}},work,checkout,review)
            recipe=json.loads((context/"recipe.json").read_text())
            self.assertIn("-Dtest=ConsumerManageProcessorTest",recipe["argv"])
            self.assertIn("-fae",recipe["argv"])
            self.assertNotIn("-pl",recipe["argv"])
            self.assertEqual(recipe["argv"][-1],"verify")
            self.assertEqual(set(recipe["test_ids"].values()),{cls+".testUpdateConsumerOffset_GroupNotExist"})
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaisesRegex(ValueError,"Pinned test class"):
                reviewed.build_recipe({"baseline":{"org.apache.OtherTest.testA":"FAIL"}},Path(temp),Path(temp),review)
