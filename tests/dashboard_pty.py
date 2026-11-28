#!/usr/bin/env python3
"""Drive the actual Swift dashboard and test-only child stub through a PTY.

Usage: python3 tests/dashboard_pty.py .build/tests/dashboard-driver
Requires Python 3 and pexpect (test dependency only, never app dependency).
"""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import termios
import unicodedata
import uuid

import pexpect

binary = str(Path(sys.argv[1]).resolve())
passed = 0


def check(condition, message):
    global passed
    if not condition:
        raise AssertionError(message)
    passed += 1


def spawn(env, *, plain=False, dimensions=(20, 60), arguments=()):
    child = pexpect.spawn(binary, (["--plain"] if plain else []) + list(arguments),
                          encoding="utf-8", timeout=8, dimensions=dimensions, env=env)
    child.expect("DASHBOARD")
    child.expect("q  Quit")
    return child


def child_arguments(child):
    child.expect(r"CHILD-ARGUMENTS (.*?)\r\n")
    return json.loads(child.match.group(1))


def option(arguments, name):
    return arguments[arguments.index(name) + 1]


def quit_dashboard(child):
    child.send("q")
    child.expect("DASHBOARD-EXIT 0")
    child.expect(pexpect.EOF)


with tempfile.TemporaryDirectory(prefix="nospeaker-dashboard-tests-") as directory:
    root = Path(directory)
    env = {**os.environ, "TERM": "xterm-256color", "NOSPEAKER_DASHBOARD_TEST_HOME": directory}
    result = subprocess.run([binary, "--plain"], input="9\nb\n8\nb\nq\n", text=True,
                            capture_output=True, timeout=10, env=env)
    check(result.returncode == 0 and "DASHBOARD-EXIT 0" in result.stdout, "plain menu exit")
    check("SETTINGS" in result.stdout and "CUSTOM SONGS" in result.stdout, "plain submenus")
    check("\x1b" not in result.stdout, "plain output contains no terminal control sequences")

    child = spawn(env)
    child.send("b"); child.expect(pexpect.TIMEOUT, timeout=0.15)
    child.send("\x1b"); child.expect(pexpect.TIMEOUT, timeout=0.15)
    check(child.isalive(), "back at home keeps dashboard open without unnecessary redraw")
    child.send("\x1b[B")
    child.expect("play the original tune")
    check("\x1b[2J" not in child.before, "moving selection redraws changed rows without clearing the screen")
    child.send("\r")
    args = child_arguments(child)
    check(args[:2] == ["--mode", "melody"], "arrow navigation launches melody")
    child.expect("DASHBOARD")
    child.send("1"); child.expect("What should your trackpad say")
    child.send("erase this\x15")
    text = 'hällo 👋 \'quoted\' "double" $(literal)'
    child.send(text + "\r")
    args = child_arguments(child)
    # Darwin's Process argument conversion uses decomposed Unicode. Compare
    # equivalent text while keeping the command and argument boundaries exact.
    speech_matches = (len(args) >= 4 and args[:3] == ["--mode", "speech", "--text"] and
                      unicodedata.normalize("NFC", args[3]) == unicodedata.normalize("NFC", text))
    check(speech_matches, f"UTF-8, Ctrl-U and literal shell syntax: received={args[:4]!r}")
    check("--dashboard-child" in args and option(args, "--strength") == "1.0", "new settings use full original output")
    check("--dark" in args, "dashboard theme is passed to playback")
    child.expect("What should your trackpad say")
    child.send("\x15ac\x1b[Db\r")
    args = child_arguments(child)
    check(option(args, "--text") == "abc", "speech supports insertion at the cursor")
    child.expect("What should your trackpad say")
    child.send("\x1b"); child.expect("DASHBOARD"); child.expect("q  Quit")
    child.setwinsize(12, 40)
    child.expect("DASHBOARD")
    check("\x1b[2J" in child.before, "idle terminal resize refreshes the layout without a key press")
    child.send("\x1b[F\r"); child.expect("HELP")
    child.send("1"); child.expect("CONTROLS")
    child.send("\x1b[6~"); child.send("\x1b"); child.expect("HELP")
    child.send("b"); child.expect("DASHBOARD")
    check(True, "small-terminal paging, help and back navigation")
    child.send("7"); child.expect("CHILD-INPUT-READY")
    child.send("typed in child\r"); child.expect("CHILD-INPUT typed in child")
    child.expect("DASHBOARD")
    check(os.tcgetpgrp(child.child_fd) == child.pid, "child keyboard input and parent foreground restoration")
    quit_dashboard(child)
    check(True, "quit after repeated activities")
    check("lastSpeech" not in json.loads((root / "settings.json").read_text()), "spoken text is not saved to disk")

    child = spawn(env)
    child.send("7"); child.expect("CHILD-INPUT-READY")
    child.send("\x03"); child.expect("DASHBOARD")
    check("Press Return" not in child.before, "Ctrl-C returns immediately after intentional child interruption")
    child.send("2"); child_arguments(child); child.expect("DASHBOARD")
    quit_dashboard(child)
    check(True, "Ctrl-C stops child and dashboard remains reusable")

    child = spawn(env)
    child.send("4"); child.expect("status 7")
    child.expect("Press Return to return to the dashboard:"); child.send("\r")
    child.expect("DASHBOARD"); quit_dashboard(child)
    check(True, "native child errors remain visible and return to dashboard")

    child = spawn(env)
    child.send("8"); child.expect("CUSTOM SONGS")
    child.send("1"); child.expect("IMPORT SONG")
    child.send("2" if sys.platform == "darwin" else "1")
    child.expect("Paste a path")
    child.send("/does/not/exist.mp3\r")
    child.expect("could not be opened")
    child.send("\r"); child.expect("CUSTOM SONGS")
    child.send("b"); child.expect("DASHBOARD"); quit_dashboard(child)
    check(True, "missing song error returns to usable library")

    if sys.platform == "darwin":
        child = spawn(env)
        child.send("9"); child.expect("SETTINGS")
        child.send("1"); child.expect(r"\d+ installed voices", timeout=12)
        child.send("/system\r\r"); child.expect("SETTINGS")
        child.send("1"); child.expect(r"\d+ installed voices")
        check("Loading installed" not in child.before, "installed voices are cached between visits")
        child.send("\x1b"); child.expect("SETTINGS")
        child.send("b"); child.expect("DASHBOARD")
        child.send("8"); child.expect("CUSTOM SONGS")
        child.send("1"); child.expect("IMPORT SONG")
        child.send("2"); child.expect("Paste a path")
        fixture_path = str((Path(__file__).parent / "fixtures" / "synthetic-tone.mp3").resolve())
        child.send(fixture_path + "\r"); child.expect("SONG READY", timeout=30)
        child.send("\r"); args = child_arguments(child)
        imported_path = Path(option(args, "--file"))
        check(imported_path.exists() and imported_path != Path(fixture_path),
              "native MP3 import reaches Play now and launches the prepared library copy")
        child.expect("CUSTOM SONGS")
        child.send("b"); child.expect("DASHBOARD"); quit_dashboard(child)

    child = spawn(env)
    child.send("9"); child.expect("SETTINGS")
    child.send("3"); child.expect("STRENGTH")
    child.send("25\r"); child.expect("SETTINGS")
    child.send("b"); child.expect("DASHBOARD"); quit_dashboard(child)
    settings = json.loads((root / "settings.json").read_text())
    check(settings["strength"] == 0.25, "typed strength persists")
    child = spawn(env)
    child.send("2"); args = child_arguments(child)
    check(option(args, "--strength") == "0.25", "saved settings used on next launch")
    child.expect("DASHBOARD"); quit_dashboard(child)

    child = spawn(env)
    child.send("9"); child.expect("SETTINGS")
    child.send("3"); child.expect("STRENGTH")
    child.send("\x1b[C+\r"); child.expect("SETTINGS")
    child.send("3"); child.expect("STRENGTH")
    child.send("99\x1b"); child.expect("SETTINGS")
    child.send("4"); child.expect("On")
    child.send("5"); child.expect("THEME")
    child.send("2"); child.expect("SETTINGS")
    child.send("b"); child.expect("DASHBOARD")
    child.send("2"); args = child_arguments(child)
    check(option(args, "--strength") == "0.31", "fine strength adjustment saves and Esc discards edits")
    check("--loop" in args and "--light" in args, "loop and theme defaults reach activity children")
    child.expect("DASHBOARD")
    child.send("9"); child.expect("SETTINGS")
    child.send("6"); child.expect("TRACKPAD DIAGNOSTICS")
    child.send("1"); args = child_arguments(child)
    check("--diagnose" in args and "--loop" not in args, "diagnostics suppresses playback loop")
    child.expect("DIAGNOSTIC-REPORT")
    child.expect("Press Return to return to the dashboard:")
    check(os.tcgetpgrp(child.child_fd) == child.pid, "diagnostic report restores terminal before acknowledgement")
    child.send("\r"); child.expect("TRACKPAD DIAGNOSTICS")
    child.send("2"); args = child_arguments(child)
    check(args[:2] == ["--mode", "test"], "steady tone test is reachable from settings")
    child.expect("TRACKPAD DIAGNOSTICS")
    child.send("b"); child.expect("SETTINGS")
    child.send("b"); child.expect("DASHBOARD")
    child.send("\x1b[F\x1b[A\r"); args = child_arguments(child)
    check(args[:2] == ["--mode", "show"] and "--loop" not in args, "original show keeps its original controls")
    child.expect("DASHBOARD"); quit_dashboard(child)

    # Seed a real local library so search, exact file arguments, and deletion
    # are exercised without depending on a connected haptic actuator.
    entries = []
    fixture = Path(__file__).parent / "fixtures" / "synthetic-tone.mp3"
    for title in ["Alpha", "Café Night", "Zulu"]:
        identifier = str(uuid.uuid4())
        filename = identifier + ".mp3"
        shutil.copyfile(fixture, root / "Songs" / filename)
        entries.append({"id": identifier, "title": title, "filename": filename, "duration": 1.0})
    (root / "songs.json").write_text(json.dumps(entries))
    child = spawn(env)
    child.send("8"); child.expect("CUSTOM SONGS")
    child.send("/cafe\r\r"); args = child_arguments(child)
    check(option(args, "--file") == str(root / "Songs" / entries[1]["filename"]),
          "accent-insensitive search plays the selected song directly")
    child.expect("CUSTOM SONGS")
    child.send("d"); child.expect("REMOVE SONG")
    child.send("1"); child.expect("CUSTOM SONGS")
    check((root / "Songs" / entries[1]["filename"]).exists(), "declining removal keeps the library copy")
    child.send("d"); child.expect("REMOVE SONG")
    child.send("2"); child.expect("CUSTOM SONGS")
    check(not (root / "Songs" / entries[1]["filename"]).exists(), "confirmed removal deletes only the selected library copy")
    check(fixture.exists() and (root / "Songs" / entries[0]["filename"]).exists(), "removal preserves original and other songs")
    child.send("\x15\x1b[F\r"); args = child_arguments(child)
    check(option(args, "--file") == str(root / "Songs" / entries[2]["filename"]), "clearing search restores the full song list")
    child.expect("CUSTOM SONGS")
    child.send("b"); child.expect("DASHBOARD"); quit_dashboard(child)
    settings = json.loads((root / "settings.json").read_text())
    check(settings["lastSongID"] == entries[2]["id"], "last played song is remembered")
    child = spawn(env)
    child.send("8"); child.expect("CUSTOM SONGS")
    child.send("\r"); args = child_arguments(child)
    check(option(args, "--file") == str(root / "Songs" / entries[2]["filename"]), "last song is preselected after restarting")
    child.expect("CUSTOM SONGS"); child.send("b"); child.expect("DASHBOARD"); quit_dashboard(child)

    # Old settings contain none of the new fields. They must retain the user's
    # original output preference and gain safe defaults for the new controls.
    (root / "settings.json").write_text(json.dumps({"voice": "Test Voice", "external": True, "strength": 0.7}))
    child = spawn(env)
    child.send("2"); args = child_arguments(child)
    check(option(args, "--strength") == "0.7" and option(args, "--voice") == "Test Voice" and
          "--external" in args and "--loop" not in args, "old settings preserve voice, device and strength")
    child.expect("DASHBOARD"); quit_dashboard(child)
    child = spawn(env, arguments=["--strength", "0.42", "--light", "--loop"])
    child.send("2"); args = child_arguments(child)
    check(option(args, "--strength") == "0.42" and "--light" in args and "--loop" in args,
          "explicit command-line defaults override saved settings")
    child.expect("DASHBOARD")
    child.send("1"); child.expect("What should your trackpad say")
    child.send("show\r"); args = child_arguments(child)
    check(option(args, "--text") == "show" and "--loop" in args, "speech text cannot be mistaken for an activity name")
    child.expect("What should your trackpad say")
    child.send("\x15--diagnose\r"); args = child_arguments(child)
    check(option(args, "--text") == "--diagnose" and "--loop" in args, "speech text cannot be mistaken for a diagnostic flag")
    child.expect("What should your trackpad say")
    child.send("\x1b"); child.expect("DASHBOARD"); quit_dashboard(child)

    shell = pexpect.spawn("/bin/sh", ["-i"], encoding="utf-8", timeout=8,
                          dimensions=(20, 60), env={**env, "PS1": "NS-TEST-SHELL> "})
    shell.expect("NS-TEST-SHELL> ")
    baseline = termios.tcgetattr(shell.child_fd)
    shell.sendline("'" + binary.replace("'", "'\\''") + "'")
    shell.expect("DASHBOARD"); shell.send("q"); shell.expect("DASHBOARD-EXIT 0")
    shell.expect("NS-TEST-SHELL> ")
    check(termios.tcgetattr(shell.child_fd) == baseline, "all terminal settings restored after normal exit")
    check(os.tcgetpgrp(shell.child_fd) == shell.pid, "foreground group returned to shell")
    shell.sendline("exit"); shell.expect(pexpect.EOF)

    child = spawn(env)
    os.kill(child.pid, signal.SIGTERM)
    child.expect("DASHBOARD-EXIT 0"); child.expect(pexpect.EOF)
    check(True, "SIGTERM cleans up and exits")
    child = spawn(env)
    child.send("4"); child.expect("Press Return to return to the dashboard:")
    os.kill(child.pid, signal.SIGTERM)
    child.expect("DASHBOARD-EXIT 0"); child.expect(pexpect.EOF)
    check(True, "SIGTERM also exits while acknowledging a child failure")

print(f"{passed} dashboard/PTY checks passed (real UI, simulated haptic child).")
