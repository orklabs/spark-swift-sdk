# spark_frostFFI.xcframework — Provenance

This file records the origin and integrity of the binary `spark_frostFFI.xcframework`
shipped in this directory. It exists so consumers of SparkSDK can verify the binary
matches its open-source Rust source.

> ⚠️ Binary frameworks are inherently harder to audit than source. If you require a
> from-source build, run [`scripts/build-xcframework.sh`](../scripts/build-xcframework.sh)
> against the recorded upstream commit and verify the resulting checksums match.

## Source

| | |
|---|---|
| Upstream repository | <https://github.com/buildonspark/spark> |
| Crate path          | `signer/spark-frost-uniffi/` |
| Bound API           | UniFFI bindings for the `spark-frost` FROST signing implementation |
| Upstream commit     | `467d3893d06d6d4c3c2d0c4ea83409ae9c6e9647` |
| Patch applied       | [`scripts/patches/spark-frost-adaptor-v2.patch`](../scripts/patches/spark-frost-adaptor-v2.patch) (pins `lightsparkdev/frost` to `0248c4be09f878cac5c284244da36ef3a185b001` and exposes `adaptor_v2` in `spark-frost` / `spark-frost-uniffi`) |
| Build date          | `2026-12-14` |
| Toolchain           | Rust `1.92.0` (`signer/rust-toolchain.toml`), Xcode `26.6` (`17F113`), macOS `26.5.2` (arm64) |

## Targets

The bundled xcframework contains three slices:

| Slice | Triple(s) | Min OS |
|---|---|---|
| `ios-arm64`                     | `aarch64-apple-ios`                                     | iOS 18.0 |
| `ios-arm64_x86_64-simulator`    | `aarch64-apple-ios-sim`, `x86_64-apple-ios`             | iOS 18.0 simulator |
| `macos-arm64_x86_64`            | `aarch64-apple-darwin`, `x86_64-apple-darwin`           | macOS 15.0 |

Each slice is a **static library** (`libspark_frostFFI.a`) plus a `Headers/`
directory (the UniFFI-generated C header and a module map). It is packaged as a
static-library xcframework — *not* a `.framework` wrapper — so consumers link it
into their app binary rather than embedding it under `Frameworks/`. Embedding a
static archive wrapped as a framework triggers App Store validation error
ITMS-90208 once the app's deployment target is raised above the archive's frozen
`MinimumOSVersion`; a linked static library has no such constraint.

## Reproducible build

`scripts/build-xcframework.sh` pins the exact upstream commit above, applies
`scripts/patches/spark-frost-adaptor-v2.patch`, builds all five Apple targets
under the workspace Rust toolchain (`1.92.0`) with `--remap-path-prefix` and
`-ffile-prefix-map` (so no builder home directory or checkout path is embedded
in the archives), regenerates `Sources/SparkFrostBindings/spark_frost.swift`
and `spark_frostFFI.h`, and assembles `Frameworks/spark_frostFFI.xcframework`:

```bash
# 1. Run the bundled build script (clones pinned upstream commit & applies adaptor-v2 patch)
./scripts/build-xcframework.sh 18.0

# 2. Compare checksums (should match the table below on the same Xcode/Rust toolchain)
shasum -a 256 \
  Frameworks/spark_frostFFI.xcframework/Info.plist \
  Frameworks/spark_frostFFI.xcframework/ios-arm64/libspark_frostFFI.a \
  Frameworks/spark_frostFFI.xcframework/ios-arm64_x86_64-simulator/libspark_frostFFI.a \
  Frameworks/spark_frostFFI.xcframework/macos-arm64_x86_64/libspark_frostFFI.a
```

## Checksums (SHA-256)

These are the checksums of the binary slices currently committed to this repository.
They are verified against this table by `ci.yml` and `release.yml`.

| Path | SHA-256 |
|---|---|
| `Info.plist` | `6f97211fd2d0435c4f89a146f873cdf85cb8f6ad0ef186cefa7d24508bd77dfc` |
| `ios-arm64/libspark_frostFFI.a` | `6474b7ce8689250a028f17a94837cdc7d43fa4eafcf8f8c177c88c108d32487d` |
| `ios-arm64_x86_64-simulator/libspark_frostFFI.a` | `d97bdf923647425eb1354a8e5b1f8e8ce5b7ce8ae074491d69f743625130aab7` |
| `macos-arm64_x86_64/libspark_frostFFI.a` | `3b2f6622ee39c2d1ef70418a2333b8aba982834ce37abac97818fffe4ca0d5bc` |

To regenerate this table:

```bash
find Frameworks/spark_frostFFI.xcframework -type f \
    \( -name 'libspark_frostFFI.a' -o -name 'Info.plist' \) \
    | sort | xargs shasum -a 256
```

## Updating this file

When updating `spark_frostFFI.xcframework`, the PR MUST:

1. Fill in the `Upstream commit`, `Build date`, and `Builder` fields above.
2. Regenerate the checksum table.
3. Be reviewed by a maintainer with cryptography sign-off (see
   [SECURITY.md](../SECURITY.md) and [CONTRIBUTING.md](../CONTRIBUTING.md)).
