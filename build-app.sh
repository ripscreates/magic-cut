#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
project="$PWD"
mkdir -p "$project/.build-cache/clang" "$project/dist"
export CLANG_MODULE_CACHE_PATH="$project/.build-cache/clang"
export SWIFT_MODULECACHE_PATH="$project/.build-cache/clang"
swift build --disable-sandbox -c release --product MagicCut
bin_dir="$(swift build --disable-sandbox -c release --show-bin-path)"
app="$project/dist/Magic Cut.app"
mkdir -p "$app/Contents/MacOS"
cp "$bin_dir/MagicCut" "$app/Contents/MacOS/MagicCut"
cp "$project/Info.plist" "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "Built $app"
