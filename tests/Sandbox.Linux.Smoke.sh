#!/usr/bin/env bash
# Fixed trusted fixture only, run inside a transient user service with limits.
set -euo pipefail
test "$(id -u)" -ne 0
test "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs
/usr/bin/python3 -I -c '
from pathlib import Path
rows = Path("/proc/self/cgroup").read_text().splitlines()
paths = [x[3:] for x in rows if x.startswith("0::")]
assert len(paths) == 1 and paths[0] != "/"
g = Path("/sys/fs/cgroup") / paths[0].lstrip("/")
for name, expected in (("memory.max", "134217728"), ("memory.swap.max", "0"), ("pids.max", "32")):
    assert (g / name).read_text().strip() == expected, name
quota, period = (g / "cpu.max").read_text().split()
assert int(quota) == int(period)
print("PASS cgroup limits before sandbox launch", flush=True)
'
scratch=$(mktemp -d /tmp/ollama-sandbox-smoke.XXXXXXXX)
trap 'rm -f -- "$scratch/host-canary"; rmdir -- "$scratch"' EXIT
printf '%s\n' disposable-host-canary > "$scratch/host-canary"
ns=()
for name in user mnt pid net ipc uts cgroup; do
    ns+=("$(readlink "/proc/self/ns/$name")")
done
timeout --kill-after=3s 30s /usr/bin/bwrap \
    --unshare-user --unshare-pid --unshare-net --unshare-ipc --unshare-uts --unshare-cgroup \
    --die-with-parent --new-session --cap-drop ALL --clearenv --setenv PATH /usr/bin \
    --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 \
    --proc /proc --dev /dev --tmpfs /tmp --chdir /tmp \
    /usr/bin/python3 -I -c '
import os, sys, socket
from pathlib import Path
assert os.geteuid() != 0
names = ("user", "mnt", "pid", "net", "ipc", "uts", "cgroup")
assert len(sys.argv[2:]) == len(names)
for name, original in zip(names, sys.argv[2:]):
    assert os.readlink("/proc/self/ns/" + name) != original, name
assert Path("/proc/1/status").is_file()
assert not Path(sys.argv[1]).exists()
assert not Path("/proc/1/root" + sys.argv[1]).exists()
assert os.statvfs("/usr").f_flag & os.ST_RDONLY
assert {name for _, name in socket.if_nameindex()} == {"lo"}
status = dict(line.split(":", 1) for line in Path("/proc/self/status").read_text().splitlines() if ":" in line)
assert int(status["CapEff"], 16) == 0
assert status["NoNewPrivs"].strip() == "1"
p = Path("/tmp/positive.txt")
p.write_text("sandbox-positive")
assert p.read_text() == "sandbox-positive"
print("PASS namespaces, private proc, read-only runtime, host canary absent and isolated loopback", flush=True)
def check(add):
    return all(add(a, b) == expected for a, b, expected in [(2, 3, 5), (-2, 1, -1), (0, 0, 0)])
assert check(lambda a, b: a + b)
assert not check(lambda a, b: a - b)
print("PASS functional reference and wrong-answer controls", flush=True)
' "$scratch/host-canary" "${ns[@]}"
test "$(cat "$scratch/host-canary")" = disposable-host-canary
echo 'NATIVE_LINUX_SMOKE_PASS'
