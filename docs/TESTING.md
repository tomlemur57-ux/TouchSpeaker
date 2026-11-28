# Testing

## Automated checks

Run `./test.sh` with Swift 5.7 or newer. On macOS the script also builds the app and runs `--help` without opening the trackpad.

| Area | Coverage |
| --- | --- |
| Command parsing | Default dashboard, direct activities, speech, Unicode, quoted paths, settings overrides, invalid options, and bounded strength, version output, diagnostics, theme and loop conflicts. |
| Music analysis | Known tones/chords, low-bass carriers, boundary frequencies, exact silent slices and attacks, stable peak selection, nonfinite samples, bounded loudness, duration, cancellation, and progress. |
| Song library | Path parsing, metadata persistence, removal, and malformed-index rejection. |
| Analysis cache | Full source-byte invalidation, payload/version checks, corrupt-cache recovery, cancellation, atomic replacement, count/byte limits, and rebuild fallback. |
| Motor status | Success/rejection accounting, consecutive-failure cutoff, waveform creation failure, recovery, and concurrent snapshots. |
| Native audio | macOS WAV/MP3 decoding and imports, duplicate imports, removal, invalid files, and cancellation cleanup. |
| Playback state | Production control code and scheduler: frozen pause clock, resume without catch-up, restart, forward/backward and paused seek, driver stalls, carrier timing, final-frame controls, cancellation, duration, and strength with recorded actuator output. |
| Player renderer | Production canvas and scene functions: 80×24 output, unchanged-frame deltas, all activity panels, compact resize, Unicode column widths, and unlimited touch labels. |
| Terminal navigation | Changed-line rendering, idle resize, menus/search, Unicode cursor editing, direct song playback/removal, diagnostics handoff, explicit overrides, legacy settings, process groups, interruption, error recovery, and terminal restoration. |

Playback timing and renderer tests use Python 3. Terminal tests additionally use `pexpect`; these are optional test dependencies, not runtime requirements. When present, `./test.sh` runs them automatically. Their test drivers write to isolated temporary locations and do not open the real trackpad.

The native tests use a short generated 440 Hz MP3 and a synthesized WAV. They do not need a physical trackpad. The macOS workflow builds the app and runs these checks; consult the workflow result for the revision being used.

## Physical trackpad checks

Automated tests cannot establish sound quality, trackpad behavior, or compatibility with the private MultitouchSupport framework. On a supported Mac:

1. Open Settings → Trackpad diagnostics. Inspect the report, then try the 1 kHz sound test. Listen near the trackpad and replay with R. Then try Heartbeat, Melody, Beat, Rap, and Tone sweep.
2. Pause/resume each activity with Space. Restart with R, toggle L to repeat, and return with Escape or B. Confirm the finished screen allows replay and Enter returns.
3. Try speech with an installed voice, then cancel and enter another line.
4. Open Touch instrument. Slide horizontally for pitch and vertically for vibrato; leave it open longer than the original presentation's 12-second play period, then go back.
5. Import an MP3. Play it, pause/resume with Space, seek in both directions while paused and playing, restart with R, and stop with Escape. Replay it and confirm cached loading. Listen for attacks and quiet gaps.
6. Relaunch and confirm saved settings and songs remain available.
7. If available, select an external Magic Trackpad in Settings and repeat a short playback.

Normal speakers are not used for these activities. Use the app's strength setting to adjust the haptic output.
