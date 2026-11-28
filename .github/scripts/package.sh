#!/bin/sh
set -eu

touchspeaker_root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$touchspeaker_root"
[ -x .build/nospeaker ] || { printf 'Build the universal executable first.\n' >&2; exit 1; }
xcrun lipo .build/nospeaker -verify_arch arm64 x86_64

mkdir -p dist
touchspeaker_stage=$(mktemp -d "$touchspeaker_root/dist/package.XXXXXX")
trap 'rm -rf -- "$touchspeaker_stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$touchspeaker_stage/TouchSpeaker"
cp .build/nospeaker "$touchspeaker_stage/TouchSpeaker/touchspeaker"
cp LICENSE NOTICE "$touchspeaker_stage/TouchSpeaker/"
cp -R LICENSES "$touchspeaker_stage/TouchSpeaker/"

cat > "$touchspeaker_stage/TouchSpeaker/Start-TouchSpeaker.command" <<'LAUNCHER'
#!/bin/sh
touchspeaker_root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
"$touchspeaker_root/touchspeaker" "$@"
touchspeaker_status=$?
if [ "$touchspeaker_status" -ne 0 ] && [ -t 0 ]; then
    printf '\nPress Return to close this window. '
    IFS= read -r touchspeaker_answer
fi
exit "$touchspeaker_status"
LAUNCHER
chmod 755 "$touchspeaker_stage/TouchSpeaker/touchspeaker" "$touchspeaker_stage/TouchSpeaker/Start-TouchSpeaker.command"

cat > "$touchspeaker_stage/TouchSpeaker/README.md" <<'README'
# TouchSpeaker

An interactive terminal dashboard for making sound through a Mac's Force Touch trackpad.

Open `Start-TouchSpeaker.command`, or run `./touchspeaker` from Terminal in this folder.
This download includes a compiled executable for Apple Silicon and Intel Macs; no compiler is required.

Choose speech, melody, beat, rap, heartbeat, tone sweep, touch instrument, or your own MP3s.
Use arrows and Return to select an activity. B/Escape returns to the previous menu; Q quits at home.
During an activity, Space pauses/resumes, R restarts, L toggles looping, and B/Escape returns.
Custom songs also support left/right arrows to seek five seconds.
When an activity finishes, R replays it and Enter returns to the dashboard.
Import songs through Custom songs using the file picker or a pasted/dragged local file path.
Search the song library with /; press D to remove a selected import.
Settings includes a 1 kHz sound test and a trackpad diagnostic report.

Requires macOS 12+ on Apple Silicon or macOS 13+ on Intel, and a compatible Force Touch trackpad for playback.
Songs are rendered as simplified haptic tones. The motor is not a full-range audio speaker.
The executable has an ad-hoc code signature; this is not a notarized Developer ID release.

Source and full instructions: https://github.com/tomlemur57-ux/TouchSpeaker
Original haptic engine: Cody Collier's nospeaker, https://github.com/os6/nospeaker
See LICENSE, NOTICE, and LICENSES for license terms and attribution.
README

{
    ./.build/nospeaker --version
    printf 'Source commit: '
    git rev-parse HEAD
    printf 'Architectures: '
    xcrun lipo -archs .build/nospeaker
} > "$touchspeaker_stage/TouchSpeaker/BUILD.txt"
(cd "$touchspeaker_stage/TouchSpeaker" && shasum -a 256 touchspeaker > SHA256SUMS)
/usr/bin/ditto -c -k --keepParent --norsrc "$touchspeaker_stage/TouchSpeaker" "$touchspeaker_stage/TouchSpeaker-macos-universal.zip"
mv -f "$touchspeaker_stage/TouchSpeaker-macos-universal.zip" dist/TouchSpeaker-macos-universal.zip
printf 'Packaged dist/TouchSpeaker-macos-universal.zip\n'
