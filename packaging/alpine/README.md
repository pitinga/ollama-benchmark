# Alpine Golden Image — V3.8 internal builder

This directory is CI/build infrastructure, **not** an end-user setup routine.
The release contract remains one self-extracting `Ollama-Benchmark-V3.8.ps1`; this implementation does **not** yet embed the image.

## Verified evidence

- Image generation from signed Alpine 3.25.0 cloud image, offline signed APK package closure and QCOW2 integrity: [run 49527629595](https://github.com/pitinga/ollama-benchmark/actions/runs/49527629595).
- Exact generated image SHA256: `0efaef4ca324411f1b3513166df9de896bb6c9d33c02ee2ac7e8ace71c30e762`.
- Boot/QGA verification with disposable overlay and no virtual NIC on hosted Ubuntu 24.04 TCG: [run 49528975717](https://github.com/pitinga/ollama-benchmark/actions/runs/49528975717). Nonroot UID, exit codes/stdout/stderr, timeout, installed Python/Node/Java/Maven, shutdown passed.
- The unqualified CI artifact was uploaded with one-day retention. Never treat it as a released or durable binary.

## Files

- `build.sh`: image builder, restricted to controlled GitHub Actions Ubuntu runner; requires Docker, libguestfs, QEMU tools, GPG, Python and network for downloading **only at build time**.
- `manifest.py`: produce `Dependencies.lock.json` with exact resolved APK package filenames, provenance and image SHA256.
- `probe.py`: QGA protocol regression against a booted Alpine guest. Host-only test, no user system setup.

Build script usage inside an authorized isolated CI Ubuntu runner:
```bash
bash packaging/alpine/build.sh "$RUNNER_TEMP/alpine"
```
No QEMU, libguestfs, Docker, or Alpine build execution is required on the benchmark user's host to provision the guest; only the verified runtime artifact is required.

## Important acceptance gaps

This is not the complete functional evaluator: additional language assets/versions from current test suites may be missing; guest per-evaluation resource policy, bounded transfer, scored real functional cases, Windows and physical host proof are still pending. The current portable builder limits each file to 16MiB and total 64MiB; do not silently change its integrity/security policy or distribute separate user assets. Image ZIP artifact size was 576,391,028 bytes, requiring significant packaging size/memory analysis before embedding in one PS1. No release/merge authorization.
