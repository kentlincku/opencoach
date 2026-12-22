#!/bin/bash
set -euo pipefail
dir=$1
app=$2
tmp="${AAF_COMPILE_DIR:-$dir}/voice-deps"
mkdir -p "$tmp" "$app/Contents/Frameworks"
base=sherpa-onnx-v1.12.29-osx-universal2-static
ort=onnxruntime-osx-universal2-1.23.2
src=sherpa-onnx-1.12.29
lib=libonnxruntime.1.23.2.dylib
fetch() {
    local path="$1" url="$2" digest="$3"
    if [[ ! -f "$path" ]]; then
        curl -fsSL --retry 3 "$url" -o "$tmp/archive.part"
        echo "$digest  $tmp/archive.part" | shasum -a 256 -c -
        mv "$tmp/archive.part" "$path"
    fi
    echo "$digest  $path" | shasum -a 256 -c -
}
archive="${SHERPA_STATIC_ARCHIVE:-$tmp/$base.tar.bz2}"
source_tgz="${SHERPA_SOURCE_ARCHIVE:-$tmp/$src.tgz}"
runtime="${ORT_ARCHIVE:-$tmp/$ort.tgz}"
fetch "$archive" "https://github.com/k2-fsa/sherpa-onnx/releases/download/v1.12.29/$base.tar.bz2" \
    773e3da872c36bb050cbd7cb6d50852c7c4d127155e85fc21f6115215c521e30
fetch "$source_tgz" https://codeload.github.com/k2-fsa/sherpa-onnx/tar.gz/refs/tags/v1.12.29 \
    59e03b6a399664415090b873e6960a8dd5058b998d2db2b5222110c7d492e553
fetch "$runtime" "https://github.com/microsoft/onnxruntime/releases/download/v1.23.2/$ort.tgz" \
    49ae8e3a66ccb18d98ad3fe7f5906b6d7887df8a5edd40f49eb2b14e20885809

# Use the upstream static components with one locally compiled Kokoro object.
# The ORT library remains dynamic. Neither the static ORT nor CLI tools ship.
libs=()
members=()
for name in sherpa-onnx-{c-api,core,fst,fstfar,kaldifst-core} espeak-ng piper_phonemize \
            kaldi-{decoder-core,native-fbank-core} kissfft-float ssentencepiece_core ucd; do
    members+=("$base/lib/lib$name.a")
    libs+=("$tmp/$base/lib/lib$name.a")
done
tar -xqjf "$archive" -C "$tmp" "${members[@]}"
tar -xzf "$source_tgz" -C "$tmp" "$src/sherpa-onnx/csrc" "$src/sherpa-onnx/c-api/c-api.h"
tar -xzf "$runtime" -C "$tmp" "$ort/include" "$ort/lib/$lib"
model="$tmp/$src/sherpa-onnx/csrc/offline-tts-kokoro-model.cc"
patch -s -F0 -o "$tmp/kokoro.cc" "$model" < apps/macos/kokoro-session.patch

frameworks="$app/Contents/Frameworks"
lipo "$tmp/$ort/lib/$lib" -thin arm64 -output "$frameworks/$lib"
codesign --force --sign - --timestamp=none "$frameworks/$lib"
worker="$app/Contents/MacOS/VoiceWorker"
clang++ -arch arm64 -mmacosx-version-min=13.4 -std=c++17 -Os \
    -I"$tmp/$src" -I"$tmp/$ort/include" apps/macos/VoiceWorker.cpp "$tmp/kokoro.cc" \
    "${libs[@]}" "$frameworks/$lib" -Wl,-dead_strip -Wl,-rpath,@executable_path/../Frameworks -o "$worker"
strip -x "$worker"
codesign --force --sign - --timestamp=none "$worker"
cp apps/macos/models.json "$app/Contents/Resources/"
cp -R apps/macos/Licenses "$app/Contents/Resources/"
