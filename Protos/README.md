# Protos

`spark_descriptors.pb` is the Spark protocol as a protobuf `FileDescriptorSet`. It holds
`spark.proto`, `spark_token.proto`, `spark_authn.proto`, `common.proto` and `multisig.proto`,
with their imports. `scripts/vendor-protos.sh` generates `Sources/SparkSDK/Proto` from it.

| | |
|---|---|
| Source | `@buildonspark/spark-sdk` 0.17.0 on npm (published 2026-12-03), `src/spark-wallet/proto-descriptors.ts` |
| Tarball integrity | `sha512-/jfP0MWKQeuSQ5JueoB0vpevnEXn3Pom/Ye1PThQjpKyfBwQUGzplgoHNJwLpwpX/toWttFCSyM4sOh1mMp1zQ==`, the registry's `dist.integrity` |
| `spark_descriptors.pb` SHA-256 | `927ac46e3028406ef4296ffca17c6dae657b10dba5048d0981c01e9f1e64596d` |

The `.proto` files used to come from the `buildonspark/spark` GitHub mirror, last at `0b3a32a`
(2026-08-24). The mirror has not synced since, and the npm package ships only this descriptor
set, the same one the reference SDK reads its field numbers from.

A descriptor set carries no comments. The documented fields are in the package's TypeScript
bindings, `src/proto/*.ts`.

To read it as text:

```bash
protoc -I"$(brew --prefix)/include" --decode=google.protobuf.FileDescriptorSet \
  google/protobuf/descriptor.proto < Protos/spark_descriptors.pb
```

To update it, see "Regenerating Protobufs" in `CONTRIBUTING.md`.
