import Foundation

struct CommandOptions {
    static let appVersion = "0.2.0"
    static let modes: Set<String> = ["heartbeat", "sweep", "melody", "beat", "rap", "touch", "speech", "test", "show"]
    var mode: String?
    var file: String?
    var text: String?
    var voice: String?
    var external = false
    var plain = false
    var dark = true
    var strength: Float = 1
    var loop = false
    var diagnose = false
    var dashboard = false
    var dashboardChild = false
    var help = false
    var version = false
    var explicitOptions: Set<String> = []

    struct Invalid: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func parse(_ arguments: [String]) throws -> CommandOptions {
        var result = CommandOptions()
        var words: [String] = []
        var index = 0
        var positionalOnly = false
        var chosenMode = false
        func missing(_ flag: String) -> Invalid { Invalid(message: "\(flag) needs a value. See --help for examples.") }
        func select(_ mode: String) throws {
            guard !chosenMode else { throw Invalid(message: "Choose one activity at a time.") }
            chosenMode = true
            result.mode = mode
        }
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if positionalOnly { words.append(argument); continue }
            func value() throws -> String {
                guard index < arguments.count else { throw missing(argument) }
                let value = arguments[index]
                index += 1
                return value
            }
            switch argument {
            case "--": positionalOnly = true
            case "--help", "-h": result.help = true
            case "--version": result.version = true
            case "--dashboard": result.dashboard = true
            case "--dashboard-child": result.dashboardChild = true
            case "--plain": result.plain = true
            case "--dark": result.dark = true; result.explicitOptions.insert(argument)
            case "--light": result.dark = false; result.explicitOptions.insert(argument)
            case "--loop": result.loop = true; result.explicitOptions.insert(argument)
            case "--diagnose": result.diagnose = true
            case "--external": result.external = true; result.explicitOptions.insert(argument)
            case "--voice":
                result.voice = try value()
                guard !(result.voice ?? "").isEmpty else { throw missing(argument) }
                result.explicitOptions.insert(argument)
            case "--strength":
                let raw = try value()
                guard let strength = Float(raw), strength.isFinite, (0...1).contains(strength) else {
                    throw Invalid(message: "--strength must be a number from 0 to 1, such as 0.7.")
                }
                result.strength = strength
                result.explicitOptions.insert(argument)
            case "--mode":
                let mode = try value().lowercased()
                guard modes.contains(mode) else { throw Invalid(message: "Unknown activity '\(mode)'. See --help for the activity list.") }
                try select(mode)
            case "--show": try select("show")
            case "--sweep": try select("sweep")
            case "--file":
                guard result.file == nil else { throw Invalid(message: "Choose one audio file at a time.") }
                result.file = try value()
            case "--text":
                guard result.text == nil else { throw Invalid(message: "Supply --text only once.") }
                result.text = try value()
            default:
                guard !argument.hasPrefix("-") else { throw Invalid(message: "Unknown option '\(argument)'. See --help for the options.") }
                words.append(argument)
            }
        }
        if result.help || result.version { return result }
        if !words.isEmpty {
            guard result.text == nil else { throw Invalid(message: "Use either --text or quoted words for speech.") }
            result.text = words.joined(separator: " ")
        }
        if let text = result.text {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Invalid(message: "Type some text for the trackpad to say.") }
            guard text.count <= 2000 else { throw Invalid(message: "Please keep speech to 2,000 characters or fewer per line.") }
            if result.mode == nil { result.mode = "speech" }
            guard result.mode == "speech" else { throw Invalid(message: "Text is used with --mode speech.") }
        }
        if result.mode == "speech" && result.text == nil { throw Invalid(message: "Speech needs --text \"hello\" or a quoted line.") }
        if result.file != nil && result.mode != nil { throw Invalid(message: "Use --file or --mode for one activity at a time.") }
        if result.diagnose && (result.mode != nil || result.file != nil || result.dashboard || result.loop) {
            throw Invalid(message: "Use --diagnose by itself, optionally with --external.")
        }
        if result.loop && result.mode == "show" { throw Invalid(message: "Loop is available for individual activities. Choose --mode or --file.") }
        if result.dashboard && (result.mode != nil || result.file != nil) { throw Invalid(message: "Choose --dashboard by itself, or select an activity.") }
        if result.dashboardChild && result.mode == nil && result.file == nil && !result.diagnose { throw Invalid(message: "A dashboard activity needs a mode or an audio file.") }
        if result.mode == nil && result.file == nil && !result.diagnose { result.dashboard = true }
        return result
    }
}

let dashboardHelp = """
TouchSpeaker · interactive terminal dashboard
Based on Cody Collier's open-source trackpad synthesizer (a90.com).

  ./touchspeaker                           Open the dashboard
  ./touchspeaker --plain                   Numbered text dashboard
  ./touchspeaker "hello there"              Say a line, then finish
  ./touchspeaker --file "/path/song.mp3"     Play a custom song through the trackpad
  ./touchspeaker --mode melody              Try one built-in activity
  ./touchspeaker --mode test                Play a short 1 kHz output test
  ./touchspeaker --diagnose                 Show trackpad and driver diagnostics
  ./touchspeaker --show                     Run the original presentation

Activities: heartbeat, sweep, melody, beat, rap, touch, speech, test, show

  --text "any words"      Text for --mode speech
  --voice Daniel          Any installed macOS voice (say -v '?')
  --external              Use an external Magic Trackpad
  --strength 0.7          Motor strength from 0 to 1 (default 1)
  --loop                  Repeat an activity or song until stopped
  --plain                 Plain terminal output
  --light / --dark        Player theme
  --help                  Show these options
  --version               Show the installed version

Dashboard: arrows or j/k + Enter, or numbers. B / Escape goes back.
Playback: B / Q / Escape / Ctrl-C stops and returns. + / - adjusts strength.
Playback: Space pauses/resumes; R restarts; L toggles loop.
Custom songs: left/right arrows seek five seconds; Home restarts.
When finished: R replays, Enter returns to the dashboard.

Import an MP3 in Custom songs using the file picker or a pasted/dropped path.
Songs stay on this Mac. MP3, M4A, WAV, AIFF and AAC are accepted.
Sound is a simplified haptic rendition, with no regular speaker playback.
The touch instrument stays open until you go back.
"""
