#!/usr/bin/env bash
# Invoked only by the one-time acquisition job.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"
cd "$root"
branch='feature/v3.8-adaptive'
test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
test "$(git ls-remote origin "refs/heads/$branch" | cut -f1)" = "$GITHUB_SHA"
git lfs version
git lfs install --local
python3 tools/auxiliary/fetch_toolchain.py "${RUNNER_TEMP}/auxiliary-toolchain"
source_dir="${RUNNER_TEMP}/auxiliary-toolchain"
dest='tools/auxiliary'
ps="$dest/powershell/powershell-7.6.10-linux-x64.tar.gz"
analyzer="$dest/psscriptanalyzer/PSScriptAnalyzer.1.24.0.nupkg"
test ! -e "$ps"
test ! -e "$analyzer"
mkdir -p "$dest/powershell" "$dest/psscriptanalyzer"
cp -- "$source_dir/powershell-7.6.10-linux-x64.tar.gz" "$ps"
cp -- "$source_dir/PSScriptAnalyzer.1.24.0.nupkg" "$analyzer"
cp -- "$source_dir/receipt.json" "$dest/receipt.json"
(
  cd "$dest"
  sha256sum powershell/powershell-7.6.10-linux-x64.tar.gz psscriptanalyzer/PSScriptAnalyzer.1.24.0.nupkg > SHA256SUMS
  sha256sum --check SHA256SUMS
)
python3 - <<'PY'
from pathlib import Path
import json
p = Path("HANDOFF.md")
text = p.read_text(encoding="utf-8")
receipt = json.loads(Path("tools/auxiliary/receipt.json").read_text())
i = text.index("\n## V3.8")
entry = (
    "\n## V3.8 — auxiliary tool archives (Git LFS)\n\n"
    "Original archives acquired from official releases and staged as LFS pointers. "
    "Source " + receipt["source_commit"] + "; PowerShell publisher SHA-256 verified; "
    "PSScriptAnalyzer exact release size and nuspec identity verified, observed SHA-256 only. "
    "No global installation, execution of packages or benchmark validation. "
    "Use tools/auxiliary/SHA256SUMS and receipt.json. The acquisition commit must "
    "be verified against remote HEAD and LFS pointers before use.\n"
)
p.write_text(text[:i] + entry + text[i:], encoding="utf-8")
PY
git add -- "$ps" "$analyzer" "$dest/SHA256SUMS" "$dest/receipt.json" HANDOFF.md
for file in "$ps" "$analyzer"; do
  test "$(git check-attr filter -- "$file" | sed 's/.*: filter: //')" = 'lfs'
  pointer="$(git show ":$file")"
  oid="$(sha256sum "$file" | cut -d' ' -f1)"
  size="$(wc -c < "$file" | tr -d '[:space:]')"
  test "$pointer" = "$(printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize %s' "$oid" "$size")"
done
git lfs fsck
git config --local user.name 'github-actions[bot]'
git config --local user.email '41898282+github-actions[bot]@users.noreply.github.com'
git commit -m 'chore: cache official validation archives via Git LFS'
# No force, no branch creation, pre-push hook uploads LFS objects first.
test "$(git ls-remote origin "refs/heads/$branch" | cut -f1)" = "$GITHUB_SHA"
git push origin "HEAD:refs/heads/$branch"
test "$(git ls-remote origin "refs/heads/$branch" | cut -f1)" = "$(git rev-parse HEAD)"
git lfs ls-files --long
