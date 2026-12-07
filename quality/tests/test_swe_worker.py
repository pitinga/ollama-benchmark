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
