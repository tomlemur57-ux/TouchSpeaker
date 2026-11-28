# Changelog

## 0.2.0 — Playback and dashboard overhaul

- Correct the actuator-open call signature and report driver rejections instead of counting failed requests as playback.
- Add a short 1 kHz reference test, device diagnostics, and version reporting.
- Pause, restart, and loop every standalone activity; retain a replay screen inside the dashboard and seek five seconds through custom songs.
- Freeze the synthesis clock while paused and rebase late deadlines to avoid bursts after driver stalls.
- Restore the original note, drum, speech, sweep, and touch displays using changed-cell rendering, with a compact layout for smaller windows.
- Replace full-screen menu redraws with changed-line updates and respond to window resizing while idle.
- Add song and voice search, direct song playback, Play now after import, cursor editing for speech, and remembered menu selection.
- Preserve existing settings while adding fine strength adjustment, theme selection, and loop defaults. New settings use the original engine’s full strength.
- Track two musical components with pitch-timed bass pulses, preserve attacks and silent gaps, and remove the extra loudness reduction.
- Cache imported song analysis with source/payload checks, atomic writes, bounded storage, and recovery from damaged entries.
- Bound voice preparation and listing, allow cancellation, and explain empty or silent voice output.
- Expand transport, driver accounting, cache, audio, and terminal interaction regression coverage.

## Initial dashboard release

- Persistent terminal dashboard with independent speech, melody, beat, rap, heartbeat, sweep, and touch activities.
- Back navigation and isolated playback processes with foreground terminal handoff and restoration.
- Touch instrument without the presentation's wait/play time limits.
- Local MP3 and other audio imports, persistent song library, and recoverable import errors.
- Haptic song playback with pause/resume, restart, and adjustable strength.
- Saved voice, trackpad, and strength preferences.
- Optional original presentation and compatible `nospeaker` command.
- Source launcher, native/universal macOS builds, and automated checks.
