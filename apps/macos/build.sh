#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out="${AAF_BUILD_DIR:-$PWD/.build/mac-native}"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$out/target}"
export MACOSX_DEPLOYMENT_TARGET=13.0
app="$out/OpenCoach Native.app"
exe="$app/Contents/MacOS/OpenCoach"
resources="$app/Contents/Resources"
mkdir -p "$resources" "$app/Contents/MacOS" "$out/AppIcon.iconset"
cp apps/macos/Info.plist "$app/Contents/"
bash apps/macos/build-worker.sh "$out" "$app"
if [[ "${OPENCOACH_ACCELERATED:-1}" == 1 ]]; then
    bash apps/macos/accelerator/build.sh "$out" "$app"
elif [[ -e "$app/Contents/Helpers/WhisperAccelerator.app" ]]; then
    echo "Use a separate output directory for the slim build." >&2
    exit 1
fi
for size in 16 32 128 256 512; do
  cp "build/icons/${size}x${size}.png" "$out/AppIcon.iconset/icon_${size}x${size}.png"
  n=$((size*2))
  cp "build/icons/${n}x${n}.png" "$out/AppIcon.iconset/icon_${size}x${size}@2x.png"
done
iconutil -c icns "$out/AppIcon.iconset" -o "$resources/AppIcon.icns"
node apps/macos/catalog.cjs "$resources/catalog.json"
manifest=native/coach-core/Cargo.toml
cargo test --offline --locked --manifest-path "$manifest"
cargo build --release --offline --locked --manifest-path "$manifest"
swiftc -target arm64-apple-macosx13.0 -swift-version 5 -parse-as-library -Osize -whole-module-optimization \
  -module-cache-path "$out/swift-cache" -import-objc-header native/coach-core/coach.h \
  apps/macos/*.swift "$CARGO_TARGET_DIR/release/libcoach_core.a" -Xlinker -dead_strip -o "$exe"
strip -x "$exe"
xcrun vtool -show-build "$exe" | grep -E 'minos 13(\.0)?$'
otool -l "$exe" | awk '/cmd LC_LOAD/ { kind = $2 }
    /name .*FoundationModels.framework/ && kind != "LC_LOAD_WEAK_DYLIB" { exit 1 }'
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --deep "$app"
plutil -lint "$app/Contents/Info.plist"
otool -L "$exe"
"$exe" --self-test
du -sh "$app"
ditto -c -k --keepParent "$app" "$out/OpenCoach-Native.zip"
