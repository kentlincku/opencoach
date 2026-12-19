#!/bin/bash
set -euo pipefail
out=$1
app=$2
cache=${WHISPER_ARCHIVES:-"$out"}
src="$out/whisper.cpp-1.9.6"
build="$out/whisper-build"
hf=https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1
fetch() {
    if [[ ! -f "$cache/$1" ]]; then
        curl -fsSL --retry 3 "$2" -o "$out/download"
        echo "$3  $out/download" | shasum -a 256 -c -
        mv "$out/download" "$cache/$1"
    fi
    echo "$3  $cache/$1" | shasum -a 256 -c -
}
mkdir -p "$cache"
fetch whisper-src.tgz https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/refs/tags/v1.9.6 7ab15dc88022d2425ad94dcffd8abbf1b6d7018089b4e48d6b40780738e0b445
fetch ggml-tiny.en-q8_0.bin "$hf/ggml-tiny.en-q8_0.bin" 5bc2b3860aa151a4c6e7bb095e1fcce7cf12c7b020ca08dcec0c6d018bb7dd94
fetch ggml-tiny.en-encoder.mlmodelc.zip "$hf/ggml-tiny.en-encoder.mlmodelc.zip" 82b32eef73c94bb0c432a776a047b757d9525c26d84038a15d8798d7c8d1ee58
tar -xzf "$cache/whisper-src.tgz" -C "$out"
unzip -oq "$cache/ggml-tiny.en-encoder.mlmodelc.zip" -d "$out"
if [[ "$cache" != "$out" ]]; then cp "$cache/ggml-tiny.en-q8_0.bin" "$out/"; fi
cmake -S "$src" -B "$build" -DBUILD_SHARED_LIBS=OFF -DWHISPER_COREML=ON \
    -DWHISPER_COREML_ALLOW_FALLBACK=ON -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
    -DGGML_NATIVE=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=OFF \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=13.4 -DCMAKE_BUILD_TYPE=Release
cmake --build "$build" -j 6 --target whisper
bash apps/macos/accelerator/link.sh "$src" "$build" "$out" "$app/Contents/Helpers/WhisperAccelerator.app"
