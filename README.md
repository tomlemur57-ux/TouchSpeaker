# TouchSpeaker

A terminal dashboard that turns a Mac's Force Touch trackpad into an experimental haptic synthesizer. Choose an activity, play with it, and return to the menu. Import MP3s into a local song library and hear simplified renditions through the trackpad.

## Start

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
| Settings | Choose a voice, output trackpad, and strength. |
| Original show | Run the original guided presentation. |
| Help | Read the controls and explanations. |

Activities return to their menu when finished or stopped. A failed playback leaves the dashboard available. Opening the dashboard and managing songs do not require an attached trackpad.

## Controls

| Action | Keys |
| --- | --- |
| Move through a menu | Arrow keys or J/K |
| Open an item | Enter, or shortcuts 1–9 |
| Go back | B, Escape, or Q in submenus |
| Quit | Q at the main dashboard |
| Confirm or cancel text entry | Enter / Escape |
| Stop playback and return | B, Q, Escape, or Ctrl-C |
| Pause/resume a custom song | Space |
| Restart a custom song | R |
| Adjust strength during an activity | + / − |

Playback strength changes last for the current activity. Save a default in Settings. Menus scroll in smaller terminal windows; `./touchspeaker --plain` uses a text menu.

## Custom songs

Open **Custom songs → Import MP3 / audio file**, then choose a file or paste/drag its path. Select the imported song to play it.

- Supports MP3, M4A, AAC, WAV, AIFF, and CAF when macOS can decode the file.
- Maximum file size: 200 MB. Maximum duration: 15 minutes.
- Imports copy the original file into the local song library. Removing a song leaves the original file untouched.
- Cancel an import with Escape, B, Q, or Ctrl-C.
- Audio stays on your Mac.

For compatibility with existing imports, songs and settings are stored in:

```text
~/Library/Application Support/NoSpeaker/
```

The trackpad plays a simplified, buzzy version of the recording. Music is decoded locally and reduced to up to three changing tones every 20 ms. Complex recordings lose detail; the app does not route MP3 playback to the normal speakers. Muting the speakers does not mute the trackpad. Use Strength or stop playback.

## Direct commands

```sh
./touchspeaker "hello there"
./touchspeaker --mode touch
./touchspeaker --mode melody --strength 0.5
./touchspeaker --file "/Users/you/Music/My song.mp3"
./touchspeaker --external --voice Daniel
./touchspeaker --show
./touchspeaker --help
```

Available modes: `heartbeat`, `sweep`, `melody`, `beat`, `rap`, `touch`, `speech`, and `show`. Use `--mode speech --text "your words"` for an explicit speech command. `--voice`, `--external`, and `--strength` override the dashboard's saved defaults for that launch.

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
