"""Exercise build determinism, tracked-source inclusion and exact checksum."""
import base64
import hashlib
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile

import build

class PackageTests(unittest.TestCase):
    def git(self,root,*args):
        subprocess.run(["git","-C",str(root),*args],check=True,capture_output=True)
    def fixture(self,root):
        self.git(root,"init","--quiet")
        self.git(root,"config","user.email","test@example.invalid")
        self.git(root,"config","user.name","Package test")
        for name in sorted(build.REQUIRED|{"packaging/bootstrap.ps1","quality/tests/not_packaged.py"}):
            path=root/name
            path.parent.mkdir(parents=True,exist_ok=True)
            path.write_text("__BUNDLE_SHA256__\n__BUNDLE_BASE64__" if name=="packaging/bootstrap.ps1" else name,
                            encoding="utf-8")
        self.git(root,"add",".")
        self.git(root,"commit","--quiet","-m","fixture")
    def test_exact_package_and_checksum(self):
        with tempfile.TemporaryDirectory() as t:
            root=Path(t)/"source";root.mkdir()
            self.fixture(root)
            (root/"quality/private-untracked.json").write_text("must not be packed")
            first=Path(t)/"first";second=Path(t)/"second"
            build.build(root,first);build.build(root,second)
            a=(first/"Ollama-Benchmark-V3.8.ps1").read_bytes()
            self.assertEqual(a,(second/"Ollama-Benchmark-V3.8.ps1").read_bytes())
            self.assertTrue((first/"SHA256SUMS.txt").read_text().startswith(hashlib.sha256(a).hexdigest()+"  "))
            digest,payload=a.split(b"\n",1)
            raw=base64.b64decode(payload)
            self.assertEqual(digest.decode(),hashlib.sha256(raw).hexdigest())
            with zipfile.ZipFile(io.BytesIO(raw)) as z:
                names=set(z.namelist())
                self.assertTrue(build.REQUIRED<=names)
                self.assertNotIn("quality/private-untracked.json",names)
                self.assertNotIn("quality/tests/not_packaged.py",names)
                manifest=json.loads(z.read("runtime-manifest.json"))
                self.assertEqual(manifest["source_commit"],subprocess.check_output(
                    ["git","-C",str(root),"rev-parse","HEAD"],text=True).strip())
                for item in manifest["files"]:
                    data=z.read(item["path"])
                    self.assertEqual(len(data),item["size"])
                    self.assertEqual(hashlib.sha256(data).hexdigest(),item["sha256"])
            (root/"quality/run.py").write_text("dirty")
            with self.assertRaises(subprocess.CalledProcessError):
                build.archive(root)

if __name__=="__main__":
    unittest.main()
