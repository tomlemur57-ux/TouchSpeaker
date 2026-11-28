# Testing

## Automated checks

Run `./test.sh` with Swift 5.7 or newer. On macOS the script also builds the app and runs `--help` without opening the trackpad.

| Area | Coverage |
| --- | --- |
| Command parsing | Default dashboard, direct activities, speech, Unicode, quoted paths, settings overrides, invalid options, and bounded strength. |
| Music analysis | Known tones/chords, 100/4000 Hz boundaries, silence, nonfinite samples, amplitude normalization, duration, cancellation, and progress. |
| Song library | Path parsing, metadata persistence, removal, and malformed-index rejection. |
| Native audio | macOS WAV/MP3 decoding and imports, duplicate imports, removal, invalid files, and cancellation cleanup. |
| Playback state | Pause, resume, restart, cancellation, duration, and strength using production control code with mocked actuator output. |
| Terminal navigation | Menus, Unicode input, small windows, back navigation, child keyboard input, interruption, error recovery, saved settings, and terminal restoration. |

Playback timing tests use Python 3. Terminal tests additionally use `pexpect`; these are optional test dependencies, not runtime requirements. When present, `./test.sh` runs them automatically. Their test drivers write to isolated temporary locations and do not open the real trackpad.

The native tests use a short generated 440 Hz MP3 and a synthesized WAV. They do not need a physical trackpad. The macOS workflow builds the app and runs these checks; consult the workflow result for the revision being used.

## Physical trackpad checks

Automated tests cannot establish sound quality, trackpad behavior, or compatibility with the private MultitouchSupport framework. On a supported Mac:

1. Start the dashboard and try Heartbeat, Melody, Beat, Rap, and Tone sweep.
2. Return with Escape or B and confirm the menu responds after each activity.
3. Try speech with an installed voice, then cancel and enter another line.
4. Open Touch instrument. Slide horizontally for pitch and vertically for vibrato; leave it open longer than the original presentation's 12-second play period, then go back.
5. Import an MP3. Play it, pause/resume with Space, restart with R, and stop with Escape.
6. Relaunch and confirm saved settings and songs remain available.
7. If available, select an external Magic Trackpad in Settings and repeat a short playback.

Normal speakers are not used for these activities. Use the app's strength setting to adjust the haptic output.
