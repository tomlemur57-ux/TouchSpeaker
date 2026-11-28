import Foundation
import Darwin

/// Playback runs in a fresh child process. The dashboard survives a disconnected
/// trackpad, a decoding error, or an interrupted voice without sharing worker threads.
final class PlaybackControls {
    struct State {
        var strength: Float = 0.7
        var running = false
        var title = ""
        var detail = ""
        var progress: Double = 0
        var elapsed: Double = 0
        var duration: Double = 0
        var paused = false
        var canPause = false
        var restart = false
        var loading = false
    }
    private let lock = NSLock()
    private var state = State()
    func read() -> State { lock.lock(); defer { lock.unlock() }; return state }
    func update(_ update: (inout State) -> Void) { lock.lock(); defer { lock.unlock() }; update(&state) }
    func takeRestart() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let result = state.restart
        state.restart = false
        return result
    }
}

let playbackControls = PlaybackControls()
var activityPlayback = false
var dashboardChild = false

func currentOutputStrength() -> Float { playbackControls.read().strength }

func playbackClean(_ text: String) -> String {
    String(text.unicodeScalars.filter {
        !CharacterSet.controlCharacters.contains($0) &&
        !((0x202a...0x202e).contains($0.value) || (0x2066...0x2069).contains($0.value))
    })
}

func playbackClip(_ text: String, width: Int) -> String {
    var result = "", used = 0
    for character in playbackClean(text) {
        let columns = character.unicodeScalars.map { scalar -> Int in
            let value = scalar.value
            if CharacterSet.nonBaseCharacters.contains(scalar) || value == 0x200d || value == 0xfe0f { return 0 }
            if (0x1100...0x115f).contains(value) || (0x2e80...0xa4cf).contains(value) ||
                (0xac00...0xd7a3).contains(value) || (0xf900...0xfaff).contains(value) ||
                (0xfe10...0xfe6f).contains(value) || (0xff01...0xff60).contains(value) ||
                (0x1f000...0x1faff).contains(value) || (0x20000...0x3ffff).contains(value) { return 2 }
            return 1
        }.max() ?? 0
        if used + columns > width { break }
        result.append(character); used += columns
    }
    return result
}

func playbackClock(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.isFinite ? seconds : 0))
    return String(format: "%d:%02d", total / 60, total % 60)
}

func playbackKeys(group: DispatchGroup) {
    group.enter()
    Thread {
        defer { group.leave() }
        var byte: UInt8 = 0
        while playbackControls.read().running && !stopRequested {
            guard waitForInput(ms: 80) else { continue }
            guard read(STDIN_FILENO, &byte, 1) == 1 else {
                stopRequested = true
                break
            }
            if byte == 27 {
                if !waitForInput(ms: 40) { stopRequested = true; continue }
                // Ignore arrow and mouse sequences, including fragmented input.
                var next: UInt8 = 0
                guard read(STDIN_FILENO, &next, 1) == 1 else { continue }
                if next == 91 || next == 79 {
                    while waitForInput(ms: 40), read(STDIN_FILENO, &next, 1) == 1 {
                        if (0x40...0x7e).contains(next) { break }
                    }
                } else { stopRequested = true }
                continue
            }
            switch byte {
            case 3, 4, 98, 66, 113, 81: stopRequested = true
            case 32:
                playbackControls.update { if $0.canPause { $0.paused.toggle() } }
            case 114, 82:
                playbackControls.update { if $0.canPause { $0.restart = true; $0.paused = false } }
            case 43, 61:
                playbackControls.update { $0.strength = min(1, $0.strength + 0.05) }
            case 45, 95:
                playbackControls.update { $0.strength = max(0, $0.strength - 0.05) }
            default: break
            }
        }
    }.start()
}

func drawActivity() {
    let state = playbackControls.read()
    let sound = snapshot()
    let size = terminalSize()
    let width = max(1, size.w - 2)
    func line(_ value: String) -> String { " " + playbackClip(value, width: width) }
    let percent = Int((max(0, min(1, state.strength)) * 100).rounded())
    let status = state.loading ? "PREPARING" : state.paused ? "PAUSED" : "PLAYING"
    var lines = [
        "TouchSpeaker / \(status)",
        "",
        state.title,
        "Output: \(motorBuiltIn ? "built-in Force Touch trackpad" : "external Force Touch trackpad")",
        "Strength: \(percent)%    [+ / - to adjust]",
        "",
        state.detail
    ]
    if state.loading {
        lines += ["Preparing audio: \(Int(max(0, min(1, state.progress)) * 100))%"]
    } else if state.duration > 0 {
        let barWidth = max(8, min(42, width - 18))
        let fill = min(barWidth, max(0, Int(state.elapsed / max(0.001, state.duration) * Double(barWidth))))
        lines += ["[" + String(repeating: "=", count: fill) + String(repeating: " ", count: barWidth - fill) + "]",
                  "\(playbackClock(state.elapsed)) / \(playbackClock(state.duration))"]
    } else if state.title == "Touch instrument" {
        lines += [sound.touchDown ? "Note: \(sound.noteName)" : "Touch the trackpad to play. Lift your finger to stop."]
    } else {
        lines += [sound.hz > 0 ? String(format: "Tone: %.0f Hz", sound.hz) : ""]
    }
    lines += ["", state.canPause ? "Space pause/resume  |  R restart" : "", "B / Esc / Q / Ctrl-C: back to dashboard"]
    if !dashboardChild { lines[lines.count - 1] = "B / Esc / Q / Ctrl-C: stop" }
    // Erase only the lines we draw. This also adapts while the user resizes.
    var frame = "\u{1B}[H\u{1B}[0m\u{1B}[2J"
    for (index, value) in lines.prefix(max(1, size.h - 1)).enumerated() {
        if index == 0 || index == 2 { frame += "\u{1B}[1;36m" }
        frame += line(value) + "\u{1B}[0m\r\n"
    }
    out(frame)
}

func playMusicFrames(_ frames: [MusicFrame]) {
    playbackControls.update {
        $0.loading = false; $0.canPause = true
        $0.duration = Double(frames.count) * musicHop
        $0.detail = "Custom song · haptic rendition"
    }
    var index = 0
    var deadline = mach_absolute_time()
    let step = UInt64(musicHop * ticksPerSecond)
    while index < frames.count && !stopRequested {
        if playbackControls.takeRestart() { index = 0; deadline = mach_absolute_time() }
        if playbackControls.read().paused {
            usleep(10_000)
            deadline = mach_absolute_time()
            continue
        }
        let frame = frames[index]
        playbackControls.update { $0.elapsed = Double(index) * musicHop }
        if frame.level > 0 { play(frame.tones, ms: musicHop * 1000, level: frame.level) }
        index += 1
        deadline += step
        waitUntil(deadline)
        // Avoid an audible burst of queued frames after a system scheduling stall.
        if mach_absolute_time() > deadline + UInt64(0.1 * ticksPerSecond) { deadline = mach_absolute_time() }
    }
}

func runActivity(_ options: CommandOptions) -> Int32 {
    activityPlayback = true
    let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
    let titles = ["heartbeat": "Heartbeat", "sweep": "Tone sweep", "melody": "Built-in melody",
                  "beat": "Beat and bass", "rap": "Rap", "touch": "Touch instrument", "speech": "Say anything"]
    let title = options.file.map { URL(fileURLWithPath: $0).lastPathComponent } ?? titles[options.mode ?? ""] ?? "Playback"
    playbackControls.update {
        $0.running = true; $0.title = title
        $0.detail = options.mode == "touch" ? "Slide left/right for pitch; move up for vibrato." : "Every sound comes from the trackpad."
    }
    let group = DispatchGroup()
    if interactive {
        takeTerminal(visual: !options.plain)
        playbackKeys(group: group)
        if !options.plain {
            group.enter()
            Thread {
                defer { group.leave() }
                while playbackControls.read().running {
                    drawActivity()
                    usleep(100_000)
                }
            }.start()
        }
    }
    if options.plain || !interactive {
        out("\n  " + playbackClean(title) + "\n")
        if interactive { out("  B / Q / Esc / Ctrl-C: back   + / -: strength\n") }
        if options.file != nil { out("  Space: pause/resume   R: restart\n  Preparing custom song…\n") }
        if options.mode == "touch" { out("  Slide left/right for pitch; move up for vibrato. No time limit.\n") }
    }
    var failure: String?
    if let path = options.file {
        playbackControls.update { $0.loading = true; $0.detail = "Decoding and analysing the audio on this Mac…" }
        do {
            let url = try songURL(fromInput: path)
            let frames = try analyseMusicFile(url, cancelled: { stopRequested }, progress: { fraction in
                playbackControls.update { $0.progress = fraction }
            })
            if !stopRequested { playMusicFrames(frames) }
        } catch {
            if !stopRequested { failure = error.localizedDescription }
        }
    } else {
        switch options.mode {
        case "heartbeat": enter(.heart, 1, "HEARTBEAT"); heartbeat()
        case "sweep": enter(.sweep, 1, "SWEEP"); sweep(seconds: 6)
        case "melody": enter(.sing, 1, "MELODY"); sing()
        case "beat": enter(.beat, 1, "BEAT"); groove(bars: 8, rapBar: 9, rap: [], rapText: "")
        case "rap":
            let text = "No speaker. No wires. Just a motor and a beat."
            playbackControls.update { $0.loading = true; $0.detail = "Preparing the macOS voice…" }
            let frames = render(text)
            playbackControls.update { $0.loading = false; $0.detail = text }
            if !stopRequested { enter(.beat, 1, "RAP"); groove(bars: 4, rapBar: 0, rap: frames, rapText: text) }
        case "touch":
            if !interactive { failure = "The touch instrument needs an interactive terminal. Open the dashboard in Terminal." }
            else {
                enter(.touch, 1, "TOUCH")
                touchToPlay(unlimited: true)
                if snapshot().touchMissed && !stopRequested { failure = "Touch tracking could not start on this trackpad. You can still try the other activities." }
            }
        case "speech":
            let text = options.text ?? ""
            playbackControls.update { $0.loading = true; $0.detail = "Preparing the macOS voice…" }
            let frames = render(text)
            playbackControls.update { $0.loading = false; $0.detail = playbackClean(text) }
            if !stopRequested { enter(.talk, 1, "SPEECH"); talk(frames, text: text) }
        default: failure = "Unknown activity. Return to the dashboard and choose one from the menu."
        }
    }
    playbackControls.update { $0.running = false }
    group.wait()
    restoreTerminal()
    if let failure {
        FileHandle.standardError.write(Data(("\n  " + playbackClean(failure) + "\n").utf8))
        return 1
    }
    return 0
}
