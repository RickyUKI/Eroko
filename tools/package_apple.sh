#!/usr/bin/env bash
set -euo pipefail
root="$PWD"
out="$root/test"
project="$root/clients/apple/Eroko.xcodeproj"
version=$(node tools/platform_build.mjs metadata)
name=$(sed -n 's/^version=//p' <<< "$version")
number=$(sed -n 's/^build_number=//p' <<< "$version")
prefix="Eroko-$name-$number"
ipa="$prefix-ios-arm64-unsigned.ipa"
mac_zip="$prefix-macos-universal-adhoc.zip"
derived="$(python3 -B tools/release_caches.py apple-derived)"
mkdir -p "$out/distribution" "$out/apple-payload/Payload"

build_app() {
  local platform=$1
  shift
  xcodebuild -project "$project" -scheme Eroko -configuration Release \
    -destination "generic/platform=$platform" -derivedDataPath "$derived" "$@" build
}

build_app iOS CODE_SIGNING_ALLOWED=NO
ios="$derived/Build/Products/Release-iphoneos/Eroko.app"
lipo "$ios/Eroko" -verify_arch arm64
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$ios/Info.plist")" = 'app.eroko.reader'
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$ios/Info.plist")" = "$name"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$ios/Info.plist")" = "$number"
test "$(/usr/libexec/PlistBuddy -c 'Print UIDeviceFamily:0' "$ios/Info.plist")" -eq 1
test "$(/usr/libexec/PlistBuddy -c 'Print UIDeviceFamily:1' "$ios/Info.plist")" -eq 2
ditto "$ios" "$out/apple-payload/Payload/Eroko.app"
ditto -c -k --keepParent "$out/apple-payload/Payload" "$out/distribution/$ipa"

build_app macOS ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=
mac="$derived/Build/Products/Release/Eroko.app"
lipo "$mac/Contents/MacOS/Eroko" -verify_arch arm64 x86_64
codesign --verify --deep --strict "$mac"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$mac/Contents/Info.plist")" = "$name"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$mac/Contents/Info.plist")" = "$number"
ditto -c -k --keepParent "$mac" "$out/distribution/$mac_zip"
(
  cd "$out/distribution"
  shasum -a 256 "$ipa" > "${ipa%.ipa}.sha256"
  shasum -a 256 "$mac_zip" > "$mac_zip.sha256"
)
