"""Run the fixed Alpine cgroup positive control through the existing QGA smoke."""
from pathlib import Path
import probe

PREPARE = (
    'set -eu; test -f /sys/fs/cgroup/cgroup.controllers; '
    'for c in cpu memory pids; do grep -qw "$c" /sys/fs/cgroup/cgroup.controllers; done; '
    'echo "+cpu +memory +pids" > /sys/fs/cgroup/cgroup.subtree_control 2>&1; '
    'mkdir -p /sys/fs/cgroup/ollama-fixture; '
    'echo "+cpu +memory +pids" > /sys/fs/cgroup/ollama-fixture/cgroup.subtree_control 2>&1'
)
EXPECTED = '{"status": "PASS", "scope": "guest-positive-control-only"}\n'


def main():
    payload = Path(__file__).with_name('cgroup_probe.py').read_text(encoding='utf-8')
    if len(payload.encode()) > 8192:
        raise ValueError('trusted fixture exceeds transport budget')

    class FixtureAgent(probe.Agent):
        def call(self, name, args=None):
            if name == 'guest-shutdown':
                try:
                    self.exec('/bin/sh', ['-c', PREPARE], 0, '', '', 20)
                    self.exec('/usr/bin/python3', ['-I', '-c', payload, '--disposable-guest'],
                              0, EXPECTED, '', 30)
                except OSError as exc:
                    raise RuntimeError('QGA failed before fixture acceptance') from exc
                print('ALPINE_CGROUP_POSITIVE_PASS', flush=True)
            return super().call(name, args)

    probe.Agent = FixtureAgent
    probe.main()


if __name__ == '__main__':
    main()
