#!/usr/bin/env python3
"""Drive the actual Swift dashboard and test-only child stub through a PTY.

Usage: python3 tests/dashboard_pty.py .build/tests/dashboard-driver
Requires Python 3 and pexpect (test dependency only, never app dependency).
"""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import termios
import time
import unicodedata

import pexpect

binary = str(Path(sys.argv[1]).resolve())
passed = 0


def check(condition, message):
    global passed
    if not condition:
        raise AssertionError(message)
    passed += 1


def spawn(env, *, plain=False, dimensions=(20, 60)):
    child = pexpect.spawn(binary, ["--plain"] if plain else [], encoding="utf-8",
                          timeout=8, dimensions=dimensions, env=env)
    child.expect("DASHBOARD")
    return child


with tempfile.TemporaryDirectory(prefix="nospeaker-dashboard-tests-") as directory:
    env = {**os.environ, "TERM": "xterm-256color", "NOSPEAKER_DASHBOARD_TEST_HOME": directory}
    result = subprocess.run([binary, "--plain"], input="9\nb\n8\nb\nq\n", text=True,
                            capture_output=True, timeout=10, env=env)
    check(result.returncode == 0 and "DASHBOARD-EXIT 0" in result.stdout, "plain menu exit")
    check("SETTINGS" in result.stdout and "CUSTOM SONGS" in result.stdout, "plain submenus")

    child = spawn(env)
    child.send("b"); child.expect("DASHBOARD")
    child.send("\x1b"); child.expect("DASHBOARD")
    check(True, "back at home keeps dashboard open")
    child.send("\x1b[B\r")
    child.expect(r"CHILD-ARGUMENTS (.*?)\r\n")
    args = json.loads(child.match.group(1))
    check(args[:2] == ["--mode", "melody"], "arrow navigation launches melody")
    child.expect("DASHBOARD")
    child.send("1"); child.expect("What should your trackpad say")
    child.send("erase this\x15")
    text = 'hällo 👋 \'quoted\' "double" $(literal)'
    child.send(text + "\r")
    child.expect(r"CHILD-ARGUMENTS (.*?)\r\n")
    args = json.loads(child.match.group(1))
    expected_speech = ["--mode", "speech", "--text", text]
    # Darwin's Process argument conversion uses decomposed Unicode. Compare
    # equivalent text while keeping the command and argument boundaries exact.
    speech_matches = (len(args) >= 4 and args[:3] == expected_speech[:3] and
                      unicodedata.normalize("NFC", args[3]) == unicodedata.normalize("NFC", text))
    check(speech_matches,
          f"UTF-8, Ctrl-U and literal shell syntax: received={args[:4]!r}, expected={expected_speech!r}")
    check("--dashboard-child" in args and args[-2:] == ["--strength", "0.7"], "playback settings passed")
    child.expect("What should your trackpad say")
    child.send("\x1b"); child.expect("DASHBOARD")
    child.setwinsize(12, 40)
    child.send("\x1b[F\r"); child.expect("HELP")
    child.send("1"); child.expect("CONTROLS")
    child.send("\x1b[B"); child.send("\x1b"); child.expect("HELP")
    child.send("b"); child.expect("DASHBOARD")
    check(True, "small-terminal scroll, help and back navigation")
    child.send("7"); child.expect("CHILD-INPUT-READY")
    child.send("typed in child\r"); child.expect("CHILD-INPUT typed in child")
    child.expect("DASHBOARD")
    # Reading succeeded, proving foreground terminal ownership (a background
    # Process would stop with SIGTTIN). The parent is foreground again now.
    check(os.tcgetpgrp(child.child_fd) == child.pid, "child keyboard input and parent foreground restoration")
    child.send("q"); child.expect("DASHBOARD-EXIT 0"); child.expect(pexpect.EOF)
    check(True, "quit after repeated activities")

    child = spawn(env)
    child.send("7"); child.expect("CHILD-INPUT-READY")
    child.send("\x03")
    child.expect("Press Return to return to the dashboard:"); child.send("\r")
    child.expect("DASHBOARD")
    child.send("2"); child.expect("CHILD-ARGUMENTS"); child.expect("DASHBOARD")
    child.send("q"); child.expect("DASHBOARD-EXIT 0"); child.expect(pexpect.EOF)
    check(True, "Ctrl-C stops child and dashboard remains reusable")

    child = spawn(env)
    child.send("4"); child.expect("status 7")
    child.expect("Press Return to return to the dashboard:"); child.send("\r")
    child.expect("DASHBOARD"); child.send("q"); child.expect(pexpect.EOF)
    check(True, "native child errors remain visible and return to dashboard")


    child = spawn(env)
    child.send("8"); child.expect("CUSTOM SONGS")
    child.send("1"); child.expect("IMPORT SONG")
    child.send("2" if sys.platform == "darwin" else "1")
    child.expect("Paste a path")
    child.send("/does/not/exist.mp3\r")
    child.expect("could not be opened")
    child.send("\r"); child.expect("CUSTOM SONGS")
    child.send("b"); child.expect("DASHBOARD")
    child.send("q"); child.expect(pexpect.EOF)
    check(True, "missing song error returns to usable library")

    child = spawn(env)
    child.send("9"); child.expect("SETTINGS")
    child.send("3"); child.expect("STRENGTH")
    child.send("1"); child.expect("SETTINGS")
    child.send("b"); child.expect("DASHBOARD")
    child.send("q"); child.expect(pexpect.EOF)
    settings = json.loads((Path(directory) / "settings.json").read_text())
    check(settings["strength"] == 0.25, "settings persist")
    child = spawn(env)
    child.send("2"); child.expect(r"CHILD-ARGUMENTS (.*?)\r\n")
    args = json.loads(child.match.group(1))
    check(args[-2:] == ["--strength", "0.25"], "saved settings used on next launch")
    child.expect("DASHBOARD"); child.send("q"); child.expect(pexpect.EOF)

    # Run under a real foreground shell and compare all termios fields before
    # and after. The shell remains alive, so its PTY can still be inspected.
    shell = pexpect.spawn("/bin/sh", ["-i"], encoding="utf-8", timeout=8,
                          dimensions=(20, 60), env={**env, "PS1": "NS-TEST-SHELL> "})
    shell.expect("NS-TEST-SHELL> ")
    baseline = termios.tcgetattr(shell.child_fd)
    shell.sendline("'" + binary.replace("'", "'\\''") + "'")
    shell.expect("DASHBOARD"); shell.send("q"); shell.expect("DASHBOARD-EXIT 0")
    shell.expect("NS-TEST-SHELL> ")
    check(termios.tcgetattr(shell.child_fd) == baseline, "terminal settings restored after normal exit")
    check(os.tcgetpgrp(shell.child_fd) == shell.pid, "foreground group returned to shell")
    shell.sendline("exit"); shell.expect(pexpect.EOF)

    child = spawn(env)
    os.kill(child.pid, signal.SIGTERM)
    child.expect("DASHBOARD-EXIT 0"); child.expect(pexpect.EOF)
    check(True, "SIGTERM cleans up and exits")

print(f"{passed} dashboard/PTY checks passed (real UI, simulated haptic child).")
