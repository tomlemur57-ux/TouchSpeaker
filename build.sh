#!/bin/sh
# Build locally using Apple's Swift compiler. No network downloads or packages.
set -eu
nospeaker_root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$nospeaker_root"
fail() { printf '\nTouchSpeaker: %s\n\n' "$1" >&2; exit 1; }
[ "$(uname -s)" = Darwin ] || fail 'This app builds and runs on macOS; it plays a Force Touch trackpad.'
mode=${1:-native}
case "$mode" in native|--native|--universal) ;; *) fail 'Usage: ./build.sh [--native | --universal]' ;; esac
[ "$#" -le 1 ] || fail 'Usage: ./build.sh [--native | --universal]'
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find swiftc >/dev/null 2>&1; then
    fail 'Install Apple Command Line Tools once with: xcode-select --install
After the installation finishes, open Start-TouchSpeaker.command again.'
fi
nospeaker_compiler=$(xcrun --find swiftc)
nospeaker_sdk=$(xcrun --sdk macosx --show-sdk-path)
[ -d "$nospeaker_sdk" ] || fail 'The macOS SDK could not be found. Update the Command Line Tools.'
version=$("$nospeaker_compiler" --version | sed -n 's/.*Swift version \([0-9]*\)\.\([0-9]*\).*/\1 \2/p' | head -n 1)
set -- $version
[ "$#" -eq 2 ] || fail 'Could not determine the Swift compiler version.'
if [ "$1" -lt 5 ] || { [ "$1" -eq 5 ] && [ "$2" -lt 7 ]; }; then
    fail 'Swift 5.7 or later is required. Update Apple Command Line Tools.'
fi
mkdir -p .build
nospeaker_stage=$(mktemp -d "$nospeaker_root/.build/build.XXXXXX")
trap 'rm -rf -- "$nospeaker_stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
compile() {
    "$nospeaker_compiler" -swift-version 5 -O -sdk "$nospeaker_sdk" -target "$1" \
        Sources/*.swift -o "$2"
}
if [ "$mode" = --universal ]; then
    printf 'Building for Apple Silicon and Intel…\n'
    compile arm64-apple-macos12 "$nospeaker_stage/arm64"
    compile x86_64-apple-macos13 "$nospeaker_stage/x86_64"
    xcrun lipo -create "$nospeaker_stage/arm64" "$nospeaker_stage/x86_64" -output "$nospeaker_stage/nospeaker"
else
    case "$(uname -m)" in
        arm64) target=arm64-apple-macos12 ;;
        x86_64) target=x86_64-apple-macos13 ;;
        *) fail 'This build supports Apple Silicon and Intel Macs.' ;;
    esac
    printf 'Building TouchSpeaker for this Mac…\n'
    compile "$target" "$nospeaker_stage/nospeaker"
fi
# Ad-hoc signing is local to this build. No Developer ID or notarization is claimed.
/usr/bin/codesign --force --sign - "$nospeaker_stage/nospeaker"
chmod 755 "$nospeaker_stage/nospeaker"
mv -f "$nospeaker_stage/nospeaker" "$nospeaker_root/.build/nospeaker"
printf 'Built successfully. Start with ./touchspeaker\n'
