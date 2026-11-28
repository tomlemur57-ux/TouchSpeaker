#!/usr/bin/env python3
"""Run production playback state/timing with mocked trackpad output, on any OS.

Extract the real control class and playback loop, rather than maintaining a
second implementation. AVFoundation, terminal UI, and physical haptics are
outside this test's scope. Requires Swift and Python 3.
"""
import os
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1]
source = (root / "Sources/Playback.swift").read_text()
controls = source[source.index("final class PlaybackControls"):source.index("func playbackClean")]
loop = source[source.index("func playMusicFrames"):source.index("func runActivity")]
output = root / ".build/tests"
output.mkdir(parents=True, exist_ok=True)
subset = output / "PlaybackControlSubset.swift"
subset.write_text("import Foundation\n#if canImport(Darwin)\nimport Darwin\n#else\nimport Glibc\n#endif\n" + controls + loop)
compiler = os.environ.get("NOSPEAKER_TEST_SWIFTC", "swiftc")
binary = output / "playback-control-tests"
subprocess.run([compiler, "-swift-version", "5", "-O", str(subset),
                str(root / "Sources/MusicAnalysis.swift"),
                str(root / "tests/playback_control_tests.swift"), "-o", str(binary)], check=True)
subprocess.run([str(binary)], check=True, timeout=10)
