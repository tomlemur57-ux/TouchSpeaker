#!/usr/bin/env python3
"""Type-check and exercise the production terminal renderer without a trackpad.

Only the clock, terminal dimensions and output device are substituted. Canvas,
scene drawings, text widths, playback state and ActivityRenderer are extracted
from their real source files so this does not maintain a second renderer.
"""
import os
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1]
main = (root / "Sources/main.swift").read_text()
playback = (root / "Sources/Playback.swift").read_text()


def section(source, start, end):
    begin = source.index(start)
    return source[begin:source.index(end, begin)]


parts = [
    section(playback, "final class PlaybackControls", "func currentOutputStrength"),
    section(playback, "func playbackClean", "func playbackKeys"),
    section(main, "enum Scene", "let partCount"),
    section(main, "func fillScreen", "func terminalSize"),
    section(main, "struct Cell", "func draw(_ cv:"),
    section(main, "let rollNotes", "func sing()"),
    section(main, "let heartArt", "func drawSay"),
    section(playback, "final class ActivityRenderer", "func playMusicFrames"),
]
output = root / ".build/tests"
output.mkdir(parents=True, exist_ok=True)
subset = output / "RendererSubset.swift"
subset.write_text("import Foundation\n#if canImport(Darwin)\nimport Darwin\n#endif\n" + "\n".join(parts))
compiler = os.environ.get("NOSPEAKER_TEST_SWIFTC", "swiftc")
binary = output / "renderer-tests"
subprocess.run([compiler, "-swift-version", "5", "-O", str(subset),
                str(root / "tests/renderer_tests.swift"), "-o", str(binary)],
               check=True, timeout=90)
subprocess.run([str(binary)], check=True, timeout=15)
