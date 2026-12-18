#!/usr/bin/env bash
# CI-only builder: the end user's benchmark never provisions a guest.
set -euo pipefail
umask 077
test "$#" -eq 1
script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
dest=$(realpath -m -- "$1")
test "$dest" != / && test "$dest" != "$script_dir"
for tool in curl docker qemu-img virt-cat virt-resize virt-customize sha512sum sha256sum gpg timeout python3; do command -v "$tool" >/dev/null || { echo "Missing: $tool" >&2; exit 1; }; done
mkdir -p "$dest"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
name=alpine-3.25.0-x86_64-tiny-r0.qcow2
origin="https://cdn.alpinelinux.org/v3.25/releases/cloud/$name"
for suffix in '' '.sha512' '.asc'; do curl --fail --location --retry 3 "$origin$suffix" -o "$tmp/source$suffix"; done
curl --fail --location --retry 3 https://www.alpinelinux.org/keys/tomalok.asc -o "$tmp/signer.asc"
mkdir -m 700 "$tmp/gnupg"
gpg --homedir "$tmp/gnupg" --batch --import "$tmp/signer.asc" >/dev/null 2>&1
gpg --homedir "$tmp/gnupg" --batch --with-colons --fingerprint | awk -F: '$1=="fpr"{print $10}' | grep -Fxq F26ADFADBAE702EF7AF637459DA7EF23BFFCDF22
gpg --homedir "$tmp/gnupg" --batch --verify "$tmp/source.asc" "$tmp/source"
sha512=$(awk '{print $1}' "$tmp/source.sha512")
test "$sha512" = "$(sha512sum "$tmp/source" | awk '{print $1}')"

# Eclipse Temurin 25 JRE (OCI digest; replaces openjdk25-jdk APK)
TEMURIN="eclipse-temurin@sha256:69c2a26e9894016e274c880fa542956d005b3755f84db765145185e87405bd89"
docker pull --platform linux/amd64 "$TEMURIN"
cid=$(docker create --platform linux/amd64 "$TEMURIN")
docker cp "$cid":/opt/java/openjdk "$tmp/jre-openjdk"
docker rm "$cid"

# Apache Maven 3.10.1 (upstream tarball, SHA512-verified)
curl --fail --location --retry 3 https://archive.apache.org/dist/maven/maven-3/3.10.1/binaries/apache-maven-3.10.1-bin.tar.gz -o "$tmp/maven.tar.gz"
curl --fail --location --retry 3 https://archive.apache.org/dist/maven/maven-3/3.10.1/binaries/apache-maven-3.10.1-bin.tar.gz.sha512 -o "$tmp/maven.sha512"
expected_sha512=$(awk '{print $1}' "$tmp/maven.sha512")
actual_sha512=$(sha512sum "$tmp/maven.tar.gz" | awk '{print $1}')
test "$expected_sha512" = "$actual_sha512"
tar -xzf "$tmp/maven.tar.gz" -C "$tmp"
mv "$tmp/apache-maven-3.10.1" "$tmp/maven"
sudo -n env LIBGUESTFS_BACKEND=direct timeout --kill-after=10s 5m virt-cat -a "$tmp/source" /lib/apk/db/installed > "$tmp/base-installed.db"
test -s "$tmp/base-installed.db"
python3 - "$tmp/base-installed.db" "$tmp/base-packages.txt" <<'PY'
import pathlib
import re
import sys

raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="strict")
pkgs = set()
for stanza in re.split(r"\r?\n\s*\r?\n", raw.strip()):
    name = desc = size = ""
    for line in stanza.splitlines():
        if line.startswith("P:"):
            name = line[2:].strip()
        elif line.startswith("T:"):
            desc = line[2:].strip()
        elif line.startswith("S:"):
            size = line[2:].strip()
    # Skip virtual packages (leading '.', 'virtual meta package', or missing/zero archive size S:)
    if not name or name.startswith(".") or desc == "virtual meta package" or not size.isdigit() or int(size) <= 0:
        continue
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", name):
        raise SystemExit(f"Invalid APK package name in base image: {name!r}")
    pkgs.add(name)
if not pkgs:
    raise SystemExit("No non-virtual installed packages found in base image")
pathlib.Path(sys.argv[2]).write_text("\n".join(sorted(pkgs)) + "\n", encoding="utf-8")
PY
test -s "$tmp/base-packages.txt"
mapfile -t base_pkgs < "$tmp/base-packages.txt"
test "${#base_pkgs[@]}" -gt 0
target_pkgs=(qemu-guest-agent qemu-guest-agent-openrc python3 nodejs bash git coreutils util-linux shadow)
mkdir -p "$tmp/packages"
docker run --rm --platform linux/amd64 -v "$tmp/packages:/packages" alpine:3.25 sh -ec '
  apk update
  apk fetch --recursive --output /packages "$@"
  test "$(find /packages -name "*.apk" | wc -l)" -gt 10
  chmod -R a+rX /packages
' _ "${target_pkgs[@]}" "${base_pkgs[@]}"
qemu-img create -f qcow2 "$tmp/working.qcow2" 4G
# qemu-img resize changes only the virtual disk; Alpine root EXT4 is /dev/sda3.
# virt-resize expands both partition and filesystem before injecting offline APKs.
sudo -n env LIBGUESTFS_BACKEND=direct timeout --kill-after=10s 10m virt-resize --expand /dev/sda3 "$tmp/source" "$tmp/working.qcow2"
sudo -n env LIBGUESTFS_BACKEND=direct timeout --kill-after=10s 15m virt-customize -v --no-network -a "$tmp/working.qcow2" --mkdir /opt/benchmark-apks --mkdir /opt/benchmark-apks/packages --copy-in "$tmp/jre-openjdk:/opt" --copy-in "$tmp/maven:/usr/share" --copy-in "$tmp/packages:/opt/benchmark-apks/packages" --run-command 'ln -sf /opt/java/bin/java /usr/bin/java' --run-command 'ln -sf /usr/share/maven/bin/mvn /usr/bin/mvn' --run-command 'test -n "$(find /opt/benchmark-apks/packages -maxdepth 1 -name "*.apk" -print -quit)" && apk -vv add --no-network /opt/benchmark-apks/packages/*.apk' --run-command 'rc-update add qemu-guest-agent default' --run-command 'rc-update add cgroups sysinit' --run-command 'printf "rc_cgroup_mode=\"unified\"\n" > /etc/rc.conf' --run-command 'id benchmark >/dev/null 2>&1 || adduser -D -s /bin/sh benchmark' --run-command 'apk info -e qemu-guest-agent qemu-guest-agent-openrc python3 nodejs bash git coreutils util-linux shadow' --delete /opt/benchmark-apks/packages
sudo -n chown "$(id -u):$(id -g)" "$tmp/working.qcow2"
qemu-img check "$tmp/working.qcow2"
image="$dest/alpine-benchmark-amd64.qcow2"
qemu-img convert -f qcow2 -O qcow2 -c "$tmp/working.qcow2" "$image"
find "$tmp/packages" -name '*.apk' -printf '%f\n' | LC_ALL=C sort > "$dest/apk-lock.txt"
sha256sum "$image" > "$dest/image.sha256"
python3 "$script_dir/manifest.py" "$dest" "$origin" "$sha512"
echo ALPINE_GOLDEN_IMAGE_BUILD_PASS
