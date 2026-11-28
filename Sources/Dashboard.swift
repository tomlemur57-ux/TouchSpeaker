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
    var strength: Float = 1
    var loop = false
    var dark = true
    var lastActivity = 0
    var lastSongID: String? = nil

    private enum CodingKeys: String, CodingKey {
        case voice, external, strength, loop, dark, lastActivity, lastSongID
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        voice = try values.decodeIfPresent(String.self, forKey: .voice)
        external = try values.decodeIfPresent(Bool.self, forKey: .external) ?? false
        let savedStrength = try values.decodeIfPresent(Float.self, forKey: .strength) ?? 1
        strength = savedStrength.isFinite ? min(1, max(0, savedStrength)) : 1
        loop = try values.decodeIfPresent(Bool.self, forKey: .loop) ?? false
        dark = try values.decodeIfPresent(Bool.self, forKey: .dark) ?? true
        lastActivity = try values.decodeIfPresent(Int.self, forKey: .lastActivity) ?? 0
        lastSongID = try values.decodeIfPresent(String.self, forKey: .lastSongID)
    }
}

private struct DashboardItem {
    let title: String
    let detail: String
    init(_ title: String, _ detail: String = "") { self.title = title; self.detail = detail }
}

private enum DashboardKey {
    case up, down, left, right, home, end, pageUp, pageDown, enter, escape, interrupt
    case backspace, delete, tab, clear, resize
    case character(String), eof, other
}

private struct DashboardChoice {
    let index: Int
    var alternate = false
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

private func dashboardWidth(_ text: String) -> Int {
    dashboardClean(text).reduce(0) { $0 + dashboardCharacterWidth($1) }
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
    private var shown: [String] = []
    private var shownSize = (width: 0, height: 0)
    private var searches: [String: String] = [:]
    var dark = true {
        didSet { if oldValue != dark { shown = []; shownSize = (0, 0) } }
    }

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
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | IEXTEN | ISIG)
        raw.c_iflag &= ~tcflag_t(BRKINT | ICRNL | INPCK | ISTRIP | IXON)
        withUnsafeMutableBytes(of: &raw.c_cc) {
            $0[Int(VMIN)] = 1; $0[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return }
        active = true
        shown = []; shownSize = (0, 0)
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
        let initialSize = size()
        while true {
            if dashboardPendingSignal != 0 {
                let s = dashboardPendingSignal; dashboardPendingSignal = 0
                if s == SIGTERM || s == SIGHUP { ended = true; return .eof }
                return .interrupt
            }
            if ready(100) { break }
            if ended { return .eof }
            let currentSize = size()
            if visual && (initialSize.width != currentSize.width || initialSize.height != currentSize.height) {
                return .resize
            }
        }
        guard let b = byte() else { return ended ? .eof : .other }
        switch b {
        case 1: return pasted ? .other : .home
        case 5: return pasted ? .other : .end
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
            case "[3~": return .delete
            case "[5~": return .pageUp
            case "[6~": return .pageDown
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
            let dims = size(), width = max(1, dims.width - 2), height = max(1, dims.height - 1)
            let frame = Array(lines.prefix(height)).map { dashboardClip($0, to: width) }
            let reset = shownSize.width != dims.width || shownSize.height != dims.height
            // Like the original Canvas renderer, write only what changed.
            let palette = dark ? "\u{1B}[38;2;240;240;240m\u{1B}[48;2;0;0;0m" :
                                 "\u{1B}[38;2;12;12;12m\u{1B}[48;2;246;245;241m"
            var output = reset ? "\u{1B}[0m" + palette + "\u{1B}[H\u{1B}[2J" : ""
            for i in 0..<max(frame.count, reset ? 0 : shown.count) {
                let line = i < frame.count ? frame[i] : ""
                if !reset, i < shown.count, shown[i] == line { continue }
                let style = i == 0 ? "\u{1B}[1m" : line.hasPrefix("> ") ? "\u{1B}[7m" : ""
                output += "\u{1B}[\(i + 1);1H\u{1B}[0m" + palette + "\u{1B}[2K\u{1B}[2G" + style + line + "\u{1B}[0m"
            }
            shown = frame; shownSize = dims
            if !output.isEmpty { write(output) }
        } else {
            write("\n" + lines.map(dashboardClean).joined(separator: "\n") + "\n")
        }
    }

    func clearSearch(_ title: String) { searches[title] = nil }

    func menu(_ title: String, subtitle: [String] = [], items: [DashboardItem],
              selection: inout Int, home: Bool = false, searchable: Bool = false,
              pinned: Int = 0) -> Int? {
        choiceMenu(title, subtitle: subtitle, items: items, selection: &selection,
                   home: home, searchable: searchable, pinned: pinned)?.index
    }

    func choiceMenu(_ title: String, subtitle: [String] = [], items: [DashboardItem],
                    selection: inout Int, home: Bool = false, searchable: Bool = false,
                    pinned: Int = 0, alternate: String? = nil,
                    shortcuts: [String: Int] = [:]) -> DashboardChoice? {
        guard !items.isEmpty else { return nil }
        selection = max(0, min(items.count - 1, selection))
        var query = searchable ? searches[title, default: ""] : ""
        var editingSearch = false
        defer { if searchable { searches[title] = query } }
        while !ended {
            let matching = items.indices.filter { index in
                index < pinned || query.isEmpty ||
                    (items[index].title + " " + items[index].detail)
                        .range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            if !matching.contains(selection), let first = matching.first(where: { $0 >= pinned }) ?? matching.first {
                selection = first
            }
            let position = matching.firstIndex(of: selection) ?? 0
            let dims = size()
            let compact = visual && dims.height < 17
            var screen = ["TouchSpeaker  /  \(title.uppercased())"]
            if !compact { screen.append("") }
            screen += (compact ? Array(subtitle.prefix(1)) : subtitle).map(dashboardClean)
            if searchable {
                screen.append(editingSearch ? "Find: \(query)▏" :
                    query.isEmpty ? "/  Search by name" : "Find: \(query)  (/ edit, Ctrl-U clear)")
            }
            screen.append("")
            let footerHeight = compact ? 3 : 5
            let capacity = visual ? max(1, dims.height - screen.count - footerHeight - 1) : max(1, matching.count)
            let start = max(0, min(position - capacity / 2, matching.count - min(capacity, matching.count)))
            let stop = min(matching.count, start + capacity)
            let listWidth = max(1, dims.width - 3)
            if matching.isEmpty {
                screen.append("  No matches. Change the search or press Ctrl-U.")
            } else {
                for position in start..<stop {
                    let index = matching[position], item = items[index]
                    let marker = index == selection ? ">" : " "
                    let number = String(position + 1)
                    var row = "\(marker) \(number.count == 1 ? " " : "")\(number)  \(item.title)"
                    if dims.width >= 72 && !item.detail.isEmpty {
                        let detailSpace = min(35, listWidth / 2)
                        row = dashboardClip(row, to: max(1, listWidth - detailSpace - 2))
                        row += String(repeating: " ", count: max(2, listWidth - detailSpace - dashboardWidth(row)))
                        row += item.detail
                    }
                    screen.append(row)
                }
            }
            if !compact {
                screen.append("")
                let detail = !query.isEmpty && !matching.contains(where: { $0 >= pinned }) ?
                    "No matches. Edit the search or press Ctrl-U." :
                    home && dims.width >= 72 ? "Every activity returns to this dashboard." :
                    matching.isEmpty ? "" : items[selection].detail
                let count = matching.count > capacity ? "\(position + 1)/\(matching.count)  ·  " : ""
                screen.append(count + detail)
            }
            screen.append("")
            if editingSearch {
                screen += ["Type to filter  ·  Enter / ↓ to choose", "Esc  Finish search    Ctrl-U  Clear"]
            } else if isTTY {
                screen.append(compact ? "↑/↓ Move  Enter Open  1–9 Select" : "↑/↓ or j/k  Move    Enter  Open    1–9  Select")
                let tight = dims.width < 72
                var actions = home ? "q  Quit" : tight ? "Esc Back" : "b / Esc  Back"
                if searchable { actions += tight ? "  / Find" : "    /  Search" }
                if let alternate { actions += tight ? "  d \(alternate)" : "    d  \(alternate)" }
                if shortcuts["i"] != nil { actions += tight ? "  i Import" : "    i  Import" }
                screen.append(actions)
            } else {
                screen += ["Type an item number and press Return.",
                           home ? "q  Quit" : "b  Back" + (searchable ? "    /words  Search    /  Clear search" : "") +
                            (alternate == nil ? "" : "    d number  Remove")]
            }
            lines(screen)
            if !isTTY {
                write("> ")
                guard let value = readLine() else { ended = true; return nil }
                let input = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if ["q", "quit", "exit"].contains(input.lowercased()) ||
                    (!home && ["b", "back"].contains(input.lowercased())) { return nil }
                if searchable && input.hasPrefix("/") { query = String(input.dropFirst()); continue }
                if alternate != nil && input.hasPrefix("d "), let n = Int(input.dropFirst(2)),
                   n > 0, n <= matching.count, matching[n - 1] >= pinned {
                    selection = matching[n - 1]; return DashboardChoice(index: selection, alternate: true)
                }
                if let n = Int(input), n > 0, n <= matching.count {
                    selection = matching[n - 1]; return DashboardChoice(index: selection)
                }
                continue
            }
            let pressed = key()
            if editingSearch {
                switch pressed {
                case .character(let text): if query.count < 100 { query += text }
                case .backspace: if !query.isEmpty { query.removeLast() }
                case .clear: query = ""
                case .enter, .escape: editingSearch = false
                case .down: editingSearch = false
                case .up: editingSearch = false
                case .interrupt, .eof: return nil
                default: break
                }
                if case .character = pressed, let first = items.indices.first(where: {
                    $0 >= pinned && (items[$0].title + " " + items[$0].detail)
                        .range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }) { selection = first }
                continue
            }
            switch pressed {
            case .up:
                if !matching.isEmpty { selection = matching[(position + matching.count - 1) % matching.count] }
            case .down:
                if !matching.isEmpty { selection = matching[(position + 1) % matching.count] }
            case .pageUp:
                if !matching.isEmpty { selection = matching[max(0, position - capacity)] }
            case .pageDown:
                if !matching.isEmpty { selection = matching[min(matching.count - 1, position + capacity)] }
            case .home: if let first = matching.first { selection = first }
            case .end: if let last = matching.last { selection = last }
            case .enter, .right:
                if !matching.isEmpty { return DashboardChoice(index: selection) }
            case .escape, .left: if !home { return nil }
            case .interrupt, .eof: return nil
            case .clear: if searchable { query = "" }
            case .character(let text):
                if text == "/" && searchable { editingSearch = true }
                else if text == "k", !matching.isEmpty { selection = matching[(position + matching.count - 1) % matching.count] }
                else if text == "j", !matching.isEmpty { selection = matching[(position + 1) % matching.count] }
                else if ["q", "Q"].contains(text) { return nil }
                else if ["b", "B"].contains(text), !home { return nil }
                else if text == "d", alternate != nil, selection >= pinned, !matching.isEmpty {
                    return DashboardChoice(index: selection, alternate: true)
                } else if let action = shortcuts[text] { return DashboardChoice(index: action) }
                else if let n = Int(text), n > 0, n <= min(9, matching.count) {
                    selection = matching[n - 1]; return DashboardChoice(index: selection)
                }
            default: break
            }
        }
        return nil
    }

    func input(_ title: String, prompt: String, hint: String = "", initial: String = "",
               limit: Int = 2048) -> String? {
        var value = String(initial.prefix(limit))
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
        var cursor = value.count
        while !ended {
            let width = max(1, size().width - 6)
            var before = String(value.prefix(cursor))
            let after = String(value.dropFirst(cursor))
            var clipped = false
            while dashboardWidth(before) > max(0, width - 1) {
                before.removeFirst(); clipped = true
            }
            let visible = (clipped ? "…" : "") + before + "▏" + after
            lines(["TouchSpeaker  /  \(title.uppercased())", "", prompt, hint, "",
                   "> " + dashboardClip(visible, to: width + 1), "",
                   "\(value.count)/\(limit) characters  ·  ←/→ to edit",
                   "Enter  Confirm    Esc  Cancel    Ctrl-U  Clear"])
            switch key() {
            case .enter: return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
            case .escape, .interrupt, .eof: return nil
            case .left: cursor = max(0, cursor - 1)
            case .right: cursor = min(value.count, cursor + 1)
            case .home: cursor = 0
            case .end: cursor = value.count
            case .backspace:
                if cursor > 0 { value.remove(at: value.index(value.startIndex, offsetBy: cursor - 1)); cursor -= 1 }
            case .delete:
                if cursor < value.count { value.remove(at: value.index(value.startIndex, offsetBy: cursor)) }
            case .clear: value = ""; cursor = 0
            case .character(let s):
                if value.count + s.count <= limit {
                    let previousCount = value.count
                    value.insert(contentsOf: s, at: value.index(value.startIndex, offsetBy: cursor))
                    cursor = min(value.count, cursor + value.count - previousCount)
                }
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
            case .pageUp: offset = max(0, offset - capacity)
            case .pageDown: offset += capacity
            case .home: offset = 0
            case .end: offset = max(0, wrapped.count - capacity)
            case .character(let s) where ["b", "q"].contains(s): return
            case .character(let s) where s == "j": offset += 1
            case .character(let s) where s == "k": offset = max(0, offset - 1)
            default: break
            }
        }
    }

    func strength(_ initial: Float) -> Float? {
        if !isTTY {
            guard let text = input("Strength", prompt: "Enter a strength from 0 to 100 percent."),
                  let value = Int(text), (0...100).contains(value) else { return nil }
            return Float(value) / 100
        }
        var value = Int((initial * 100).rounded()), digits = ""
        while !ended {
            let width = max(4, min(36, size().width - 8))
            let filled = Int((Double(value) / 100 * Double(width)).rounded())
            lines(["TouchSpeaker  /  STRENGTH", "",
                   "Trackpad output · speaker volume is unchanged.", "",
                   String(repeating: "━", count: filled) + String(repeating: "─", count: width - filled),
                   "\(value)%" + (value == 0 ? "  ·  Silent" : value == 100 ? "  ·  Full output" : ""), "",
                   "←/→  Adjust 5%    -/+  Adjust 1%",
                   "Or type a number from 0 to 100.", "",
                   "Enter  Save    Esc  Cancel"])
            switch key() {
            case .left, .down: value = max(0, value - 5); digits = ""
            case .right, .up: value = min(100, value + 5); digits = ""
            case .home: value = 0; digits = ""
            case .end: value = 100; digits = ""
            case .enter: return Float(value) / 100
            case .escape, .interrupt, .eof: return nil
            case .clear: digits = ""; value = 0
            case .backspace:
                if !digits.isEmpty { digits.removeLast(); value = Int(digits) ?? 0 }
            case .character(let character):
                if character == "-" { value = max(0, value - 1); digits = "" }
                else if character == "+" || character == "=" { value = min(100, value + 1); digits = "" }
                else if ["b", "q"].contains(character) { return nil }
                else if character.count == 1, let digit = Int(character), (0...9).contains(digit) {
                    let candidate = digits + character
                    if let number = Int(candidate), number <= 100 { digits = candidate; value = number }
                    else { digits = character; value = digit }
                }
            default: break
            }
        }
        return nil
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
    private var lastSpeech = ""
    private var voiceList: [(name: String, locale: String)]?

    init(plain: Bool, initialVoice: String?, initialExternal: Bool, initialStrength: Float,
         initialLoop: Bool, initialDark: Bool, explicitOptions: Set<String>, supportRoot: URL?) {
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
        if initialLoop || explicitOptions.contains("--loop") || explicitOptions.contains("loop") { settings.loop = initialLoop }
        if !initialDark || !explicitOptions.isDisjoint(with: ["theme", "--dark", "--light"]) { settings.dark = initialDark }
        terminal.dark = settings.dark
        do { library = try SongLibrary(root: support) }
        catch { libraryError = error.localizedDescription }
    }

    private func saveSettings(quiet: Bool = false) {
        do {
            try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(settings).write(to: settingsURL, options: .atomic)
            if !quiet { settingsNote = "Settings saved." }
        } catch {
            settingsNote = "Using settings for this session; couldn't save them."
            if !quiet { terminal.notice("Settings", settingsNote + "\n" + error.localizedDescription) }
        }
    }

    func run() -> Int32 {
        terminal.resume()
        defer { terminal.suspend() }
        var selected = min(10, max(0, settings.lastActivity))
        let entries = [DashboardItem("Say something", "type your own words"),
                       DashboardItem("Melody", "play the original tune"),
                       DashboardItem("Beat", "drums and bass"),
                       DashboardItem("Rap", "voice over a beat"),
                       DashboardItem("Touch instrument", "play for as long as you like"),
                       DashboardItem("Tone sweep", "100 Hz to 4 kHz"),
                       DashboardItem("Heartbeat", "feel and hear the pulse"),
                       DashboardItem("Custom songs", "import and play MP3 files"),
                       DashboardItem("Settings", "voice, output and playback"),
                       DashboardItem("Original show", "optional guided presentation"),
                       DashboardItem("Help", "controls and how it works")]
        while !terminal.ended {
            let output = settings.external ? "External Magic Trackpad" : "Built-in / available trackpad"
            let subtitle = ["\(output)  ·  \(Int((settings.strength * 100).rounded()))%",
                            "Voice: \(settings.voice ?? "System default")  ·  Loop \(settings.loop ? "on" : "off")"]
            guard let choice = terminal.menu("Dashboard", subtitle: subtitle, items: entries,
                                             selection: &selected, home: true) else { break }
            if choice < 7 || choice == 9 {
                settings.lastActivity = choice; saveSettings(quiet: true)
            }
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
        let originalShow = activity.starts(with: ["--mode", "show"])
        let diagnosticReport = activity.first == "--diagnose"
        var args = activity + ["--dashboard-child", "--strength", String(settings.strength)]
        if let voice = settings.voice { args += ["--voice", voice] }
        if settings.external { args.append("--external") }
        if !terminal.visual { args.append("--plain") }
        args.append(settings.dark ? "--dark" : "--light")
        if settings.loop && !originalShow && !diagnosticReport { args.append("--loop") }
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
            let interrupted = p.terminationReason == .uncaughtSignal && p.terminationStatus == SIGINT
            let failed = p.terminationStatus != 0 && !interrupted
            if !terminal.ended && (failed || diagnosticReport) {
                // Stay on the ordinary terminal until the user has read the child's error.
                if failed { terminal.write("\n\(dashboardClean(title)) stopped (status \(p.terminationStatus)). The dashboard is still available.\n") }
                if terminal.isTTY {
                    terminal.write("Press Return to return to the dashboard: ")
                    while !terminal.ended && !terminal.ready(100) {
                        if dashboardPendingSignal != 0 { dashboardPendingSignal = 0; break }
                    }
                    if !terminal.ended && terminal.ready() { _ = readLine() }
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
                                            hint: "Voice: \(settings.voice ?? "System default"). Esc goes back.",
                                            initial: lastSpeech, limit: 500) else { return }
            lastSpeech = text
            launch(["--mode", "speech", "--text", text], title: "Say something")
        }
    }

    private func songs() {
        guard let library else { terminal.notice("Song library unavailable", libraryError); return }
        var selection = 0
        var restoreSongID = settings.lastSongID
        while !terminal.ended {
            let songs: [SongEntry]
            do { songs = try library.entries() }
            catch { terminal.notice("Could not read songs", error.localizedDescription); return }
            if let id = restoreSongID, let index = songs.firstIndex(where: { $0.id == id }) { selection = index + 1 }
            restoreSongID = nil
            let items = [DashboardItem("Import MP3 / audio file", "choose a file or paste its path")] +
                songs.map { DashboardItem($0.title, dashboardDuration($0.duration)) }
            let subtitle = songs.isEmpty ? ["No songs yet. Import a file to start.", "Your original file stays where it is."] :
                ["\(songs.count) saved song\(songs.count == 1 ? "" : "s")  ·  Enter plays immediately", "Space pauses  ·  ←/→ seeks  ·  r restarts"]
            guard let choice = terminal.choiceMenu("Custom songs", subtitle: subtitle, items: items,
                selection: &selection, searchable: !songs.isEmpty, pinned: 1,
                alternate: songs.isEmpty ? nil : "Remove", shortcuts: ["i": 0]) else { return }
            if choice.index == 0 {
                if let imported = importSong(library) {
                    restoreSongID = imported.id; terminal.clearSearch("Custom songs")
                }
                continue
            }
            let song = songs[choice.index - 1]
            if choice.alternate {
                var confirmation = 0
                let answer = terminal.menu("Remove song?", subtitle: [song.title, "Only the imported copy will be removed."],
                    items: [DashboardItem("Keep song"), DashboardItem("Remove song")], selection: &confirmation)
                if answer == 1 {
                    do {
                        try library.remove(song)
                        if settings.lastSongID == song.id { settings.lastSongID = nil; saveSettings(quiet: true) }
                    } catch { terminal.notice("Could not remove song", error.localizedDescription) }
                }
            } else {
                settings.lastActivity = 7; settings.lastSongID = song.id; saveSettings(quiet: true)
                launch(["--file", library.fileURL(for: song).path], title: song.title)
            }
        }
    }

    private func importSong(_ library: SongLibrary) -> SongEntry? {
        var choice = 0
        var items = [DashboardItem("Paste or drag a file path", "MP3, M4A, WAV or AIFF")]
        #if os(macOS)
        items.insert(DashboardItem("Choose file…", "open the Mac file picker"), at: 0)
        #endif
        guard let selected = terminal.menu("Import song", subtitle: ["The file is copied into your personal song library."],
                                            items: items, selection: &choice) else { return nil }
        let url: URL
        do {
            #if os(macOS)
            if selected == 0 {
                guard let picked = try chooseSongFile() else { return nil }
                url = picked
            } else {
                guard let input = terminal.input("Import song", prompt: "Paste a path or drag a file from Finder, then press Return.",
                                                 hint: "Paths with spaces are supported. Esc cancels.") else { return nil }
                url = try songURL(fromInput: input)
            }
            #else
            _ = selected
            guard let input = terminal.input("Import song", prompt: "Paste a path, then press Return.") else { return nil }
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
            settings.lastSongID = imported.id; saveSettings(quiet: true)
            var action = 0
            if terminal.menu("Song ready", subtitle: [imported.title, dashboardDuration(imported.duration) + "  ·  saved in your library"],
                items: [DashboardItem("Play now", "Space pauses; b / Esc returns"),
                        DashboardItem("Back to library")], selection: &action) == 0 {
                settings.lastActivity = 7; saveSettings(quiet: true)
                launch(["--file", library.fileURL(for: imported).path], title: imported.title)
            }
            return imported
        } catch SongError.cancelled {
            return nil
        } catch {
            if !terminal.ended { terminal.notice("Import", error.localizedDescription) }
        }
        return nil
    }

    #if os(macOS)
    private func captureCommand(_ executable: String, _ arguments: [String], timeout: TimeInterval? = nil,
                                cancelled: () -> Bool) throws -> (output: String, error: String, status: Int32) {
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output; process.standardError = errors
        // Drain both pipes while the command runs. A full stderr pipe must not
        // block the voice list or leave an unresponsive file picker behind.
        for handle in [output.fileHandleForReading, errors.fileHandleForReading] {
            let flags = fcntl(handle.fileDescriptor, F_GETFL)
            guard flags >= 0, fcntl(handle.fileDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw NSError(domain: "NoSpeaker", code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "The macOS helper could not open its output stream. Try again."])
            }
        }
        try process.run()
        try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
        defer { try? output.fileHandleForReading.close(); try? errors.fileHandleForReading.close() }
        var outputData = Data(), errorData = Data()
        func drain(_ handle: FileHandle, into data: inout Data) {
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = buffer.withUnsafeMutableBytes { read(handle.fileDescriptor, $0.baseAddress!, $0.count) }
                guard count > 0 else { return }
                if data.count < 1_048_576 { data.append(contentsOf: buffer.prefix(min(count, 1_048_576 - data.count))) }
            }
        }
        let started = Date()
        var cancelledByUser = false, timedOut = false
        var terminated: Date?
        while process.isRunning {
            drain(output.fileHandleForReading, into: &outputData)
            drain(errors.fileHandleForReading, into: &errorData)
            if terminated == nil {
                cancelledByUser = cancelled()
                timedOut = timeout.map { Date().timeIntervalSince(started) >= $0 } ?? false
                if cancelledByUser || timedOut { process.terminate(); terminated = Date() }
            } else if let terminated, Date().timeIntervalSince(terminated) > 0.5 {
                _ = kill(process.processIdentifier, SIGKILL)
            }
            usleep(25_000)
        }
        process.waitUntilExit()
        drain(output.fileHandleForReading, into: &outputData)
        drain(errors.fileHandleForReading, into: &errorData)
        if cancelledByUser { throw SongError.cancelled }
        if timedOut {
            throw NSError(domain: "NoSpeaker", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "macOS took too long to respond. Try again or use the system default voice."])
        }
        return (String(decoding: outputData, as: UTF8.self), String(decoding: errorData, as: UTF8.self), process.terminationStatus)
    }

    private func chooseSongFile() throws -> URL? {
        terminal.suspend()
        defer { terminal.resume() }
        let result = try captureCommand("/usr/bin/osascript",
            ["-e", "try", "-e", "set chosen to choose file with prompt \"Import a song into TouchSpeaker\" of type {\"public.audio\"}",
             "-e", "return POSIX path of chosen", "-e", "on error number -128", "-e", "return \"\"", "-e", "end try"],
            cancelled: {
                let interrupted = dashboardPendingSignal != 0 || dashboardShouldExit
                dashboardPendingSignal = 0
                return interrupted
            })
        guard result.status == 0 else {
            let message = result.error.isEmpty ? "The file picker could not open. Try Paste or drag a file path." : result.error
            throw NSError(domain: "NoSpeaker", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        var path = result.output
        if path.hasSuffix("\n") { path.removeLast() } // osascript's record terminator, not part of the path
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }
    #endif

    private func preferences() {
        var selection = 0
        while !terminal.ended {
            guard let selected = terminal.menu("Settings", subtitle: [settingsNote.isEmpty ? "Saved defaults for the next activity." : settingsNote],
                items: [DashboardItem("Voice", settings.voice ?? "System default"),
                        DashboardItem("Trackpad", settings.external ? "External Magic Trackpad" : "Built-in / available"),
                        DashboardItem("Strength", "\(Int((settings.strength * 100).rounded()))%"),
                        DashboardItem("Loop playback", settings.loop ? "On" : "Off"),
                        DashboardItem("Theme", settings.dark ? "Dark" : "Light"),
                        DashboardItem("Trackpad diagnostics", "device report and sound test"),
                        DashboardItem("Reset settings", "restore the original defaults")], selection: &selection) else { return }
            switch selected {
            case 0: voices()
            case 1:
                var selected = settings.external ? 1 : 0
                if let choice = terminal.menu("Trackpad", subtitle: ["Select the output for the next activity."],
                    items: [DashboardItem("Built-in / available trackpad"), DashboardItem("External Magic Trackpad")], selection: &selected) {
                    settings.external = choice == 1; saveSettings()
                }
            case 2:
                if let value = terminal.strength(settings.strength) { settings.strength = value; saveSettings() }
            case 3:
                settings.loop.toggle(); saveSettings()
            case 4:
                var selected = settings.dark ? 0 : 1
                if let choice = terminal.menu("Theme", items: [DashboardItem("Dark", "light text on black"),
                    DashboardItem("Light", "dark text on warm white")], selection: &selected) {
                    settings.dark = choice == 0; terminal.dark = settings.dark; saveSettings()
                }
            case 5: diagnostics()
            default:
                var confirmation = 0
                if terminal.menu("Reset settings?", subtitle: ["System voice · available trackpad · 100% strength", "Loop off · dark theme"],
                    items: [DashboardItem("Keep settings"), DashboardItem("Reset settings")], selection: &confirmation) == 1 {
                    settings = DashboardSettings(); terminal.dark = settings.dark; saveSettings()
                }
            }
        }
    }

    private func diagnostics() {
        var selection = 0
        while let choice = terminal.menu("Trackpad diagnostics", subtitle: ["Check the device, then try a steady test tone."],
            items: [DashboardItem("Trackpad report", "show detected devices and actuator status"),
                    DashboardItem("1 kHz sound test", "steady tone; Esc returns"),
                    DashboardItem("Troubleshooting", "when output is quiet or silent")], selection: &selection) {
            switch choice {
            case 0: launch(["--diagnose"], title: "Trackpad report")
            case 1: launch(["--mode", "test"], title: "1 kHz sound test")
            default:
                terminal.notice("Troubleshooting", "Try the 1 kHz sound test at 100% strength.\nPlace the Mac on a table and keep your hands off the trackpad.\nFor an external Magic Trackpad, choose External in Settings.\nThe device report shows what macOS exposes; opening a device does not prove that it can make sound.\nIf the actuator is unavailable, reconnect the trackpad or try another supported Mac.\nThe engine uses a private macOS framework, so support varies with hardware and macOS version.")
            }
        }
    }

    private func voices() {
        #if os(macOS)
        do {
            if voiceList == nil {
                terminal.lines(["TouchSpeaker  /  VOICES", "", "Loading installed macOS voices…", "", "Esc  Cancel"])
                let result = try captureCommand("/usr/bin/say", ["-v", "?"], timeout: 8,
                    cancelled: { self.terminal.importCancelled() })
                guard result.status == 0 else {
                    terminal.notice("Voices", "macOS couldn't list the installed voices. Try again from Settings."); return
                }
                let regex = try NSRegularExpression(pattern: "^(.+?)\\s+([A-Za-z]{2,3}[_-][A-Za-z0-9_-]+)\\s+")
                var names: [(name: String, locale: String)] = []
                for line in result.output.split(separator: "\n").map(String.init) {
                    let range = NSRange(line.startIndex..<line.endIndex, in: line)
                    if let match = regex.firstMatch(in: line, range: range),
                       let nameRange = Range(match.range(at: 1), in: line),
                       let localeRange = Range(match.range(at: 2), in: line) {
                        let name = String(line[nameRange]).trimmingCharacters(in: .whitespaces)
                        if !names.contains(where: { $0.name == name }) { names.append((name, String(line[localeRange]))) }
                    }
                }
                voiceList = names.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
            let names = voiceList ?? []
            var selected = settings.voice.flatMap { name in names.firstIndex(where: { $0.name == name }) }.map { $0 + 1 } ?? 0
            if let choice = terminal.menu("Voice", subtitle: ["\(names.count) installed voices · search a name or language"],
                items: [DashboardItem("System default", "use the voice selected in macOS")] +
                    names.map { DashboardItem($0.name, $0.locale) }, selection: &selected, searchable: true, pinned: 1) {
                settings.voice = choice == 0 ? nil : names[choice - 1].name; saveSettings()
            }
        } catch SongError.cancelled {
            return
        } catch { if !terminal.ended { terminal.notice("Voices", error.localizedDescription) } }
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
                terminal.notice("Controls", "Menus: arrows or j/k, Enter, or number keys 1–9.\nPage Up/Down scrolls long menus.\nBack: b, Esc or q. At home, q exits.\nSongs and voices: / searches; Ctrl-U clears.\nTyping: arrows move the cursor; Enter confirms; Esc cancels.\nPlaying: Space pauses, r restarts, l toggles loop.\nCustom songs: left/right seeks five seconds.\nFinished: r or Space replays; Enter returns.\nPlaying: b, q, Esc or Ctrl-C returns.\nPlayer adjustments last for that activity. Change Settings to save defaults.\nThe original show keeps its original controls.")
            case 1:
                terminal.notice("Custom songs", "Open Custom songs and press i to import.\nChoose an MP3 or paste/drag its path.\nAn independent copy is kept in your song library.\nThe first import prepares the track for faster replay.\nEnter plays a selected song immediately.\nPress / to search; d asks before removing a song.\nRemoval keeps your original file.\nSpace pauses; left/right seeks five seconds.\nMusic becomes a mix of pitch, rhythm and texture that the trackpad can reproduce.\nIt will sound different from a normal speaker.")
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
                  initialStrength: Float, initialLoop: Bool = false, initialDark: Bool = true,
                  explicitOptions: Set<String> = [], supportRoot: URL? = nil) -> Int32 {
    dashboardPendingSignal = 0
    dashboardShouldExit = false
    let oldInt = signal(SIGINT) { signal in dashboardPendingSignal = signal }
    let oldTerm = signal(SIGTERM) { signal in dashboardPendingSignal = signal; dashboardShouldExit = true }
    let oldHup = signal(SIGHUP) { signal in dashboardPendingSignal = signal; dashboardShouldExit = true }
    defer {
        _ = signal(SIGINT, oldInt); _ = signal(SIGTERM, oldTerm); _ = signal(SIGHUP, oldHup)
    }
    return Dashboard(plain: plain, initialVoice: initialVoice, initialExternal: initialExternal,
                     initialStrength: initialStrength, initialLoop: initialLoop, initialDark: initialDark,
                     explicitOptions: explicitOptions, supportRoot: supportRoot).run()
}
