#!/usr/bin/env bash
set -euo pipefail
exec > >(tee /dev/ttyS0) 2>&1
trap 'rc=$?; printf "DEBIAN_VM_SMOKE_EXIT=%s\n" "$rc"; exit "$rc"' EXIT
dpkg-query -W bubblewrap dbus-user-session python3
dpkg --compare-versions "$(dpkg-query -W -f='${Version}' bubblewrap)" ge '0.12.0-1~deb13u1'
test ! -u /usr/bin/bwrap
id sandboxprobe >/dev/null 2>&1 || useradd -m sandboxprobe
uid=$(id -u sandboxprobe)
loginctl enable-linger sandboxprobe
systemctl start "user@$uid.service"
for attempt in $(seq 1 30); do
  if test -S "/run/user/$uid/bus"; then break; fi
  sleep 1
done
test -S "/run/user/$uid/bus"
runuser -u sandboxprobe -- env XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" timeout --kill-after=3s 65s systemd-run --user --wait --pipe --collect --property=MemoryMax=134217728 --property=MemorySwapMax=0 --property=TasksMax=32 --property=CPUQuota=100% --property=RuntimeMaxSec=45s /usr/bin/bash /usr/local/bin/Sandbox.Linux.Smoke.sh
