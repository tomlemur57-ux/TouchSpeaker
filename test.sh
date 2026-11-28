#!/bin/sh
# Portable logic tests; on a Mac this also tests real file decoding/import.
set -eu
nospeaker_root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$nospeaker_root"
nospeaker_test_compiler=${NOSPEAKER_TEST_SWIFTC:-swiftc}
mkdir -p .build/tests
if [ "$(uname -s)" = Darwin ]; then
    /bin/sh ./build.sh --native
    ./.build/nospeaker --help >/dev/null
    ./.build/nospeaker --version
    printf 'Native macOS build and help startup passed.\n'
fi
"$nospeaker_test_compiler" -swift-version 5 -O Sources/Options.swift tests/options_tests.swift -o .build/tests/options-tests
.build/tests/options-tests
"$nospeaker_test_compiler" -swift-version 5 -O Sources/MotorHealth.swift tests/motor_health_tests.swift -o .build/tests/motor-health-tests
.build/tests/motor-health-tests
"$nospeaker_test_compiler" -swift-version 5 -O Sources/MusicAnalysis.swift Sources/AudioLibrary.swift tests/music_tests.swift -o .build/tests/music-tests
TEST_MP3_FIXTURE="$nospeaker_root/tests/fixtures/synthetic-tone.mp3" .build/tests/music-tests
if command -v python3 >/dev/null 2>&1; then
    NOSPEAKER_TEST_SWIFTC="$nospeaker_test_compiler" python3 tests/run_playback_control_tests.py
    NOSPEAKER_TEST_SWIFTC="$nospeaker_test_compiler" python3 tests/run_renderer_tests.py
else
    printf 'Optional playback timing tests need Python 3.\n'
fi
"$nospeaker_test_compiler" -swift-version 5 -O Sources/Dashboard.swift Sources/MusicAnalysis.swift Sources/AudioLibrary.swift tests/dashboard_driver.swift -o .build/tests/dashboard-driver
if command -v python3 >/dev/null 2>&1 && python3 -c 'import pexpect' >/dev/null 2>&1; then
    python3 tests/dashboard_pty.py .build/tests/dashboard-driver
else
    printf 'Dashboard compiled. Optional PTY tests need Python 3 with pexpect.\n'
fi
"$nospeaker_test_compiler" -frontend -parse Sources/*.swift
printf 'Swift syntax parsing passed.\n'
if [ "$(uname -s)" != Darwin ]; then
    printf 'macOS decoding, framework type checking and trackpad playback need a Mac.\n'
fi
