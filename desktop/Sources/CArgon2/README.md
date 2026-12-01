# Vendored Argon2 reference implementation

This directory holds an unmodified subset of the official Argon2 reference
implementation, used by LCP Sync to derive the master key from a password with
Argon2id on the Mac (64 MiB, 3 iterations, parallelism 1, 32-byte output).

- Source: https://github.com/P-H-C/phc-winner-argon2
- Tag: `20190702` (archive `phc-winner-argon2-20190702.tar.gz`, SHA-256
  `daf972a89577f8772602bf2eb38b6a3dd3d922bf5724d45e7f9589b5e830442c`)
- License: CC0 1.0 or Apache 2.0, at your option; see `LICENSE`.
- Build: compiled by `Package.swift` as the `CArgon2` C target with
  `ARGON2_NO_THREADS`, so every lane is computed on the calling thread. Only the
  portable `ref.c` core is included; `opt.c`, the command-line tool, benchmarks
  and the upstream tests are not vendored. The Swift wrapper lives in
  `Sources/LCPContextServices/Sync/Argon2id.swift`, and
  `Tests/LCPContextServicesTests/SyncArgon2Tests.swift` checks the RFC 9106
  Argon2id vector and the reference repository's own Argon2id vectors.

## Vendored files

Each file is byte-identical to the same path in the upstream tag (`src/` is
flattened into this directory; `include/argon2.h` keeps its place).

| File | Upstream path | SHA-256 |
| --- | --- | --- |
| `LICENSE` | `LICENSE` | `220f8736a89ff51c92ef3d497f413b48e6cf1df3d6278bc909c6308c78e1718e` |
| `include/argon2.h` | `include/argon2.h` | `df20cb726a2fe6bccc736b81ea0d86219766a0d17f1794c19e048a34830ca1cc` |
| `argon2.c` | `src/argon2.c` | `72a93deebc5fd76bec0c6d300a2d92b500fb354b26babbddbc6d8b88681e663d` |
| `core.c` | `src/core.c` | `0f53eb2370f8971f04fcf043b8083bf81d1530c48b2ead71c0b6c4e22a01aeec` |
| `core.h` | `src/core.h` | `c9665623cb3d306f63b6a3effd87bcfab971c28253c77e111445e42c1523235e` |
| `encoding.c` | `src/encoding.c` | `e20124ec0f780f88527e79cf00825e839624ed1f469c7e231596bf070f8c7b14` |
| `encoding.h` | `src/encoding.h` | `42f283d12ec445cfb423ac2f1f5a5d1a7f152ce2b9363f6ec3e1d5b61cd4ee6d` |
| `ref.c` | `src/ref.c` | `4ec47b080c22f4ee416b9dbcfae70ee6007fcfba427f870d7b84395846fa1bc7` |
| `thread.c` | `src/thread.c` | `1402085e2f54b021ea31b0d301f4b689a8b300832e2d11901502e62835185e3e` |
| `thread.h` | `src/thread.h` | `9eab7f9ff356862a00a3075478dd0059344953ed79daab8b29185be2010efe78` |
| `blake2/blake2.h` | `src/blake2/blake2.h` | `3c2de197dd23179f78c57deac7b73a6049778bf651c5db57e508b2cfce5e7559` |
| `blake2/blake2-impl.h` | `src/blake2/blake2-impl.h` | `8ac91f1f57d94235f8de0069b7809be1deb365c3b37adb8e30423cd364aff09a` |
| `blake2/blake2b.c` | `src/blake2/blake2b.c` | `52519ccbc1e48f489ff444091f630d05dadcc8f1ee61c5b7361e3a9618299c9a` |
| `blake2/blamka-round-ref.h` | `src/blake2/blamka-round-ref.h` | `bcfdcf785218cf897f05b144e80b659e611188fee3887d533bdcb7a6aa4c336b` |

To verify: `cd desktop/Sources/CArgon2 && shasum -a 256 LICENSE include/argon2.h *.c *.h blake2/*`.
Do not edit these files; update them only by replacing the whole set from a
newer upstream tag and refreshing this table.
