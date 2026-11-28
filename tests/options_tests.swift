import Foundation

@main
struct OptionsTests {
    static var count = 0
    static func check(_ result: Bool, _ label: String) {
        count += 1
        if !result { fatalError("FAILED: " + label) }
    }
    static func reject(_ args: [String]) {
        var rejected = false
        do { _ = try CommandOptions.parse(args) } catch { rejected = true }
        check(rejected, "reject invalid input: \(args)")
    }
    static func main() throws {
        check(try CommandOptions.parse([]).dashboard, "default opens dashboard")
        check(try CommandOptions.parse([]).strength == 1, "new default matches original motor strength")
        check(try CommandOptions.parse(["--plain"]).dashboard, "plain still opens dashboard")
        check(try CommandOptions.parse(["--show"]).mode == "show", "original show explicit")
        check(try CommandOptions.parse(["--sweep"]).mode == "sweep", "legacy sweep retained")
        let speech = try CommandOptions.parse(["--mode", "speech", "--text", "Hello, Grüße 👋"])
        check(speech.text == "Hello, Grüße 👋", "unicode speech intact")
        check(try CommandOptions.parse(["--text", "--literal words"]).text == "--literal words", "speech text never parsed as options")
        check(try CommandOptions.parse(["--", "-literal"]).text == "-literal", "double dash stops options")
        check(try CommandOptions.parse(["hello", "there"]).text == "hello there", "legacy positional speech")
        let file = try CommandOptions.parse(["--file", "/a folder/song's name.mp3", "--dashboard-child"])
        check(file.file == "/a folder/song's name.mp3" && file.mode == nil, "file path survives argument parsing")
        check(file.dashboardChild && !file.dashboard, "child cannot recursively launch dashboard")
        for mode in CommandOptions.modes.subtracting(["speech"]) {
            check(try CommandOptions.parse(["--mode", mode]).mode == mode, "activity \(mode) can be selected directly")
        }
        let settings = try CommandOptions.parse(["--external", "--voice", "Eddy (German)", "--strength", "0.25"])
        check(settings.external && settings.voice == "Eddy (German)" && settings.strength == 0.25, "settings passed intact")
        check(settings.explicitOptions == ["--external", "--voice", "--strength"], "explicit defaults can override saved settings")
        let looping = try CommandOptions.parse(["--file", "song.mp3", "--loop", "--light"])
        check(looping.loop && !looping.dark, "loop and theme flags")
        check(looping.explicitOptions == ["--loop", "--light"], "loop and theme override persisted defaults")
        let diagnostics = try CommandOptions.parse(["--diagnose", "--external", "--dashboard-child"])
        check(diagnostics.diagnose && !diagnostics.dashboard && diagnostics.external, "diagnostics need no activity or dashboard recursion")
        reject(["--diagnose", "--file", "song.mp3"])
        reject(["--diagnose", "--dashboard"])
        reject(["--diagnose", "--loop"])
        reject(["--show", "--loop"])
        reject(["--mode", "unknown"])
        reject(["--mode", "speech"])
        reject(["--text", " "])
        reject(["--text"])
        reject(["--strength", "nan"])
        reject(["--strength", "inf"])
        reject(["--strength", "1.1"])
        reject(["--strength", "-0.1"])
        reject(["--file", "/a.mp3", "--mode", "melody"])
        reject(["--dashboard", "--show"])
        reject(["--dashboard-child"])
        reject(["--show", "--sweep"])
        reject(["--mode", "melody", "--text", "hello"])
        reject(["--unknown"])
        check(try CommandOptions.parse(["--help"]).help, "help needs no hardware")
        check(try CommandOptions.parse(["--version"]).version, "version needs no hardware")
        print("Options: \(count) checks passed.")
    }
}
