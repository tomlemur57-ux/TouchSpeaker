import Foundation
import Darwin

/// Playback runs in a fresh child process. The dashboard survives a disconnected
/// trackpad, a decoding error, or an interrupted voice without sharing worker threads.
final class PlaybackControls {
    struct State {
        var strength: Float = 1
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
        var completed = false
        var loop = false
        var canSeek = false
        var seekSeconds: Double = 0
        var startedAt: Double = 0
        var endedAt: Double = 0
        var mode = ""
        var tones: [(hz: Double, amp: Double)] = []
        var carrierHz: Double = 0
    }
    private let lock = NSLock()
    private var state = State()
    private var pauseStarted: UInt64?
    private var pausedTicks: UInt64 = 0
    func read() -> State { lock.lock(); defer { lock.unlock() }; return state }
    func update(_ update: (inout State) -> Void) {
        lock.lock(); defer { lock.unlock() }
        let wasPaused = state.paused
        update(&state)
        if state.paused != wasPaused {
            let tick = mach_absolute_time()
            if state.paused { pauseStarted = tick }
            else if let began = pauseStarted { pausedTicks += tick - began; pauseStarted = nil }
        }
    }
    /// All synthesis deadlines use this clock, so resuming cannot replay an
    /// accumulation of expired notes. Wall-clock timeouts use their own clock.
    func timelineTicks(_ raw: UInt64) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let frozen = pauseStarted.map { min(raw, $0) } ?? raw
        return frozen >= pausedTicks ? frozen - pausedTicks : 0
    }
    func takeRestart() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let result = state.restart
        state.restart = false
        return result
    }
    func takeSeek() -> Double {
        lock.lock(); defer { lock.unlock() }
        let seconds = state.seekSeconds
        state.seekSeconds = 0
        return seconds
    }
}

let playbackControls = PlaybackControls()
var activityPlayback = false
var dashboardChild = false

func currentOutputStrength() -> Float { playbackControls.read().strength }
func playbackTimestamp() -> UInt64 {
    let raw = mach_absolute_time()
    return activityPlayback ? playbackControls.timelineTicks(raw) : raw
}
func playbackTransportInterrupted() -> Bool {
    guard activityPlayback else { return false }
    let state = playbackControls.read()
    return state.restart || (state.canSeek && state.seekSeconds != 0)
}
func playbackCheckpoint() -> Bool {
    while activityPlayback && playbackControls.read().paused && !interrupted() { usleep(5000) }
    return !interrupted()
}

func playbackClean(_ text: String) -> String {
    String(text.unicodeScalars.filter {
        !CharacterSet.controlCharacters.contains($0) &&
        !((0x202a...0x202e).contains($0.value) || (0x2066...0x2069).contains($0.value))
    })
}

func playbackColumns(_ character: Character) -> Int {
    character.unicodeScalars.map { scalar -> Int in
            let value = scalar.value
            if CharacterSet.nonBaseCharacters.contains(scalar) || value == 0x200d || value == 0xfe0f { return 0 }
            if (0x1100...0x115f).contains(value) || (0x2e80...0xa4cf).contains(value) ||
                (0xac00...0xd7a3).contains(value) || (0xf900...0xfaff).contains(value) ||
                (0xfe10...0xfe6f).contains(value) || (0xff01...0xff60).contains(value) ||
                (0x1f000...0x1faff).contains(value) || (0x20000...0x3ffff).contains(value) { return 2 }
            return 1
    }.max() ?? 0
}

func playbackClip(_ text: String, width: Int) -> String {
    var result = "", used = 0
    for character in playbackClean(text) {
        let columns = playbackColumns(character)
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
                // Collect a complete CSI/SS3 sequence without treating its tail
                // as a playback shortcut. Mouse reports are deliberately ignored.
                var next: UInt8 = 0
                guard read(STDIN_FILENO, &next, 1) == 1 else { continue }
                if next == 91 || next == 79 {
                    var sequence = ""
                    while waitForInput(ms: 40), read(STDIN_FILENO, &next, 1) == 1 {
                        sequence.append(Character(UnicodeScalar(next)))
                        if (0x40...0x7e).contains(next) { break }
                    }
                    playbackControls.update {
                        guard $0.canSeek else { return }
                        if sequence == "C" { $0.seekSeconds += 5 }
                        if sequence == "D" { $0.seekSeconds -= 5 }
                        if ["H", "1~", "7~"].contains(sequence) { $0.restart = true; $0.paused = false }
                    }
                } else { stopRequested = true }
                continue
            }
            switch byte {
            case 3, 4, 98, 66, 113, 81: stopRequested = true
            case 32:
                playbackControls.update {
                    if $0.completed { $0.restart = true }
                    else if $0.canPause { $0.paused.toggle() }
                }
            case 114, 82:
                playbackControls.update { if $0.canPause { $0.restart = true; $0.paused = false } }
            case 10, 13:
                if playbackControls.read().completed { stopRequested = true }
            case 108, 76:
                playbackControls.update { $0.loop.toggle() }
            case 43, 61:
                playbackControls.update { $0.strength = min(1, $0.strength + 0.05) }
            case 45, 95:
                playbackControls.update { $0.strength = max(0, $0.strength - 0.05) }
            default: break
            }
        }
    }.start()
}

/// The renderer owns its canvas and sends only changed cells, as the original
/// show does. A compact layout keeps the controls visible in small terminals.
final class ActivityRenderer {
    private let canvas = Canvas()
    private var lastSize = (w: 0, h: 0)
    private var lastLines: [String] = []

    func draw() {
        let state = playbackControls.read(), sound = snapshot()
        let size = terminalSize()
        let resized = size.w != lastSize.w || size.h != lastSize.h
        if resized { canvas.shown = nil; lastLines = []; out(fillScreen()); lastSize = size }
        let t = state.completed ? state.endedAt : now()
        let elapsed = state.canSeek || state.mode == "music" ? state.elapsed : max(0, t - state.startedAt)
        let status = state.loading ? "PREPARING" : state.completed ? "FINISHED" : state.paused ? "PAUSED" : "PLAYING"
        let percent = Int((max(0, min(1, state.strength)) * 100).rounded())
        let time = playbackClock(elapsed) + (state.duration > 0 ? " / " + playbackClock(state.duration) : "")
        let controls = state.completed ? "R replay  ·  Enter / B return" : "Space pause  ·  R restart  ·  L loop  ·  +/- strength  ·  B back"
        if size.w < 80 || size.h < 24 {
            var lines = ["TouchSpeaker / " + status + (state.loop ? " / LOOP" : ""),
                         state.title, "Strength \(percent)%   " + time,
                         state.detail]
            if state.loading { lines.append("Preparing \(Int(state.progress * 100))%") }
            else if !sound.caption.isEmpty { lines.append(sound.caption) }
            else if sound.touchDown { lines.append("Note: " + sound.noteName) }
            else { lines.append(sound.hz > 0 ? String(format: "Tone %.0f Hz", sound.hz) : "Waiting for sound") }
            if size.w < 70 {
                lines += state.completed ? ["R replay · Enter / B back"] :
                    ["Space pause · R restart · L loop", "+/- strength · B / Esc back"]
            } else { lines.append(controls) }
            if state.canSeek { lines.append("Left / Right: seek 5s  ·  Home: restart") }
            lines = Array(lines.prefix(max(1, size.h - 1))).map { playbackClip($0, width: max(1, size.w - 2)) }
            var output = ""
            for i in 0..<max(lines.count, lastLines.count) {
                let line = i < lines.count ? lines[i] : ""
                if i >= lastLines.count || lastLines[i] != line {
                    output += "\u{1B}[\(i + 1);1H\u{1B}[0m" + screenBackground + "\u{1B}[38;2;\(rgbTable[Int(inkC)])m\u{1B}[2K " + line
                }
            }
            lastLines = lines
            out(output)
            return
        }
        let cv = canvas
        cv.clear()
        if !state.paused && !state.completed { remember(sound, t) }
        cv.text(3, 1, "TOUCHSPEAKER", inkC, bold: true)
        cv.text(43, 1, status + (state.loop ? "  /  LOOP" : ""), midC, bold: true)
        cv.text(3, 3, playbackClip(state.title, width: 74), inkC, bold: true)
        cv.text(3, 4, motorBuiltIn ? "Built-in Force Touch trackpad" : "External Force Touch trackpad", dimC)
        cv.text(3, 6, "Strength " + asciiBar(Double(state.strength), width: 21) + " \(percent)%", bodyC)
        cv.text(47, 6, time, bodyC)
        let progress = state.loading ? state.progress : state.duration > 0 ? elapsed / state.duration : 0
        cv.text(3, 7, asciiBar(progress, width: 74), midC)
        cv.text(3, 8, playbackClip(state.detail, width: 74), dimC)
        if state.loading {
            cv.centered(13, "Preparing audio on this Mac…", bodyC)
            cv.centered(15, "B / Escape cancels", dimC)
        } else if state.mode == "music" {
            drawMusic(cv, state, sound, t)
        } else {
            switch sound.scene {
            case .heart: drawHeart(cv, sound, t)
            case .sweep: drawSweep(cv, sound, t)
            case .sing: drawSing(cv, sound, t)
            case .beat, .rap: drawBeat(cv, sound, t)
            case .talk: drawTalk(cv, sound, t)
            case .touch: drawTouch(cv, sound, t)
            default: break
            }
        }
        cv.text(3, 21, String(repeating: "─", count: 74), ruleC)
        cv.centered(22, controls, bodyC)
        cv.centered(23, state.canSeek ? "← / → seek 5 seconds  ·  Home restart" :
                    state.completed ? "Playback finished. Choose replay or return to the dashboard." :
                    "Escape / Q / Ctrl-C " + (dashboardChild ? "returns to the dashboard" : "stops playback"), dimC)
        out(cv.changes(originX: (size.w - 80) / 2, originY: (size.h - 24) / 2))
    }

    private func drawMusic(_ cv: Canvas, _ state: PlaybackControls.State, _ sound: LiveState, _ t: Double) {
        let active = !state.completed && !state.paused && t - sound.lastPlay < 0.1
        for x in 3...76 { cv.put(x, 18, "─", faintC) }
        for (frequency, label) in [(100.0, "100"), (250, "250"), (500, "500"), (1000, "1k"), (2000, "2k"), (4000, "4k Hz")] {
            let x = xForHz(frequency)
            cv.put(x, 18, "┼", dimC)
            cv.text(min(72, max(3, x - label.count / 2)), 19, label, dimC)
        }
        if active {
            for tone in state.tones {
                let x = xForHz(tone.hz)
                let height = max(1, Int(tone.amp * sound.level * 7))
                for y in (18 - height)..<18 { cv.text(x, y, "██", inkC, bold: true) }
            }
        }
        cv.text(3, 11, active ? "LIVE TONES" : state.paused ? "PAUSED" : "HAPTIC AUDIO", midC)
        if state.carrierHz > 0 { cv.text(3, 13, String(format: "Bass pulse %.0f Hz", state.carrierHz), bodyC) }
        cv.centered(20, "Two moving tones · pitch-timed pulses · local audio", midC)
    }
}

func playMusicFrames(_ frames: [MusicFrame]) {
    let duration = Double(frames.count) * musicHop
    playbackControls.update {
        $0.loading = false; $0.canPause = true; $0.canSeek = true
        $0.duration = duration; $0.detail = "Custom song · haptic rendition"
    }
    var cursor = 0.0, scheduled = 0.0
    var start = playbackTimestamp()
    let boundaryEpsilon = 1e-9
    while !stopRequested && motorHealth.failure == nil {
        if playbackControls.takeRestart() {
            cursor = 0; scheduled = 0; start = playbackTimestamp()
        }
        let seek = playbackControls.takeSeek()
        if seek != 0 {
            cursor = min(max(0, duration - musicHop), max(0, cursor + seek))
            scheduled = 0; start = playbackTimestamp()
        }
        if cursor + boundaryEpsilon >= duration { break }
        playbackControls.update { $0.elapsed = cursor }
        if playbackControls.read().paused { usleep(5000); continue }
        if interrupted() { continue }
        let frameIndex = min(frames.count - 1, Int((cursor + boundaryEpsilon) / musicHop))
        let frame = frames[frameIndex]
        let boundary = min(duration, Double(frameIndex + 1) * musicHop)
        let dominant = frame.tones.first?.hz ?? 1000
        // Adjacent active frames retain whole carrier/tone periods. A period
        // never skips a complete analysis frame, and silence is a hard boundary.
        let period = frame.carrierHz > 0 ? 1 / frame.carrierHz : max(1, floor(musicHop * dominant)) / dominant
        let nextIsSilent = frameIndex + 1 == frames.count || frames[frameIndex + 1].level <= 0
        let step: Double
        if frame.level <= 0 { step = boundary - cursor }
        else { step = min(duration - cursor, period, nextIsSilent ? boundary - cursor : period) }
        if step <= boundaryEpsilon { cursor = boundary; continue }
        playbackControls.update { $0.tones = frame.tones; $0.carrierHz = frame.carrierHz }
        if frame.level > 0 { play(frame.tones, ms: step * 1000, level: frame.level) }
        cursor += step; scheduled += step
        waitForAudio(start: &start, elapsed: scheduled)
    }
    playbackControls.update { $0.elapsed = cursor + boundaryEpsilon >= duration ? duration : cursor }
}

func runActivity(_ options: CommandOptions) -> Int32 {
    activityPlayback = true
    let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
    let titles = ["heartbeat": "Heartbeat", "sweep": "Tone sweep", "melody": "Built-in melody",
                  "beat": "Beat and bass", "rap": "Rap", "touch": "Touch instrument", "speech": "Say anything", "test": "Output test"]
    let title = options.file.map { URL(fileURLWithPath: $0).lastPathComponent } ?? titles[options.mode ?? ""] ?? "Playback"
    let speech = options.mode == "rap" ? "No speaker. No wires. Just a motor and a beat." : options.text ?? ""
    let activityBegan = now()
    playbackControls.update {
        $0.running = true; $0.title = title; $0.mode = options.file != nil ? "music" : options.mode ?? ""
        $0.loop = options.loop; $0.startedAt = activityBegan
        $0.detail = options.mode == "touch" ? "Slide left/right for pitch; move up for vibrato." :
            options.mode == "test" ? "A short 1 kHz reference tone. Listen near the trackpad." : "Every sound comes from the trackpad."
    }
    motorHealth.reset()
    let group = DispatchGroup()
    if interactive {
        takeTerminal(visual: !options.plain)
        playbackKeys(group: group)
        if !options.plain {
            group.enter()
            Thread {
                defer { group.leave() }
                let renderer = ActivityRenderer()
                while playbackControls.read().running { renderer.draw(); usleep(41_667) }
            }.start()
        }
    }
    if options.plain || !interactive {
        out("\n  " + playbackClean(title) + "\n")
        if interactive { out("  Space pause · R restart · L loop · +/- strength · B / Esc back\n") }
        if options.file != nil { out("  Left / Right: seek 5s · Home: restart\n  Preparing custom song…\n") }
        if options.mode == "touch" { out("  Slide left/right for pitch; move up for vibrato. No time limit.\n") }
    }
    var failure: String?, music: [MusicFrame] = [], voice: [Frame] = []
    if let path = options.file {
        playbackControls.update { $0.loading = true; $0.detail = "Loading cached audio or preparing this recording…" }
        do {
            let url = try songURL(fromInput: path)
            music = try analyseMusicFile(url, cancelled: { stopRequested }, progress: { fraction in
                playbackControls.update { $0.progress = fraction }
            })
            if !stopRequested && !music.contains(where: { $0.level > 0 }) {
                failure = "This recording has no usable audio in the trackpad's range. Try a different song or the output test in Settings."
            }
        } catch { if !stopRequested { failure = error.localizedDescription } }
    } else if options.mode == "speech" || options.mode == "rap" {
        playbackControls.update { $0.loading = true; $0.detail = "Preparing the macOS voice…" }
        voice = render(speech)
        playbackControls.update { $0.detail = playbackClean(speech) }
    }
    playbackControls.update { $0.loading = false; $0.canPause = true }
    let activityDuration: Double
    if options.file != nil { activityDuration = Double(music.count) * musicHop }
    else if options.mode == "speech" { activityDuration = Double(voice.count) * hop }
    else {
        let durations: [String: Double] = ["heartbeat": 2.28, "sweep": 6, "melody": 7.232142857,
                                           "beat": 32.0 * 60.0 / 92.0, "rap": 16.0 * 60.0 / 92.0, "test": 0.4]
        activityDuration = durations[options.mode ?? ""] ?? 0
    }
    while failure == nil && !stopRequested {
        _ = playbackControls.takeRestart()
        live { value in let submitted = value.actuations; value = LiveState(); value.actuations = submitted }
        let begun = now()
        playbackControls.update {
            $0.completed = false; $0.startedAt = begun; $0.elapsed = 0; $0.seekSeconds = 0
            $0.canSeek = options.file != nil
            $0.duration = activityDuration
        }
        if options.file != nil { playMusicFrames(music) }
        else {
            switch options.mode {
            case "heartbeat": enter(.heart, 1, "HEARTBEAT"); heartbeat()
            case "sweep": enter(.sweep, 1, "SWEEP"); sweep(seconds: 6)
            case "melody": enter(.sing, 1, "MELODY"); sing()
            case "beat": enter(.beat, 1, "BEAT"); groove(bars: 8, rapBar: 9, rap: [], rapText: "")
            case "rap": enter(.beat, 1, "RAP"); groove(bars: 4, rapBar: 0, rap: voice, rapText: speech)
            case "speech": enter(.talk, 1, "SPEECH"); talk(voice, text: speech)
            case "test":
                enter(.sweep, 1, "OUTPUT TEST")
                var start = playbackTimestamp()
                for index in 1...20 where !interrupted() {
                    play([(1000, 1)], ms: 20, level: 1)
                    waitForAudio(start: &start, elapsed: Double(index) * 0.02)
                }
            case "touch":
                if !interactive { failure = "The touch instrument needs an interactive terminal. Open the dashboard in Terminal." }
                else {
                    enter(.touch, 1, "TOUCH")
                    touchToPlay(unlimited: true)
                    if snapshot().touchMissed && !interrupted() { failure = "Touch tracking could not start. Try the output test in Settings; other activities can still work." }
                }
            default: failure = "Unknown activity. Return to the dashboard and choose one from the menu."
            }
        }
        if let hardwareError = motorHealth.failure { failure = hardwareError }
        let health = motorHealth.snapshot()
        if failure == nil && health.attempts > 0 && health.successful == 0 {
            failure = "The driver did not accept any sound requests. " + (health.lastError ?? "The trackpad did not accept a waveform.") +
                ". Open Settings → Trackpad diagnostics → Trackpad report for details."
        }
        if failure != nil || stopRequested { break }
        if playbackControls.read().restart { continue }
        if playbackControls.read().loop { pause(0.15); continue }
        if !interactive || !dashboardChild { break }
        let ended = now()
        playbackControls.update { $0.completed = true; $0.endedAt = ended; $0.canSeek = false; $0.seekSeconds = 0 }
        if options.plain { out("\n  Finished. R / Space replay · Enter / B return\n") }
        while !stopRequested {
            let state = playbackControls.read()
            if state.restart || state.loop { break }
            usleep(10_000)
        }
    }
    playbackControls.update { $0.running = false; $0.paused = false }
    group.wait()
    restoreTerminal()
    if let failure {
        FileHandle.standardError.write(Data(("\n  " + failure + "\n").utf8))
        return 1
    }
    return 0
}
