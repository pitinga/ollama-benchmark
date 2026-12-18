import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import swe_images as images

def row(suite="swe-polybench-java"):
    return {"suite":suite,"id":"google__gson-2337","language":"java",
            "repo":"google/gson","pull_number":2337,"base_commit":"a"*40,
            "recipe_key":"b"*64,"status":"REQUIRES_REVIEWED_CONTEXT_AND_IMAGE"}

class SweImagesTests(unittest.TestCase):
    def test_official_names(self):
        self.assertEqual(images.official_image(row()),
            "ghcr.io/timesler/swe-polybench.eval.x86_64.google__gson-2337:v1.1")
        other=dict(row("multi-swe-bench-java"),repo="mockito/mockito",pull_number=123)
        self.assertEqual(images.official_image(other),"docker.io/mswebench/mockito_m_mockito:pr-123")
        with self.assertRaises(ValueError):
            images.official_image(dict(other,repo="unknown/project"))
        with self.assertRaises(ValueError):
            images.official_image(dict(row(),id="evil:tag"))

    def test_index_resolution(self):
        digest="sha256:"+"c"*64
        child="sha256:"+"d"*64
        raw={"digest":digest,"mediaType":"application/vnd.oci.image.index.v1+json",
             "manifests":[{"digest":child,"platform":{"os":"linux","architecture":"amd64"}},
                          {"digest":"sha256:"+"e"*64,"platform":{"os":"linux","architecture":"arm64"}}]}
        with patch.object(images.subprocess,"run",return_value=subprocess.CompletedProcess([],0,json.dumps(raw).encode(),b"")):
            result=images.inspect_manifest(images.official_image(row()),5)
        self.assertEqual(result["status"],"AMD64_MANIFEST_FOUND")
        self.assertTrue(result["pinned_reference"].endswith("@"+child))

    def test_inventory_does_not_admit_controls(self):
        queue={"tasks":[row()],"catalog_sha256":"b"*64}
        result=images.inventory(queue,"c"*64,True,inspect=lambda *_: {"status":"AMD64_MANIFEST_FOUND"})
        self.assertFalse(result["tasks"][0]["local_image_ready"])
        self.assertFalse(result["tasks"][0]["controls_verified"])
        self.assertEqual(result["counts"],{"AMD64_MANIFEST_FOUND":1})
        with self.assertRaises(ValueError):
            images.inventory(dict(queue,tasks=[row(),row()]),"c"*64)
        with self.assertRaises(ValueError):
            images.inventory(queue,"c"*64,workers=4)
