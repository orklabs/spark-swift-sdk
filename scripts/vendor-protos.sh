#!/usr/bin/env bash
#
# Vendors the Spark protos from the reference TypeScript SDK's npm package and regenerates the
# Swift code in Sources/SparkSDK/Proto.
#
# The package ships the protos as a FileDescriptorSet, base64-encoded in
# src/spark-wallet/proto-descriptors.ts. This script only reads the tarball: nothing in it runs.
#
# Usage:
#   npm pack @buildonspark/spark-sdk@0.17.0     # npm checks the registry's integrity hash
#   ./scripts/vendor-protos.sh buildonspark-spark-sdk-0.17.0.tgz
#
#   ./scripts/vendor-protos.sh                  # regenerate from Protos/spark_descriptors.pb
#
# Prerequisites: protoc, protoc-gen-swift and protoc-gen-grpc-swift-2, the plug-ins at the
# versions Package.resolved pins for swift-protobuf and grpc-swift-protobuf:
#   brew install protobuf swift-protobuf protoc-gen-grpc-swift
#
set -euo pipefail

SDK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DESCRIPTORS="$SDK_ROOT/Protos/spark_descriptors.pb"

if [ $# -ge 1 ]; then
    tarball="$1"
    version="$(tar -xzOf "$tarball" package/package.json | sed -n 's/^  "version": "\(.*\)",$/\1/p')"
    extracted="$(mktemp)"
    trap 'rm -f "$extracted"' EXIT
    tar -xzOf "$tarball" package/src/spark-wallet/proto-descriptors.ts \
        | sed -n 's/^ *"\([A-Za-z0-9+/=]*\)";$/\1/p' \
        | base64 --decode > "$extracted"
    if [ ! -s "$extracted" ]; then
        echo "No descriptor set found in $tarball" >&2
        exit 1
    fi
    mv "$extracted" "$DESCRIPTORS"
    echo "Vendored the descriptor set of @buildonspark/spark-sdk $version"
fi

protoc \
    --descriptor_set_in="$DESCRIPTORS" \
    --plugin=protoc-gen-grpc-swift="$(command -v protoc-gen-grpc-swift-2)" \
    --swift_out="$SDK_ROOT/Sources/SparkSDK/Proto" \
    --grpc-swift_out="$SDK_ROOT/Sources/SparkSDK/Proto" \
    spark.proto common.proto spark_authn.proto spark_token.proto multisig.proto

shasum -a 256 "$DESCRIPTORS"
