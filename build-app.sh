#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
project="$PWD"
arch="${1:-native}"
case "$arch" in
    native) arch="$(uname -m)" ;;
    arm64|x86_64|universal) ;;
    *) echo "Usage: $0 [native|arm64|x86_64|universal]" >&2; exit 2 ;;
esac
mkdir -p "$project/.build-cache/clang" "$project/dist"
export CLANG_MODULE_CACHE_PATH="$project/.build-cache/clang"
export SWIFT_MODULECACHE_PATH="$project/.build-cache/clang"
export MACOSX_DEPLOYMENT_TARGET=13.0

build_arch() {
    local target="$1" scratch="$project/.build/$1"
    swift build --disable-sandbox --scratch-path "$scratch" --arch "$target" -c release --product MagicCut >&2
    swift build --disable-sandbox --scratch-path "$scratch" --arch "$target" -c release --show-bin-path
}

app="$project/dist/Magic Cut.app"
mkdir -p "$app/Contents/MacOS"
if [ "$arch" = universal ]; then
    arm_dir="$(build_arch arm64)"
    intel_dir="$(build_arch x86_64)"
    lipo -create "$arm_dir/MagicCut" "$intel_dir/MagicCut" -output "$app/Contents/MacOS/MagicCut"
else
    bin_dir="$(build_arch "$arch")"
    cp "$bin_dir/MagicCut" "$app/Contents/MacOS/MagicCut"
fi
cp "$project/Info.plist" "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "Built $app ($arch)"
