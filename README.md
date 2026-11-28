# TouchSpeaker

A terminal dashboard that turns a Mac's Force Touch trackpad into an experimental haptic synthesizer. Choose an activity, play with it, and return to the menu. Import MP3s into a local song library and hear simplified renditions through the trackpad.

## Start

For a compiled Apple Silicon + Intel download, open the latest successful run under [macOS builds](https://github.com/tomlemur57-ux/TouchSpeaker/actions/workflows/build.yml) and download **TouchSpeaker-macos-universal**. Extract the download and its enclosed ZIP, then open `Start-TouchSpeaker.command`. The compiled download does not require developer tools.

To build from source:

```sh
git clone https://github.com/tomlemur57-ux/TouchSpeaker.git
cd TouchSpeaker
./touchspeaker
```

You can also open `Start-TouchSpeaker.command` from Finder. The launcher builds the app on first use and reuses the compiled executable afterward. `./nospeaker` remains available as a compatible command.

**Requirements:** Apple Silicon with macOS 12 or later, or Intel with macOS 13 or later; a Force Touch trackpad for sound; and Apple Command Line Tools with Swift 5.7 or newer for building from source.

If the developer tools are missing, install them once:

```sh
xcode-select --install
```

Finish the installation, then start TouchSpeaker again. The application has no Homebrew, Python, Node, or account requirement.

To update an existing source checkout:

```sh
git pull --ff-only
./touchspeaker
```

The launcher rebuilds after source changes. `./touchspeaker --version` reports the installed version.

TouchSpeaker runs in **Terminal**. The optional file chooser is a standard macOS dialog; you can also paste or drag in a file path directly in the terminal.

## Dashboard

| Activity | What it does |
| --- | --- |
| Say something | Speak your own text through the trackpad using an installed macOS voice. |
| Melody | Play the built-in tune. |
| Beat | Play drums and bass. |
| Rap | Play a voice over the beat. |
| Touch instrument | Slide left/right for pitch and upward for vibrato, without a time limit. |
| Tone sweep | Try the rising 100 Hz–4 kHz tone. |
| Heartbeat | Try the pulse directly. |
| Custom songs | Import, play, and remove your own audio files. |
| Settings | Choose a voice, output trackpad, strength, theme, and looping default; open diagnostics and the output test. |
| Original show | Run the original guided presentation. |
| Help | Read the controls and explanations. |

Finished activities stay on a replay screen: press R to hear them again or Enter to return. B/Escape stops an activity and returns immediately. Direct commands exit when finished unless `--loop` is set. A failed playback leaves the dashboard available. Opening the dashboard and managing songs do not require an attached trackpad.

## Controls

| Action | Keys |
| --- | --- |
| Move through a menu | Arrow keys or J/K |
| Open an item | Enter, or shortcuts 1–9 |
| Go back | B, Escape, or Q in submenus |
| Quit | Q at the main dashboard |
| Confirm or cancel text entry | Enter / Escape |
| Stop playback and return | B, Q, Escape, or Ctrl-C |
| Pause/resume an activity | Space |
| Restart or replay an activity | R |
| Toggle repeating playback | L |
| Seek five seconds in a song | Left / Right arrows |
| Restart a song | Home |
| Return after playback finishes | Enter |
| Search songs or installed voices | /, then type; Escape clears the search |
| Remove the selected imported song | D, then confirm |
| Adjust strength during an activity | + / − |

Playback strength and loop changes last for the current activity. New installations start at the original engine’s 100% strength; existing saved strength settings are preserved. Save a default in Settings. Menus scroll in smaller terminal windows; `./touchspeaker --plain` uses a text menu.

## Custom songs

Open **Custom songs → Import MP3 / audio file**, then choose a file or paste/drag its path. Select the imported song and press Enter to play it immediately. After importing, you can choose **Play now**. The library remembers your last selected song.

- Supports MP3, M4A, AAC, WAV, AIFF, and CAF when macOS can decode the file.
- Maximum file size: 200 MB. Maximum duration: 15 minutes.
- Imports copy the original file into the local song library. Removing a song leaves the original file untouched.
- Cancel an import with Escape, B, Q, or Ctrl-C.
- Audio stays on your Mac.
- Import prepares a reusable analysis cache. Replay loads the cached result when the source matches; changed or corrupt entries are rebuilt. The cache is bounded to 64 tracks and 128 MB.

For compatibility with existing imports, songs and settings are stored in:

```text
~/Library/Application Support/NoSpeaker/
```

The trackpad plays a simplified, buzzy version of the recording. Music is decoded locally and reduced to two tracked tones, with levels measured every 20 ms. Clear bass components control the pulse timing, following the original engine’s pitch-based synthesis. Silent gaps stay silent and the motor output remains within its normal maximum. Complex recordings lose detail; the app does not route MP3 playback to the normal speakers. Muting the speakers does not mute the trackpad. Use Strength or stop playback.

## Direct commands

```sh
./touchspeaker "hello there"
./touchspeaker --mode touch
./touchspeaker --mode melody --strength 0.5 --loop
./touchspeaker --file "/Users/you/Music/My song.mp3"
./touchspeaker --external --voice Daniel
./touchspeaker --mode test
./touchspeaker --diagnose
./touchspeaker --show
./touchspeaker --help
```

Available modes: `heartbeat`, `sweep`, `melody`, `beat`, `rap`, `touch`, `speech`, `test`, and `show`. Use `--mode speech --text "your words"` for an explicit speech command. `--voice`, `--external`, `--strength`, `--loop`, and `--light`/`--dark` override the dashboard's saved defaults for that launch.

## If playback is quiet or silent

Open **Settings → Trackpad diagnostics**. The **1 kHz sound test** plays a short reference tone that can be replayed with R. **Trackpad report** shows the app version, Mac model, macOS version, available framework functions, detected devices, and driver return codes. It opens and closes actuator handles without sending sound.

Select the correct output trackpad and check Strength. Mac speaker volume does not control this motor. Existing saved strength levels remain unchanged by an update, so raise the saved default in Settings if needed.

Driver errors now stop playback and return an explanation instead of counting rejected requests as successful output. A successful driver submission still cannot prove that the hardware made an audible sound. If speech preparation fails, the app reports the voice subprocess error or silent output; choose another installed voice and run without `sudo`.

The original guided show retains its own controls: Space skips a scene and B/Escape returns when launched from the dashboard. The standalone activity controls apply to the individual activities.

## Build and test

```sh
./build.sh                 # Build for this Mac
./build.sh --universal     # Build for Apple Silicon and Intel
./test.sh                  # Run tests and the native build on macOS
```

The compiled executable is written to `.build/nospeaker`. Builds use a local ad-hoc signature. They are not Developer ID/notarized releases.

See [testing documentation](docs/TESTING.md) for automated coverage and physical trackpad checks. The included audio fixture is a synthetic tone.

## Credits and license

The trackpad engine and original demonstration come from [nospeaker by Cody Collier](https://github.com/os6/nospeaker), source revision `390da3e7cc395727fb02870267dc661ba08bd0f3`. The engine uses macOS's private MultitouchSupport framework, so compatibility depends on the macOS version and trackpad.

This repository retains its [Apache License 2.0](LICENSE). The original nospeaker code retains its [MIT license](LICENSES/nospeaker-MIT.txt). See [NOTICE](NOTICE) for attribution.
