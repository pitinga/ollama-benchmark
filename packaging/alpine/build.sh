#!/usr/bin/env bash
# CI-only builder: the end user's benchmark never provisions a guest.
set -euo pipefail
umask 077
test "$#" -eq 1
script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
dest=$(realpath -m -- "$1")
test "$dest" != / && test "$dest" != "$script_dir"
for tool in curl docker qemu-img virt-customize sha512sum sha256sum gpg timeout python3; do command -v "$tool" >/dev/null || { echo "Missing: $tool" >&2; exit 1; }; done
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
mkdir -p "$tmp/packages"
docker run --rm --platform linux/amd64 -v "$tmp/packages:/packages" alpine:3.25 sh -ec '
  apk update
  apk fetch --recursive --output /packages qemu-guest-agent qemu-guest-agent-openrc python3 nodejs npm openjdk25-jdk maven bash git coreutils util-linux shadow
  test "$(find /packages -name "*.apk" | wc -l)" -gt 10
  chmod -R a+rX /packages
'
qemu-img create -f qcow2 "$tmp/working.qcow2" 4G
# qemu-img resize changes only the virtual disk; Alpine root EXT4 is /dev/sda3.
# virt-resize expands both partition and filesystem before injecting offline APKs.
sudo -n env LIBGUESTFS_BACKEND=direct timeout --kill-after=10s 10m virt-resize --expand /dev/sda3 "$tmp/source" "$tmp/working.qcow2"
sudo -n env LIBGUESTFS_BACKEND=direct timeout --kill-after=10s 15m virt-customize -v --no-network -a "$tmp/working.qcow2" --mkdir /opt/benchmark-apks --copy-in "$tmp/packages:/opt/benchmark-apks" --run-command 'test -n "$(find /opt/benchmark-apks/packages -maxdepth 1 -name "*.apk" -print -quit)" && apk -vv add --no-network /opt/benchmark-apks/packages/*.apk' --run-command 'rc-update add qemu-guest-agent default' --run-command 'id benchmark >/dev/null 2>&1 || adduser -D -s /bin/sh benchmark' --run-command 'apk info -e qemu-guest-agent qemu-guest-agent-openrc python3 nodejs npm openjdk25-jdk maven bash git coreutils util-linux shadow' --delete /opt/benchmark-apks/packages
sudo -n chown "$(id -u):$(id -g)" "$tmp/working.qcow2"
qemu-img check "$tmp/working.qcow2"
image="$dest/alpine-benchmark-amd64.qcow2"
qemu-img convert -f qcow2 -O qcow2 -c "$tmp/working.qcow2" "$image"
find "$tmp/packages" -name '*.apk' -printf '%f\n' | LC_ALL=C sort > "$dest/apk-lock.txt"
sha256sum "$image" > "$dest/image.sha256"
python3 "$script_dir/manifest.py" "$dest" "$origin" "$sha512"
echo ALPINE_GOLDEN_IMAGE_BUILD_PASS
