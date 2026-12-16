import subprocess
import tempfile
import unittest
from pathlib import Path
from cgroup_probe import EXPECTED, verify, verify_result


class ProbeTests(unittest.TestCase):
    def test_limit_readbacks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for key, value in EXPECTED.items():
                (root / key).write_text(value + '\n')
            verify(root)
            for key, value in EXPECTED.items():
                with self.subTest(key=key):
                    (root / key).write_text('incorrect')
                    with self.assertRaisesRegex(ValueError, key):
                        verify(root)
                    (root / key).write_text(value)

    def test_result_validation(self):
        good = b'{"uid":1001,"fixture":"ok"}\n'
        verify_result(subprocess.CompletedProcess([], 0, good, b''))
        for code, stdout, stderr in [(42, good, b''), (0, b'', b''),
                                     (0, good, b'error'), (0, good+b'extra', b'')]:
            with self.subTest(code=code, stdout=stdout, stderr=stderr):
                with self.assertRaises(ValueError):
                    verify_result(subprocess.CompletedProcess([], code, stdout, stderr))

    def test_refuses_unacknowledged_execution(self):
        import sys
        result = subprocess.run([sys.executable, 'cgroup_probe.py'],
                                capture_output=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b'disposable-guest', result.stderr)
