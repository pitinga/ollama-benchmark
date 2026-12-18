"""Unit tests for manifest.py: verify runtimes section, digest validation, and argument parsing."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


class ManifestTests(unittest.TestCase):
    """Test manifest generation with runtimes provenance."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.output = Path(self.tmp.name)

        # Create a minimal valid image artifact
        self.image_path = self.output / "alpine-benchmark-amd64.qcow2"
        self.image_path.write_bytes(b"\x00" * 1024)

        # Create apk-lock.txt with valid .apk package names (manifest.py requires >= 11)
        packages = ["qemu-guest-agent-1.2.3-r4.apk", "qemu-guest-agent-openrc-1.2.3-r4.apk",
                    "python3-3.11.4-r0.apk", "nodejs-20.11.1-r0.apk", "bash-5.2.21-r0.apk",
                    "git-2.45.2-r0.apk", "coreutils-9.4-r0.apk", "util-linux-2.39.2-r0.apk",
                    "shadow-4.14.0-r2.apk", "curl-8.5.0-r0.apk", "gnupg-2.4.3-r0.apk",
                    "openssl-3.1.4-r0.apk"]
        (self.output / "apk-lock.txt").write_text("\n".join(packages) + "\n")

    def tearDown(self):
        self.tmp.cleanup()

    def test_manifest_generates_runtimes_section(self):
        """Verify manifest.json contains runtimes section with java and maven."""
        subprocess.run(
            [sys.executable, "packaging/alpine/manifest.py",
             str(self.output),
             "https://cdn.alpinelinux.org/v3.25/releases/cloud/alpine-3.25.0-x86_64-tiny-r0.qcow2",
             "a" * 128,
             "--java-image-index", "sha256:69c2a26e9894016e274c880fa542956d005b3755f84db765145185e87405bd89",
             "--java-image-amd64", "sha256:7029e62575e8abb072b5d68092bddf5544cbdb22691ad2a7c0a9390e3d58bcf9",
             "--maven-url", "https://archive.apache.org/dist/maven/maven-3/3.10.1/binaries/apache-maven-3.10.1-bin.tar.gz",
             "--maven-sha512", "8af2fcc48ee6b8f8fc0b21054226e14404b88500df6483cdeb3ae603408f6de27b1397ac591a9fb0d98fee64f4f624fee1383efd25b8998786cda1598fb9ea39"],
            cwd=Path(__file__).resolve().parent.parent,
            check=True,
            capture_output=True,
        )

        manifest_path = self.output / "Dependencies.lock.json"
        self.assertTrue(manifest_path.is_file(), "Dependencies.lock.json not created")

        manifest = json.loads(manifest_path.read_text())
        self.assertIn("runtimes", manifest)
        self.assertIn("java", manifest["runtimes"])
        self.assertIn("maven", manifest["runtimes"])

        java = manifest["runtimes"]["java"]
        self.assertEqual(java["image"], "eclipse-temurin:25-jre-alpine")
        self.assertEqual(java["index_digest"],
                         "sha256:69c2a26e9894016e274c880fa542956d005b3755f84db765145185e87405bd89")
        self.assertEqual(java["amd64_digest"],
                         "sha256:7029e62575e8abb072b5d68092bddf5544cbdb22691ad2a7c0a9390e3d58bcf9")

        maven = manifest["runtimes"]["maven"]
        self.assertIn("archive.apache.org", maven["url"])
        self.assertEqual(len(maven["sha512"]), 128)

    def test_manifest_validates_source_sha512(self):
        """Verify manifest.py rejects invalid SHA512."""
        result = subprocess.run(
            [sys.executable, "packaging/alpine/manifest.py",
             str(self.output),
             "https://example.com/image.qcow2",
             "invalid_sha512",
             "--java-image-index", "sha256:abc",
             "--java-image-amd64", "sha256:def",
             "--maven-url", "https://example.com/maven.tar.gz",
             "--maven-sha512", "a" * 128],
            cwd=Path(__file__).resolve().parent.parent,
            check=False,
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0)

    def test_manifest_rejects_duplicate_packages(self):
        """Verify manifest.py rejects duplicate package names in apk-lock.txt."""
        (self.output / "apk-lock.txt").write_text(
            "qemu-guest-agent-1.2.3-r4.apk\nqemu-guest-agent-1.2.3-r4.apk\npython3-3.11.4-r0.apk\n"
        )
        result = subprocess.run(
            [sys.executable, "packaging/alpine/manifest.py",
             str(self.output),
             "https://example.com/image.qcow2",
             "a" * 128],
            cwd=Path(__file__).resolve().parent.parent,
            check=False,
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
