import io
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import swe_worker as worker

class SnapshotTests(unittest.TestCase):
    def archive(self,entries):
        stream=io.BytesIO()
        with tarfile.open(fileobj=stream,mode="w") as tar:
            for name,kind in entries:
                member=tarfile.TarInfo(name)
                if kind=="file":
                    member.size=2
                    tar.addfile(member,io.BytesIO(b"ok"))
                else:
                    member.type=tarfile.SYMTYPE if kind=="link" else tarfile.LNKTYPE
                    member.linkname="../../outside"
                    tar.addfile(member)
        stream.seek(0)
        return stream

    def test_safe_existing_archive_names_are_not_editable(self):
        names=["source/Name with spaces.txt","source/中文.txt","source/[a+b].txt"]
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp).resolve()
            with tarfile.open(fileobj=self.archive([(n,"file") for n in names]),mode="r|") as tar:
                worker.extract_snapshot(tar,root)
            for name in names:
                self.assertEqual((root/name).read_bytes(),b"ok")
                self.assertFalse(worker.safe(name))

    def test_unsafe_archive_names_and_types(self):
        for name in ("/absolute","../escape","a/../escape","a/.Git/config",
                     "a//b","a\\b","a/\x1f"):
            self.assertFalse(worker.safe_archive_path(name),name)
        for name,kind,code in (("../escape","file","SWE_SOURCE_ARCHIVE_PATH"),
                               ("file","link","SWE_SOURCE_ARCHIVE_TYPE"),
                               ("file","hardlink","SWE_SOURCE_ARCHIVE_TYPE")):
            with tempfile.TemporaryDirectory() as temp:
                with tarfile.open(fileobj=self.archive([(name,kind)]),mode="r|") as tar:
                    with self.assertRaisesRegex(worker.HarnessError,code):
                        worker.extract_snapshot(tar,Path(temp))
        with tempfile.TemporaryDirectory() as temp:
            with tarfile.open(fileobj=self.archive([("a","file"),("a","file")]),mode="r|") as tar:
                with self.assertRaisesRegex(worker.HarnessError,"SWE_SOURCE_ARCHIVE_DUPLICATE"):
                    worker.extract_snapshot(tar,Path(temp))

    def test_aggregate_transition_counts_distinguish_missing_and_wrong_status(self):
        baseline={"ok":"PASS","fix":"FAIL","skipped":"SKIP","new":"MISSING"}
        observed={"ok":"PASS","fix":"PASS","new":"FAIL"}
        result=worker.score(baseline,observed)
        self.assertEqual(result["status"],"FAIL")
        self.assertFalse(result["baseline_ok"])
        self.assertEqual(result["expected_tests"],4)
        self.assertEqual(result["passed_tests"],2)
        matrix=result["transition_counts"]
        self.assertEqual(matrix["PASS"]["PASS"],1)
        self.assertEqual(matrix["FAIL"]["PASS"],1)
        self.assertEqual(matrix["SKIP"]["MISSING"],1)
        self.assertEqual(matrix["MISSING"]["FAIL"],1)
        self.assertEqual(sum(sum(row.values()) for row in matrix.values()),4)
        self.assertNotIn("fix",str(result))

    def test_protected_fingerprints_detect_changes_and_aliases(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp).resolve()
            (root/"tests").mkdir()
            file=root/"tests"/"test_a.py"
            file.write_bytes(b"assert True")
            names={"tests/test_a.py","tests/deleted.py"}
            before=worker.protected_fingerprints(root,names)
            self.assertIsNone(before["tests/deleted.py"])
            file.write_bytes(b"assert False")
            self.assertNotEqual(worker.protected_fingerprints(root,names),before)
            file.write_bytes(b"assert True")
            self.assertEqual(worker.protected_fingerprints(root,names),before)
            (root/"tests"/"deleted.py").write_bytes(b"")
            self.assertNotEqual(worker.protected_fingerprints(root,names),before)
            if sys.platform!="win32":
                file.unlink()
                file.symlink_to(root/"tests"/"deleted.py")
                with self.assertRaisesRegex(worker.HarnessError,"SWE_PROTECTED_PATH_INVALID"):
                    worker.protected_fingerprints(root,names)

    def test_reviewed_excerpt_checks_full_source_and_exact_lines(self):
        import hashlib
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp).resolve()
            source=root/"source.java"
            raw=b"first\nsecond\nthird\n"
            source.write_bytes(raw)
            meta={"start_line":2,"end_line":2,"file_sha256":hashlib.sha256(raw).hexdigest()}
            self.assertTrue(worker.context_matches(root,"source.java","second\n",meta))
            self.assertFalse(worker.context_matches(root,"source.java","second",meta))
            self.assertFalse(worker.context_matches(root,"source.java","second\n",dict(meta,end_line=9)))
            self.assertFalse(worker.context_matches(root,"source.java","second\n",dict(meta,start_line=True)))
            source.write_bytes(b"changed outside snippet\nsecond\nthird\n")
            self.assertFalse(worker.context_matches(root,"source.java","second\n",meta))

    def test_regular_source_rejects_parent_symlink(self):
        if sys.platform=="win32":
            self.skipTest("Linux worker path contract")
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp).resolve()
            (root/"real").mkdir()
            (root/"real"/"a.py").write_text("x=1")
            (root/"alias").symlink_to(root/"real",target_is_directory=True)
            self.assertTrue(worker.regular_source(root,"real/a.py"))
            self.assertFalse(worker.regular_source(root,"alias/a.py"))

    def test_trusted_test_patch_diagnostic_does_not_relax_patch(self):
        from unittest.mock import patch
        import subprocess
        failures=[(b"error: private.java: already exists in working directory","SWE_TEST_PATCH_TARGET_EXISTS"),
                  (b"error: private.java: No such file or directory","SWE_TEST_PATCH_TARGET_MISSING"),
                  (b"error: corrupt patch at line 4","SWE_TEST_PATCH_FORMAT"),
                  (b"error: patch failed: private.java:10","SWE_TEST_PATCH_CONTEXT_MISMATCH"),
                  (b"permission denied","SWE_TEST_PATCH_PERMISSION")]
        with tempfile.TemporaryDirectory() as temp:
            for stderr,code in failures:
                reply=subprocess.CompletedProcess([],1,stderr=stderr)
                with patch.object(worker.subprocess,"run",return_value=reply) as run:
                    with self.assertRaisesRegex(worker.HarnessError,code):
                        worker.apply(Path(temp),"patch",trusted_test=True)
                    self.assertEqual(run.call_count,1)
                    self.assertIn("--check",run.call_args.args[0])
                with patch.object(worker.subprocess,"run",return_value=reply):
                    self.assertFalse(worker.apply(Path(temp),"patch"))

    def test_reviewed_crlf_test_diff_only_restores_exact_blob_hunks(self):
        import hashlib
        import subprocess
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp).resolve()
            raw=b"first\r\nold\r\nlast\r\n"
            (root/"one.java").write_bytes(raw)
            (root/"two.java").write_bytes(b"old\n")
            blob=hashlib.sha1(b"blob "+str(len(raw)).encode()+b"\0"+raw).hexdigest()
            first=("diff --git a/one.java b/one.java\n--- a/one.java\n+++ b/one.java\n"
                   "@@ -1,3 +1,3 @@\n first\n-old\n+new\n last\n")
            second=("diff --git a/two.java b/two.java\n--- a/two.java\n+++ b/two.java\n"
                    "@@ -1 +1 @@\n-old\n+new\n")
            original=first+second
            adjusted=worker.trusted_crlf_test_patch(root,original,"one.java",blob)
            self.assertEqual(adjusted,first.replace(" first\n-old\n+new\n last\n",
                             " first\r\n-old\r\n+new\r\n last\r\n")+second)
            self.assertEqual(worker.trusted_crlf_test_patch(root,original,"one.java","0"*40),original)
            self.assertEqual(worker.trusted_crlf_test_patch(root,adjusted,"one.java",blob),adjusted)
            self.assertEqual(worker.paths_in_patch(root,original),worker.paths_in_patch(root,adjusted))
            self.assertNotEqual(subprocess.run(["git","apply","--check","-"],cwd=root,
                                               input=original.encode(),capture_output=True).returncode,0)
            self.assertTrue(worker.apply(root,adjusted,trusted_test=True))
            self.assertEqual((root/"one.java").read_bytes(),b"first\r\nnew\r\nlast\r\n")
            self.assertEqual((root/"two.java").read_bytes(),b"new\n")

    def test_reviewed_crlf_conversion_does_not_fix_wrong_context(self):
        import hashlib
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp).resolve()
            raw=b"actual\r\n"
            (root/"one.java").write_bytes(raw)
            blob=hashlib.sha1(b"blob "+str(len(raw)).encode()+b"\0"+raw).hexdigest()
            patch=("diff --git a/one.java b/one.java\n--- a/one.java\n+++ b/one.java\n"
                   "@@ -1 +1 @@\n-wrong\n+new\n")
            adjusted=worker.trusted_crlf_test_patch(root,patch,"one.java",blob)
            with self.assertRaisesRegex(worker.HarnessError,"SWE_TEST_PATCH_CONTEXT_MISMATCH"):
                worker.apply(root,adjusted,trusted_test=True)
            self.assertEqual((root/"one.java").read_bytes(),raw)
