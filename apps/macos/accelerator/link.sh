#!/bin/bash
set -euo pipefail
src=$1
build=$2
models=$3
bundle=$4
here=apps/macos/accelerator
contents="$bundle/Contents"
res="$contents/Resources"
mkdir -p "$contents/MacOS" "$res"
cp "$here/Info.plist" "$contents/"
cp "$models/ggml-tiny.en-q8_0.bin" "$res/"
ln -sf ggml-tiny.en-q8_0.bin "$res/baseline.bin"
ditto "$models/ggml-tiny.en-encoder.mlmodelc" "$res/ggml-tiny.en-encoder.mlmodelc"
g="$build/ggml/src"
clang++ -O3 -std=c++17 -fobjc-arc -arch arm64 -mmacosx-version-min=13.4 \
    -I"$src/include" -I"$src/ggml/include" "$here/WhisperAccelerator.mm" \
    "$build/src/libwhisper.a" "$g/libggml.a" "$g/libggml-cpu.a" \
    "$g/ggml-blas/libggml-blas.a" "$g/ggml-metal/libggml-metal.a" \
    "$g/libggml-base.a" "$build/src/libwhisper.coreml.a" \
    -framework Metal -framework MetalKit -framework CoreML -framework Foundation \
    -framework Accelerate -Wl,-dead_strip -o "$contents/MacOS/WhisperAccelerator"
codesign --force --sign - --timestamp=none --entitlements "$here/sandbox.plist" "$bundle"
codesign --verify --strict "$bundle"
