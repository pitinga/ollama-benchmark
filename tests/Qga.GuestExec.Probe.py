#!/usr/bin/env python3
"""One-shot QEMU Guest Agent transport probe; no benchmark fixture is run."""
import base64
import json
import secrets
import socket
import sys
import time
from pathlib import Path


class Agent:
    def __init__(self, path):
        if path.startswith('tcp:127.0.0.1:'):
            self.sock = socket.create_connection(('127.0.0.1', int(path.rsplit(':', 1)[1])), timeout=8)
        else:
            self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.sock.settimeout(8)
            self.sock.connect(path)
        self.stream = self.sock.makefile('rwb', buffering=0)

    def sync(self):
        token = secrets.randbits(63)
        command = {'execute': 'guest-sync-delimited', 'arguments': {'id': token}}
        self.sock.sendall(b'\xff' + json.dumps(command).encode() + b'\n')
        end = time.monotonic() + 8
        frame = bytearray()
        marked = False
        while time.monotonic() < end:
            self.sock.settimeout(max(0.01, end - time.monotonic()))
            byte = self.sock.recv(1)
            if not byte:
                raise ConnectionError('QGA disconnected during synchronization')
            if byte == b'\xff':
                marked = True
                frame.clear()
            elif marked and byte == b'\n':
                try:
                    result = json.loads(frame)
                    if result.get('return') == token:
                        self.sock.settimeout(8)
                        return
                except (ValueError, AttributeError):
                    pass
                marked = False
                frame.clear()
            elif marked:
                frame.extend(byte)
                if len(frame) > 65536:
                    raise ValueError('QGA synchronization frame too large')
        raise TimeoutError('QGA synchronization deadline exceeded')

    def close(self):
        self.stream.close()
        self.sock.close()

    def call(self, name, args=None):
        command = {'execute': name}
        if args is not None:
            command['arguments'] = args
        self.sock.sendall(json.dumps(command, separators=(',', ':')).encode() + b'\n')
        raw = self.stream.readline()
        if not raw:
            raise ConnectionError(f'QGA disconnected during {name}')
        result = json.loads(raw)
        if 'error' in result:
            raise RuntimeError(f'{name}: {result["error"]}')
        if 'return' not in result:
            raise RuntimeError(f'{name}: unexpected response: {result}')
        return result['return']

    def exec(self, command, arguments, expected_rc, expected_out=None, expected_err=None, deadline=30):
        print(f'guest-exec: {command} {arguments}', flush=True)
        pid = self.call('guest-exec', {'path': command, 'arg': arguments, 'capture-output': True})['pid']
        end = time.monotonic() + deadline
        while time.monotonic() < end:
            status = self.call('guest-exec-status', {'pid': pid})
            if status['exited']:
                if status.get('out-truncated') or status.get('err-truncated'):
                    raise AssertionError('QGA output was truncated')
                stdout = base64.b64decode(status.get('out-data', '')).decode('utf-8')
                stderr = base64.b64decode(status.get('err-data', '')).decode('utf-8')
                rc = status.get('exitcode')
                print(f'exitcode={rc}, stdout={stdout!r}, stderr={stderr!r}', flush=True)
                assert rc == expected_rc, f'exitcode: {rc} != {expected_rc}'
                if expected_out is not None:
                    assert stdout == expected_out, f'stdout mismatch: {stdout!r}'
                if expected_err is not None:
                    assert stderr == expected_err, f'stderr mismatch: {stderr!r}'
                return stdout
            time.sleep(0.25)
        raise TimeoutError(f'guest-exec-status did not finish in {deadline}s (pid={pid})')


def main():
    path = sys.argv[1] if sys.argv[1].startswith('tcp:127.0.0.1:') else str(Path(sys.argv[1]).resolve())
    end = time.monotonic() + 300
    agent = None
    last_error = None
    while time.monotonic() < end:
        candidate = None
        try:
            candidate = Agent(path)
            candidate.sync()
            assert candidate.call('guest-ping') == {}, 'unexpected guest-ping response'
            agent = candidate
            break
        except (OSError, ConnectionError, TimeoutError, ValueError) as exc:
            last_error = exc
            if candidate is not None:
                candidate.close()
            time.sleep(2)
    if agent is None:
        raise TimeoutError(f'guest-ping unavailable after 300s: {last_error}')

    try:
        print('QGA-02 guest-ping PASS', flush=True)
        info = agent.call('guest-info')
        assert isinstance(info, dict) and 'supported_commands' in info, f'unexpected guest-info response: {info!r}'
        enabled = {c['name'] for c in info['supported_commands'] if c.get('enabled', False)}
        required = {'guest-exec', 'guest-exec-status', 'guest-shutdown'}
        assert required <= enabled, f'QGA required commands unavailable: {required - enabled}'
        print(f'QGA-03 guest-info PASS (version={info["version"]})', flush=True)
        release = agent.exec('/usr/bin/cat', ['/etc/os-release'], 0)
        ubuntu = '--ubuntu' in sys.argv[2:]
        if ubuntu:
            assert 'ID=ubuntu\n' in release and 'VERSION_ID="24.04"' in release, 'not Ubuntu 24.04'
        else:
            assert 'ID=debian\n' in release and 'VERSION_ID="13"' in release, 'not Debian 13'
        print('QGA-01 Ubuntu 24.04 PASS' if ubuntu else 'QGA-01 Debian 13 PASS', flush=True)
        kernel = agent.exec('/usr/bin/uname', ['-r'], 0)
        assert kernel.strip()
        print('QGA-04 uname PASS', flush=True)
        agent.exec('/bin/sh', ['-c', 'printf "qga-stdout\\n"; printf "qga-stderr\\n" >&2; exit 42'], 42,
                   'qga-stdout\n', 'qga-stderr\n')
        print('QGA-05/06 exitcode and stdout/stderr PASS', flush=True)
        agent.exec('/usr/bin/timeout', ['--kill-after=1s', '2s', '/usr/bin/sleep', '15'], 124, '', '', 12)
        print('QGA-07 guest process timeout PASS', flush=True)
        uid = agent.exec('/usr/sbin/runuser', ['-u', 'nobody', '--', '/usr/bin/id', '-u'], 0)
        assert uid.strip().isdigit() and int(uid.strip()) > 0, f'unexpected user: {uid!r}'
        print('QGA-08 non-root execution PASS', flush=True)
        print('QGA_EXEC_TESTS_PASS', flush=True)
        if '--sandbox' in sys.argv[2:]:
            output = agent.exec('/usr/bin/bash', ['/usr/local/bin/Qga.Ubuntu.Sandbox.Run.sh' if ubuntu else '/usr/local/bin/Qga.Sandbox.Run.sh'], 0, deadline=150)
            assert 'NATIVE_LINUX_SMOKE_PASS' in output.splitlines(), 'sandbox marker missing'
            assert ('UBUNTU_VM_SMOKE_EXIT=0' if ubuntu else 'DEBIAN_VM_SMOKE_EXIT=0') in output.splitlines(), 'sandbox exit marker missing'
        try:
            agent.call('guest-shutdown', {'mode': 'powerdown'})
        except (ConnectionError, BrokenPipeError, OSError):
            # The agent can disconnect before replying as the VM powers off.
            pass
        print('QGA-09 shutdown requested; host checks actual VM exit', flush=True)
    finally:
        agent.close()


if __name__ == '__main__':
    main()
