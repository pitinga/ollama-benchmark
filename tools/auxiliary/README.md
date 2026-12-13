# Auxiliary validation tools

Development-only resources; not part of the distributed benchmark runtime.

- PowerShell 7.6.10 LTS Linux x64 original archive, SHA-256 and size pinned from official GitHub release metadata.
- PSScriptAnalyzer 1.24.0 original PowerShell Gallery package, matching the current CI baseline. Verify exact ID/version and Gallery SHA-512 before use. The package has no external dependencies.
- `toolchain.json`: official download URLs and pinned runtime.
- `fetch_toolchain.py`: download-only acquisition, bounded time/size, HTTPS, fail-closed digest checks; no installation or execution of downloaded code.
- `receipt.json` and `SHA256SUMS` in the GitHub Actions artifact: actual verified checksums, file sizes and source commit.

On a trusted network-enabled Linux host with Python 3.11+ and curl:

```sh
python3 tools/auxiliary/fetch_toolchain.py /tmp/auxiliary-toolchain
```

The destination must not exist. Verify the transferred original archives against SHA256SUMS and the independently trusted source metadata before unpacking into a temporary sandbox. Do not install globally or run model inference during acquisition. Keep original licenses/notices inside the unmodified archives. Binary archives are intentionally not checked into Git: the one-time acquisition artifact retains them for 30 days, and the manifest/script remain reusable after expiration. The one-shot workflow has a five-minute job limit, read-only repository permissions, a unique commit-message/path/branch gate and first-attempt gate. Remove it after collecting the receipt; no ordinary CI trigger or test is authorized by this operation.
