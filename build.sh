#!/bin/zsh
set -eu
cd -- "${0:A:h}"

stage="$(mktemp -d "${TMPDIR:-/tmp}/macsearch-build.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
app="$stage/MacSearch.app"
binary="$app/Contents/MacOS/FileSearch"

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/*.svg "$app/Contents/Resources/"
cp Resources/MacSearch.icns "$app/Contents/Resources/MacSearch.icns"
cp Info.plist "$app/Contents/Info.plist"

compile() {
    local arch="$1"
    swiftc -module-cache-path "$stage/cache-$arch" -parse-as-library -swift-version 6 -O \
        -module-name FileSearch -target "$arch-apple-macosx14.0" \
        Sources/FileSearch.swift Sources/HotKey.swift -o "$stage/FileSearch-$arch"
}

compile arm64 &
arm_job=$!
compile x86_64 &
intel_job=$!

build_status=0
wait "$arm_job" || build_status=$?
wait "$intel_job" || build_status=$?
(( build_status == 0 )) || exit "$build_status"

lipo -create "$stage/FileSearch-arm64" "$stage/FileSearch-x86_64" -output "$binary"
codesign --force --sign - "$app"
ditto -c -k --keepParent "$app" "$stage/MacSearch-macOS.zip"
ditto -x -k "$stage/MacSearch-macOS.zip" "$stage/check"
codesign --verify --strict --all-architectures "$stage/check/MacSearch.app"
lipo "$stage/check/MacSearch.app/Contents/MacOS/FileSearch" -verify_arch arm64 x86_64
rm -rf "$PWD/MacSearch.app"
ditto "$app" "$PWD/MacSearch.app"
codesign --verify --strict --all-architectures "$PWD/MacSearch.app"
mv -f "$stage/MacSearch-macOS.zip" "$PWD/MacSearch-macOS.zip"
printf '%s\n' "$PWD/MacSearch.app" "$PWD/MacSearch-macOS.zip"
