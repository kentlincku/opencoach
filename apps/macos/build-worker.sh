#!/bin/bash
set -euo pipefail
dir=$1
app=$2
base=sherpa-onnx-v1.12.29-osx-universal2-shared
archive="${SHERPA_ARCHIVE:-$dir/$base.tar.bz2}"
if [[ ! -f "$archive" ]]; then
    curl -fsSL --retry 3 "https://github.com/k2-fsa/sherpa-onnx/releases/download/v1.12.29/$base.tar.bz2" -o "$dir/engine.download"
    mv "$dir/engine.download" "$archive"
fi
echo "3d99ec5ae21e9697a96b723eb4f2139e8afe1127db160ccbe5f5dda334d09d47  $archive" | shasum -a 256 -c -
lib=libonnxruntime.1.23.2.dylib
api=libsherpa-onnx-c-api.dylib
tar -xjf "$archive" -C "$dir" "$base/lib/$lib" "$base/lib/$api" "$base/include/sherpa-onnx/c-api/c-api.h"
frameworks="$app/Contents/Frameworks"
mkdir -p "$frameworks"
for f in "$lib" "$api"; do
    lipo "$dir/$base/lib/$f" -thin arm64 -output "$frameworks/$f"
    codesign --force --sign - --timestamp=none "$frameworks/$f"
done
worker="$app/Contents/MacOS/VoiceWorker"
clang++ -arch arm64 -mmacosx-version-min=13.4 -std=c++17 -Os -I"$dir/$base/include" \
    -L"$frameworks" -lsherpa-onnx-c-api -Wl,-rpath,@executable_path/../Frameworks \
    apps/macos/VoiceWorker.cpp -o "$worker"
codesign --force --sign - --timestamp=none "$worker"
cp apps/macos/models.json "$app/Contents/Resources/"
cp -R apps/macos/Licenses "$app/Contents/Resources/"
