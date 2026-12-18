#!/usr/bin/env python3
import errno
import json
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path('/sys/fs/cgroup')
UID = 1001
EXPECTED = {'memory.max': '134217728', 'memory.swap.max': '0',
            'pids.max': '32', 'cpu.max': '100000 100000'}


def verify(group):
    for key, expected in EXPECTED.items():
        actual = (group / key).read_text().strip()
        if actual != expected:
            raise ValueError(f'{key}: expected {expected}, got {actual}')


def verify_result(result):
    if result.returncode or result.stderr or result.stdout != b'{"uid":1001,"fixture":"ok"}\n':
        raise ValueError('unexpected trusted fixture result')


def cleanup_group(group, deadline=5.0):
    (group / 'cgroup.kill').write_text('1')
    end = time.monotonic() + deadline
    while True:
        try:
            group.rmdir()
            return
        except OSError as exc:
            if exc.errno != errno.EBUSY or time.monotonic() >= end:
                raise
            time.sleep(0.05)


def main():
    if os.getuid() != 0 or sys.argv[1:] != ['--disposable-guest']:
        raise SystemExit('requires root and explicit disposable-guest acknowledgement')
    parent = ROOT / 'ollama-fixture'
    if parent.is_symlink() or not parent.is_dir():
        raise SystemExit('dedicated delegated cgroup required')
    group = parent / f'probe-{os.getpid()}'
    group.mkdir()
    try:
        for key, value in EXPECTED.items():
            (group / key).write_text(value)
        verify(group)

        def enter():
            (group / 'cgroup.procs').write_text(str(os.getpid()))
            os.setgroups([])
            os.setgid(UID)
            os.setuid(UID)

        child = subprocess.run(['/usr/bin/python3', '-I', '-c',
            'import os; print(\'{"uid":%d,"fixture":"ok"}\' % os.getuid())'],
            env={'PATH': '/usr/bin:/bin'}, stdin=subprocess.DEVNULL,
            capture_output=True, timeout=5, preexec_fn=enter)
        verify_result(child)
    finally:
        cleanup_group(group)
    print(json.dumps({'status': 'PASS', 'scope': 'guest-positive-control-only'}))


if __name__ == '__main__':
    main()
