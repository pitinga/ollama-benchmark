import errno
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from cgroup_probe import EXPECTED, cleanup_group, verify, verify_result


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
        script = Path(__file__).with_name('cgroup_probe.py')
        result = subprocess.run([sys.executable, str(script)],
                                capture_output=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b'disposable-guest', result.stderr)

    def test_cleanup_group_retries_ebusy(self):
        with tempfile.TemporaryDirectory() as tmp:
            kill_file = Path(tmp) / 'cgroup.kill'

            class FakeGroup:
                def __init__(self, fail_errors):
                    self.errors = list(fail_errors)
                    self.calls = 0

                def __truediv__(self, name):
                    assert name == 'cgroup.kill'
                    return kill_file

                def rmdir(self):
                    self.calls += 1
                    if self.errors:
                        raise OSError(self.errors.pop(0), 'simulated')

            busy = FakeGroup([errno.EBUSY, errno.EBUSY])
            cleanup_group(busy, deadline=2.0)
            self.assertEqual(kill_file.read_text(), '1')
            self.assertEqual(busy.calls, 3)

            denied = FakeGroup([errno.EACCES])
            with self.assertRaises(OSError) as ctx:
                cleanup_group(denied, deadline=2.0)
            self.assertEqual(ctx.exception.errno, errno.EACCES)
            self.assertEqual(denied.calls, 1)
