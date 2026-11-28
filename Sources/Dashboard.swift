// Interactive launcher for TouchSpeaker. Each activity runs in its own child process,
// so returning to the dashboard never reuses an old renderer or keyboard thread.
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private var dashboardPendingSignal: Int32 = 0
private var dashboardShouldExit = false

private struct DashboardSettings: Codable {
    var voice: String? = nil
    var external = false
    var strength: Float = 0.7
}

private struct DashboardItem {
    let title: String
    let detail: String
    init(_ title: String, _ detail: String = "") { self.title = title; self.detail = detail }
}

private enum DashboardKey {
    case up, down, left, right, home, end, enter, escape, interrupt, backspace, tab, clear
    case character(String), eof, other
}

/// Strip control bytes from user-supplied filenames and speech before drawing them.
/// The original strings are retained for file access and speech synthesis.
private func dashboardClean(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.filter {
        !CharacterSet.controlCharacters.contains($0) &&
        !((0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value))
    }))
}

private func dashboardCharacterWidth(_ character: Character) -> Int {
    character.unicodeScalars.map { scalar -> Int in
        let n = scalar.value
        if CharacterSet.nonBaseCharacters.contains(scalar) || n == 0x200D || n == 0xFE0F { return 0 }
        if (0x1100...0x115F).contains(n) || (0x2E80...0xA4CF).contains(n) ||
            (0xAC00...0xD7A3).contains(n) || (0xF900...0xFAFF).contains(n) ||
            (0xFE10...0xFE6F).contains(n) || (0xFF01...0xFF60).contains(n) ||
            (0x1F000...0x1FAFF).contains(n) || (0x20000...0x3FFFF).contains(n) { return 2 }
        return 1
    }.max() ?? 0
}

private func dashboardClip(_ text: String, to width: Int) -> String {
    guard width > 0 else { return "" }
    var result = "", used = 0
    for ch in dashboardClean(text) {
        let w = dashboardCharacterWidth(ch)
        if used + w > width { break }
        result.append(ch); used += w
    }
    return result
}

private func dashboardDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "--:--" }
    let s = Int(min(seconds, 999_999))
    return String(format: "%d:%02d", s / 60, s % 60)
}

private final class DashboardTerminal {
    let isTTY = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
    let visual: Bool
    private var saved = termios()
    private var active = false
    private var inputEnded = false
    private(set) var ended: Bool {
        get { inputEnded || dashboardShouldExit }
        set { inputEnded = newValue }
    }
    private var pasted = false

    init(plain: Bool) {
        visual = !plain && isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 &&
            ProcessInfo.processInfo.environment["TERM"] != "dumb"
    }

    deinit { suspend() }

    func write(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    func size() -> (width: Int, height: Int) {
        var ws = winsize()
        if ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &ws) == 0, ws.ws_col > 0, ws.ws_row > 0 {
            return (Int(ws.ws_col), Int(ws.ws_row))
        }
        return (80, 24)
    }

    func resume() {
        guard isTTY, !active else { return }
        guard tcgetattr(STDIN_FILENO, &saved) == 0 else { return }
        var raw = saved
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        raw.c_iflag &= ~tcflag_t(ICRNL | IXON)
        withUnsafeMutableBytes(of: &raw.c_cc) {
            $0[Int(VMIN)] = 1; $0[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return }
        active = true
        if visual { write("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?2004h") }
    }

    func suspend() {
        guard active else { return }
        if visual { write("\u{1B}[?2004l\u{1B}[0m\u{1B}[?25h\u{1B}[?1049l") }
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &saved)
        active = false
        pasted = false
    }

    func ready(_ milliseconds: Int32 = 0) -> Bool {
        var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        return poll(&fd, 1, milliseconds) > 0
    }

    private func byte() -> UInt8? {
        var b: UInt8 = 0
        let result = read(STDIN_FILENO, &b, 1)
        if result == 1 { return b }
        if result == 0 { ended = true }
        return nil
    }

    func key() -> DashboardKey {
        if ended { return .eof }
        while !ready(100) {
            if dashboardPendingSignal != 0 {
                let s = dashboardPendingSignal; dashboardPendingSignal = 0
                if s == SIGTERM || s == SIGHUP { ended = true; return .eof }
                return .interrupt
            }
        }
        guard let b = byte() else { return ended ? .eof : .other }
        switch b {
        case 3: return .interrupt // Ctrl-C: cancel this screen, or quit from home.
        case 4: ended = true; return .eof
        case 9: return .tab
        case 21: return .clear
        case 10, 13: return pasted ? .character(" ") : .enter
        case 8, 127: return .backspace
        case 27:
            guard ready(35) else { return .escape }
            guard let next = byte() else { return .escape }
            guard next == 91 || next == 79 else { return .other }
            var seq = String(UnicodeScalar(next))
            for _ in 0..<24 {
                guard ready(35), let c = byte() else { break }
                seq.append(Character(UnicodeScalar(c)))
                if (0x40...0x7E).contains(c) { break }
            }
            switch seq {
            case "[A", "OA": return .up
            case "[B", "OB": return .down
            case "[C", "OC": return .right
            case "[D", "OD": return .left
            case "[H", "OH", "[1~": return .home
            case "[F", "OF", "[4~": return .end
            case "[200~": pasted = true; return .other
            case "[201~": pasted = false; return .other
            default: return .other
            }
        case 32...126: return .character(String(UnicodeScalar(b)))
        case 0xC2...0xF4:
            let count = b < 0xE0 ? 2 : b < 0xF0 ? 3 : 4
            var bytes = [b]
            for _ in 1..<count {
                guard ready(100), let next = byte() else { return .other }
                bytes.append(next)
            }
            if let s = String(bytes: bytes, encoding: .utf8) { return .character(s) }
            return .other
        default: return .other
        }
    }

    func lines(_ lines: [String]) {
        if visual {
            let dims = size(), width = max(1, dims.width - 2)
            write("\u{1B}[0m\u{1B}[38;5;252m\u{1B}[48;5;234m\u{1B}[H\u{1B}[2J")
            for (i, line) in lines.prefix(max(1, dims.height - 1)).enumerated() {
                write("\u{1B}[\(i + 1);2H" + dashboardClip(line, to: width))
            }
        } else {
            write("\n" + lines.map(dashboardClean).joined(separator: "\n") + "\n")
        }
    }

    func menu(_ title: String, subtitle: [String] = [], items: [DashboardItem],
              selection: inout Int, home: Bool = false) -> Int? {
        guard !items.isEmpty else { return nil }
        selection = max(0, min(items.count - 1, selection))
        while !ended {
            let height = size().height
            let visible = visual ? max(1, height - 8 - subtitle.count) : items.count
            let start = max(0, min(selection - visible / 2, items.count - min(visible, items.count)))
            var screen = ["TouchSpeaker  /  \(title.uppercased())", ""]
            screen += subtitle.map(dashboardClean)
            if !subtitle.isEmpty { screen.append("") }
            let stop = min(items.count, start + visible)
            for i in start..<stop {
                let marker = i == selection ? ">" : " "
                let detail = items[i].detail.isEmpty ? "" : "  ·  " + items[i].detail
                screen.append("\(marker) \(i + 1). \(items[i].title)\(detail)")
            }
            if items.count > visible { screen.append("  \(start + 1)–\(stop) of \(items.count)") }
            screen += ["", isTTY ? "↑/↓ or j/k  Move    Enter  Open    1–9  Quick select" : "Type an item number and press Return.",
                       home ? "q  Quit" : "b / Esc / q  Back"]
            lines(screen)
            if !isTTY {
                write("> ")
                guard let value = readLine() else { ended = true; return nil }
                let input = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if ["q", "quit", "exit"].contains(input) || (!home && ["b", "back"].contains(input)) { return nil }
                if let n = Int(input), n > 0, n <= items.count { selection = n - 1; return selection }
                continue
            }
            switch key() {
            case .up: selection = (selection + items.count - 1) % items.count
            case .down: selection = (selection + 1) % items.count
            case .home: selection = 0
            case .end: selection = items.count - 1
            case .enter, .right: return selection
            case .escape, .left: if !home { return nil }
            case .interrupt, .eof: return nil
            case .character(let text):
                if text == "k" { selection = (selection + items.count - 1) % items.count }
                else if text == "j" { selection = (selection + 1) % items.count }
                else if ["q", "Q"].contains(text) { return nil }
                else if ["b", "B"].contains(text), !home { return nil }
                else if let n = Int(text), n > 0, n <= min(9, items.count) { selection = n - 1; return selection }
            default: break
            }
        }
        return nil
    }

    func input(_ title: String, prompt: String, hint: String = "", initial: String = "",
               limit: Int = 2048) -> String? {
        var value = initial
        if !isTTY {
            lines([title, prompt, hint, "Leave empty to go back."])
            write("> ")
            guard let s = readLine() else { ended = true; return nil }
            return s.isEmpty ? nil : String(s.prefix(limit))
        }
        if !visual {
            lines(["TouchSpeaker / " + title, prompt, hint, "Enter confirms; Esc cancels."])
            write("> " + dashboardClean(value))
            while !ended {
                switch key() {
                case .enter:
                    write("\n")
                    return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
                case .escape, .interrupt, .eof: write("\n"); return nil
                case .backspace:
                    if let last = value.last {
                        write(String(repeating: "\u{8} \u{8}", count: dashboardCharacterWidth(last)))
                        value.removeLast()
                    }
                case .clear:
                    write(String(repeating: "\u{8} \u{8}", count: value.reduce(0) { $0 + dashboardCharacterWidth($1) }))
                    value = ""
                case .character(let s):
                    if value.count + s.count <= limit { value += s; write(s) }
                default: break
                }
            }
            return nil
        }
        while !ended {
            let width = max(10, size().width - 6)
            var tail = value
            while tail.reduce(0, { $0 + dashboardCharacterWidth($1) }) > width - 2 { tail.removeFirst() }
            lines(["TouchSpeaker  /  \(title.uppercased())", "", prompt, hint, "", "> " + tail + "▏", "", "Enter  Confirm    Esc  Cancel    Ctrl-U  Clear"])
            switch key() {
            case .enter: return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
            case .escape, .interrupt, .eof: return nil
            case .backspace: if !value.isEmpty { value.removeLast() }
            case .clear: value = ""
            case .character(let s): if value.count + s.count <= limit { value += s }
            default: break
            }
        }
        return nil
    }

    func notice(_ title: String, _ text: String) {
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if !isTTY {
            lines(["TouchSpeaker  /  \(title.uppercased())", ""] + paragraphs + ["", "Enter  Back"])
            write("Press Return to continue: ")
            if readLine() == nil { ended = true }
            return
        }
        var offset = 0
        while !ended {
            let dims = size(), width = max(12, dims.width - 4)
            var wrapped: [String] = []
            for paragraph in paragraphs {
                var row = "", columns = 0
                for ch in dashboardClean(paragraph) {
                    let w = dashboardCharacterWidth(ch)
                    if columns + w > width { wrapped.append(row); row = ""; columns = 0 }
                    row.append(ch); columns += w
                }
                wrapped.append(row)
            }
            let capacity = visual ? max(1, dims.height - 6) : wrapped.count
            offset = max(0, min(offset, max(0, wrapped.count - capacity)))
            var page = ["TouchSpeaker  /  \(title.uppercased())", ""]
            page += Array(wrapped.dropFirst(offset).prefix(capacity))
            page += ["", wrapped.count > capacity ? "↑/↓  Scroll    Enter / Esc  Back" : "Enter / Esc  Back"]
            lines(page)
            switch key() {
            case .enter, .escape, .interrupt, .eof: return
            case .up: offset = max(0, offset - 1)
            case .down: offset += 1
            case .character(let s) where ["b", "q"].contains(s): return
            case .character(let s) where s == "j": offset += 1
            case .character(let s) where s == "k": offset = max(0, offset - 1)
            default: break
            }
        }
    }

    func importCancelled() -> Bool {
        if dashboardPendingSignal != 0 {
            let s = dashboardPendingSignal; dashboardPendingSignal = 0
            if s == SIGTERM || s == SIGHUP { ended = true }
            return true
        }
        guard isTTY, ready() else { return false }
        switch key() {
        case .escape, .interrupt, .eof: return true
        case .character(let s) where ["q", "b"].contains(s): return true
        default: return false
        }
    }
}

private final class Dashboard {
    let terminal: DashboardTerminal
    private let settingsURL: URL
    private var settings: DashboardSettings
    private var settingsNote = ""
    private var library: SongLibrary?
    private var libraryError = ""

    init(plain: Bool, initialVoice: String?, initialExternal: Bool, initialStrength: Float,
         explicitOptions: Set<String>, supportRoot: URL?) {
        terminal = DashboardTerminal(plain: plain)
        let support = supportRoot ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NoSpeaker", isDirectory: true)
        settingsURL = support.appendingPathComponent("settings.json")
        if let data = try? Data(contentsOf: settingsURL),
           let loaded = try? JSONDecoder().decode(DashboardSettings.self, from: data),
           loaded.strength.isFinite, (0...1).contains(loaded.strength) {
            settings = loaded
        } else { settings = DashboardSettings() }
        if initialVoice != nil || explicitOptions.contains("--voice") { settings.voice = initialVoice }
        if initialExternal || explicitOptions.contains("--external") { settings.external = initialExternal }
        if explicitOptions.contains("--strength") { settings.strength = min(1, max(0, initialStrength)) }
        do { library = try SongLibrary(root: support) }
        catch { libraryError = error.localizedDescription }
    }

    private func saveSettings() {
        do {
            try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(settings).write(to: settingsURL, options: .atomic)
            settingsNote = "Settings saved."
        } catch {
            settingsNote = "Using settings for this session; couldn't save them."
            terminal.notice("Settings", settingsNote + "\n" + error.localizedDescription)
        }
    }

    func run() -> Int32 {
        terminal.resume()
        defer { terminal.suspend() }
        var selected = 0
        let entries = [DashboardItem("Say something", "type your own words"),
                       DashboardItem("Melody", "play the original tune"),
                       DashboardItem("Beat", "drums and bass"),
                       DashboardItem("Rap", "voice over a beat"),
                       DashboardItem("Touch instrument", "play for as long as you like"),
                       DashboardItem("Tone sweep", "100 Hz to 4 kHz"),
                       DashboardItem("Heartbeat", "feel and hear the pulse"),
                       DashboardItem("Custom songs", "import and play MP3 files"),
                       DashboardItem("Settings", "voice, trackpad and strength"),
                       DashboardItem("Original show", "optional guided presentation"),
                       DashboardItem("Help", "controls and how it works")]
        while !terminal.ended {
            let output = settings.external ? "External Magic Trackpad" : "Built-in / available trackpad"
            let subtitle = ["Choose anything. Every activity returns here.",
                            "\(output)  ·  Strength \(Int(settings.strength * 100))%"]
            guard let choice = terminal.menu("Dashboard", subtitle: subtitle, items: entries,
                                             selection: &selected, home: true) else { break }
            switch choice {
            case 0: speak()
            case 1: launch(["--mode", "melody"], title: "Melody")
            case 2: launch(["--mode", "beat"], title: "Beat")
            case 3: launch(["--mode", "rap"], title: "Rap")
            case 4: launch(["--mode", "touch"], title: "Touch instrument")
            case 5: launch(["--mode", "sweep"], title: "Tone sweep")
            case 6: launch(["--mode", "heartbeat"], title: "Heartbeat")
            case 7: songs()
            case 8: preferences()
            case 9: launch(["--mode", "show"], title: "Original show")
            default: help()
            }
        }
        return 0
    }

    private func launch(_ activity: [String], title: String) {
        let p = Process()
        let path = CommandLine.arguments[0]
        p.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: path).standardizedFileURL
        var args = activity + ["--dashboard-child", "--strength", String(settings.strength)]
        if let voice = settings.voice { args += ["--voice", voice] }
        if settings.external { args.append("--external") }
        if !terminal.visual { args.append("--plain") }
        p.arguments = args
        p.standardInput = FileHandle.standardInput
        p.standardOutput = FileHandle.standardOutput
        p.standardError = FileHandle.standardError
        terminal.suspend()
        let previousForeground = terminal.isTTY ? tcgetpgrp(STDIN_FILENO) : -1
        // Process can start a separate process group. Give the child's actual
        // group the terminal before it reads a key, otherwise it gets
        // SIGTTIN. Ignore SIGTTOU while the parent reclaims the terminal later.
        let oldTTOU = signal(SIGTTOU, SIG_IGN)
        func reclaimTerminal() {
            if previousForeground > 0 { _ = tcsetpgrp(STDIN_FILENO, previousForeground) }
        }
        defer {
            reclaimTerminal()
            _ = signal(SIGTTOU, oldTTOU)
            terminal.resume()
        }
        do {
            try p.run()
            if previousForeground > 0 {
                let group = getpgid(p.processIdentifier)
                if group > 0 {
                    if tcsetpgrp(STDIN_FILENO, group) != 0, p.isRunning, getpgid(p.processIdentifier) > 0 {
                        p.terminate(); _ = kill(p.processIdentifier, SIGCONT); p.waitUntilExit()
                        throw NSError(domain: "NoSpeaker", code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Could not hand the terminal to the player. Try opening a new Terminal window."])
                    }
                    _ = kill(p.processIdentifier, SIGCONT) // cover a read before handoff
                }
            }
            while p.isRunning {
                if dashboardPendingSignal != 0 {
                    let s = dashboardPendingSignal; dashboardPendingSignal = 0
                    _ = kill(p.processIdentifier, s == SIGINT ? SIGINT : SIGTERM)
                }
                usleep(25_000)
            }
            p.waitUntilExit()
            if dashboardPendingSignal == SIGINT { dashboardPendingSignal = 0 }
            reclaimTerminal()
            if p.terminationStatus != 0 {
                // Stay on the ordinary terminal until the user has read the child's error.
                terminal.write("\n\(dashboardClean(title)) stopped (status \(p.terminationStatus)). The dashboard is still available.\n")
                if terminal.isTTY {
                    terminal.write("Press Return to return to the dashboard: ")
                    _ = readLine()
                }
            }
        } catch {
            reclaimTerminal()
            terminal.resume()
            terminal.notice("Could not start \(title)", error.localizedDescription)
        }
    }

    private func speak() {
        while !terminal.ended {
            guard let text = terminal.input("Say something", prompt: "What should your trackpad say?",
                                            hint: "Your selected macOS voice is used. Esc goes back.", limit: 500) else { return }
            launch(["--mode", "speech", "--text", text], title: "Say something")
        }
    }

    private func songs() {
        guard let library else { terminal.notice("Song library unavailable", libraryError); return }
        var selection = 0
        while !terminal.ended {
            let songs: [SongEntry]
            do { songs = try library.entries() }
            catch { terminal.notice("Could not read songs", error.localizedDescription); return }
            var items = [DashboardItem("Import MP3 / audio file", "choose or drag in a song")]
            items += songs.map { DashboardItem($0.title, dashboardDuration($0.duration)) }
            let subtitle = songs.isEmpty ? ["No songs yet. Import a file to start.", "Songs play through the trackpad as simplified tones."] :
                ["\(songs.count) saved song\(songs.count == 1 ? "" : "s")  ·  select one to play or remove", "Songs play through the trackpad as simplified tones."]
            guard let choice = terminal.menu("Custom songs", subtitle: subtitle, items: items, selection: &selection) else { return }
            if choice == 0 { importSong(library); continue }
            let song = songs[choice - 1]
            var action = 0
            while !terminal.ended {
                guard let selected = terminal.menu(song.title,
                    subtitle: [dashboardDuration(song.duration) + "  ·  imported copy"],
                    items: [DashboardItem("Play song", "Space pauses; b / Esc returns"),
                            DashboardItem("Remove from library", "your original file is kept")], selection: &action) else { break }
                if selected == 0 { launch(["--file", library.fileURL(for: song).path], title: song.title) }
                else {
                    var confirmation = 0
                    let answer = terminal.menu("Remove song?", subtitle: [song.title, "Only the imported copy will be removed."],
                        items: [DashboardItem("Keep song"), DashboardItem("Remove song")], selection: &confirmation)
                    if answer == 1 {
                        do { try library.remove(song) }
                        catch { terminal.notice("Could not remove song", error.localizedDescription) }
                        break
                    }
                }
            }
        }
    }

    private func importSong(_ library: SongLibrary) {
        var choice = 0
        var items = [DashboardItem("Paste or drag a file path", "MP3, M4A, WAV or AIFF")]
        #if os(macOS)
        items.insert(DashboardItem("Choose file…", "open the Mac file picker"), at: 0)
        #endif
        guard let selected = terminal.menu("Import song", subtitle: ["The file is copied into your personal song library."],
                                            items: items, selection: &choice) else { return }
        let url: URL
        do {
            #if os(macOS)
            if selected == 0 {
                guard let picked = try chooseSongFile() else { return }
                url = picked
            } else {
                guard let input = terminal.input("Import song", prompt: "Paste a path or drag a file from Finder, then press Return.",
                                                 hint: "Paths with spaces are supported. Esc cancels.") else { return }
                url = try songURL(fromInput: input)
            }
            #else
            _ = selected
            guard let input = terminal.input("Import song", prompt: "Paste a path, then press Return.") else { return }
            url = try songURL(fromInput: input)
            #endif
            terminal.lines(["TouchSpeaker  /  IMPORTING", "", url.lastPathComponent, "", "Checking audio…", "", "Esc / b / q  Cancel"])
            var shown = -1
            let imported = try library.importFile(url, cancelled: { self.terminal.importCancelled() }, progress: { progress in
                let n = Int(min(1, max(0, progress)) * 100)
                if n == 100 || n / 5 != shown / 5 || shown < 0 {
                    shown = n
                    self.terminal.lines(["TouchSpeaker  /  IMPORTING", "", url.lastPathComponent, "", "Importing  \(n)%", "", "Esc / b / q  Cancel"])
                }
            })
            terminal.notice("Song imported", "\(imported.title)  ·  \(dashboardDuration(imported.duration))\nSelect it in Custom songs to play.")
        } catch {
            terminal.notice("Import", error.localizedDescription)
        }
    }

    #if os(macOS)
    private func chooseSongFile() throws -> URL? {
        let p = Process(), output = Pipe(), errors = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "try", "-e", "set chosen to choose file with prompt \"Import a song into TouchSpeaker\" of type {\"public.audio\"}",
                       "-e", "return POSIX path of chosen", "-e", "on error number -128", "-e", "return \"\"", "-e", "end try"]
        p.standardOutput = output; p.standardError = errors
        terminal.suspend()
        defer { terminal.resume() }
        try p.run()
        while p.isRunning {
            if dashboardPendingSignal != 0 { dashboardPendingSignal = 0; p.terminate() }
            usleep(50_000)
        }
        p.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        guard p.terminationStatus == 0 else {
            let message = String(data: errorData, encoding: .utf8) ?? "The file picker could not open. Try Paste or drag a file path."
            throw NSError(domain: "NoSpeaker", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        let path = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .newlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }
    #endif

    private func preferences() {
        var selection = 0
        while !terminal.ended {
            let voice = settings.voice ?? "System default"
            guard let selected = terminal.menu("Settings", subtitle: [settingsNote.isEmpty ? "Changes apply to every activity and are saved." : settingsNote],
                items: [DashboardItem("Voice", voice),
                        DashboardItem("Trackpad", settings.external ? "External Magic Trackpad" : "Built-in / available"),
                        DashboardItem("Strength", "\(Int(settings.strength * 100))%"),
                        DashboardItem("Reset settings", "default voice, automatic trackpad, 70% strength")], selection: &selection) else { return }
            switch selected {
            case 0: voices()
            case 1:
                var selected = settings.external ? 1 : 0
                if let choice = terminal.menu("Trackpad", subtitle: ["Select the output for the next activity."],
                    items: [DashboardItem("Built-in / available trackpad"), DashboardItem("External Magic Trackpad")], selection: &selected) {
                    settings.external = choice == 1; saveSettings()
                }
            case 2:
                let values: [Float] = [0.25, 0.5, 0.7, 0.85, 1.0]
                var selected = values.indices.min(by: { abs(values[$0] - settings.strength) < abs(values[$1] - settings.strength) }) ?? 2
                if let choice = terminal.menu("Strength", subtitle: ["Controls trackpad output; speaker volume is unchanged."],
                    items: values.map { DashboardItem("\(Int($0 * 100))%") }, selection: &selected) {
                    settings.strength = values[choice]; saveSettings()
                }
            default:
                settings = DashboardSettings(); saveSettings()
            }
        }
    }

    private func voices() {
        #if os(macOS)
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say"); p.arguments = ["-v", "?"]
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                terminal.notice("Voices", "macOS couldn't list the installed voices."); return
            }
            let list = String(data: data, encoding: .utf8) ?? ""
            let regex = try NSRegularExpression(pattern: "^(.+?)\\s+[A-Za-z]{2,3}[_-][A-Za-z0-9_-]+\\s+")
            var names: [String] = []
            for line in list.split(separator: "\n").map(String.init) {
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                if let match = regex.firstMatch(in: line, range: range), let r = Range(match.range(at: 1), in: line) {
                    let name = String(line[r]).trimmingCharacters(in: .whitespaces)
                    if !names.contains(name) { names.append(name) }
                }
            }
            names.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            var selected = settings.voice.flatMap { names.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            if let choice = terminal.menu("Voice", subtitle: ["Choose one of this Mac's installed voices."],
                items: [DashboardItem("System default")] + names.map { DashboardItem($0) }, selection: &selected) {
                settings.voice = choice == 0 ? nil : names[choice - 1]; saveSettings()
            }
        } catch { terminal.notice("Voices", error.localizedDescription) }
        #else
        terminal.notice("Voices", "Installed system voices are available on macOS.")
        #endif
    }

    private func help() {
        var selection = 0
        let topics = [DashboardItem("Controls"), DashboardItem("Custom songs"), DashboardItem("Trackpad and sound"), DashboardItem("About")]
        while let choice = terminal.menu("Help", items: topics, selection: &selection) {
            switch choice {
            case 0:
                terminal.notice("Controls", "Menus: arrows or j/k, Enter, or number keys 1–9.\nBack: b, Esc or q. At home, q exits.\nTyping: Enter confirms; Esc cancels.\nPlaying: b, q, Esc or Ctrl-C returns.\nCustom songs: Space pauses and resumes.\nTouch instrument: play until you choose to go back.")
            case 1:
                terminal.notice("Custom songs", "Open Custom songs, then Import.\nChoose an MP3 or paste/drag its path.\nAn independent copy is kept in your song library.\nSelect a saved song to play or remove it.\nRemoval keeps your original file.\nMusic is simplified to tones the trackpad can play.\nIt will sound different from a normal speaker.")
            case 2:
                terminal.notice("Trackpad and sound", "Use a Force Touch trackpad on a supported Mac.\nSelect External in Settings for a Magic Trackpad.\nPut the Mac on a table for clearer sound.\nMuting the speakers does not mute the trackpad.\nUse Settings > Strength to adjust its output.\nTouch only when playing the touch instrument.")
            default:
                terminal.notice("About", "TouchSpeaker — terminal dashboard edition.\nOriginal trackpad engine: Cody Collier / a90.com.\nOriginal source: github.com/os6/nospeaker.\nOriginal engine: MIT; see LICENSES/nospeaker-MIT.txt.\nUses macOS's private MultitouchSupport framework.\nIndependent activities and a local song library.")
            }
        }
    }
}

/// Starts before the engine opens any hardware, so settings and imports remain
/// usable even when no trackpad is connected. Explicit CLI options override saved
/// settings; omitted options preserve them.
func runDashboard(plain: Bool, initialVoice: String?, initialExternal: Bool,
                  initialStrength: Float, explicitOptions: Set<String> = [], supportRoot: URL? = nil) -> Int32 {
    dashboardPendingSignal = 0
    dashboardShouldExit = false
    let oldInt = signal(SIGINT) { signal in dashboardPendingSignal = signal }
    let oldTerm = signal(SIGTERM) { signal in dashboardPendingSignal = signal; dashboardShouldExit = true }
    let oldHup = signal(SIGHUP) { signal in dashboardPendingSignal = signal; dashboardShouldExit = true }
    defer {
        _ = signal(SIGINT, oldInt); _ = signal(SIGTERM, oldTerm); _ = signal(SIGHUP, oldHup)
    }
    return Dashboard(plain: plain, initialVoice: initialVoice, initialExternal: initialExternal,
                     initialStrength: initialStrength, explicitOptions: explicitOptions, supportRoot: supportRoot).run()
}
