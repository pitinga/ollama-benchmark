# Auxiliary validation tools

Development-only resources; not part of the distributed benchmark runtime.

- PowerShell 7.6.10 LTS Linux x64: official release archive, published SHA-256 and size pinned.
- PSScriptAnalyzer 1.24.0: official GitHub release asset, exact size and NuGet descriptor ID/version checked. The publisher release has no digest; receipt records observed SHA-256, not independent publisher checksum verification. Previous PowerShell Gallery request failed HTTP 403.
- Original binary archives are stored via Git LFS in the two subdirectories, never ordinary Git blobs. `toolchain.json` records sources and versions; `receipt.json` and `SHA256SUMS` are created only after successful acquisition. Keep original licenses/notices.
- No global installs, package execution or model inference during acquisition. Before using cached archives, check integrity and trusted publisher provenance.

To retrieve the cached tools on a network-enabled checkout with Git LFS:

```sh
git lfs pull --include="tools/auxiliary/powershell/*,tools/auxiliary/psscriptanalyzer/*" --exclude=""
cd tools/auxiliary
sha256sum --check SHA256SUMS
```

To reacquire from official releases in a trusted Linux environment with Python 3.11+ and curl:

```sh
python3 tools/auxiliary/fetch_toolchain.py /tmp/auxiliary-toolchain
```

The destination must not exist. The one-time acquisition [run 49169752153](https://github.com/pitinga/ollama-benchmark/actions/runs/49169752153) succeeded: both LFS objects uploaded, pointer/receipt checks matched and Git LFS fsck passed. The temporary workflow and publishing script are removed. No benchmark validation was dispatched. No paid storage upgrade or new external account is authorized.
