import Foundation

// The production drawing functions run unchanged against these boundary stubs.
var rendererTestTime = 10.0
var rendererTestSize = (w: 80, h: 24)
var rendererTestOutput = ""
var motorBuiltIn = true
func now() -> Double { rendererTestTime }
#if !canImport(Darwin)
func mach_absolute_time() -> UInt64 { UInt64(rendererTestTime * 1_000_000_000) }
#endif
func terminalSize() -> (w: Int, h: Int) { rendererTestSize }
func out(_ text: String) { rendererTestOutput += text }

@main
struct RendererTests {
    static var checks = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func draw(_ renderer: ActivityRenderer) -> String {
        rendererTestOutput = ""
        renderer.draw()
        return rendererTestOutput
    }

    static func checkCursorBounds(_ output: String) {
        let expression = try! NSRegularExpression(pattern: "\u{1b}\\[([0-9]+);([0-9]+)H")
        let string = output as NSString
        let matches = expression.matches(in: output, range: NSRange(location: 0, length: string.length))
        check(!matches.isEmpty, "a rendered frame should position the cursor")
        for match in matches {
            let row = Int(string.substring(with: match.range(at: 1)))!
            let column = Int(string.substring(with: match.range(at: 2)))!
            precondition((1...rendererTestSize.h).contains(row), "cursor row escaped the terminal")
            precondition((1...rendererTestSize.w).contains(column), "cursor column escaped the terminal")
        }
        checks += 1
    }

    static func main() {
        dashboardChild = true
        applyTheme(light: false)
        playbackControls.update {
            $0.running = true; $0.title = "Heartbeat"; $0.mode = "heartbeat"
            $0.detail = "Trackpad output"; $0.startedAt = 8; $0.duration = 2.28
            $0.canPause = true
        }
        live { $0.scene = .heart }
        let renderer = ActivityRenderer()
        var frame = draw(renderer)
        check(frame.contains("TOUCHSPEAKER"), "80×24 player heading was not rendered")
        check(frame.contains("Heartbeat"), "activity title was not rendered")
        check(frame.contains("Space pause"), "player controls were not rendered")
        check(frame.contains("returns to the dashboard"), "back behavior was not shown")
        checkCursorBounds(frame)
        check(draw(renderer).isEmpty, "an unchanged 80×24 frame emitted a redraw")
        print("PASS: 80×24 player and unchanged-frame differential rendering")

        // Use the real scene functions, including their captions and live data.
        let scenes: [(Scene, String, String)] = [
            (.heart, "heartbeat", "waking up the motor"),
            (.sweep, "sweep", "1k"),
            (.talk, "speech", "SPEAKING"),
            (.sing, "melody", "scoops"),
            (.beat, "beat", "SNARE"),
            (.rap, "rap", "SNA"),
            (.touch, "touch", "PUT A FINGER ON")
        ]
        for (scene, mode, expected) in scenes {
            playbackControls.update { $0.mode = mode }
            live {
                $0.scene = scene; $0.hz = 1000; $0.level = 0.6; $0.lastPlay = 10
                $0.f0 = 110; $0.f1 = 500; $0.f2 = 1500
                $0.caption = "TouchSpeaker says hello"; $0.captionStart = 9; $0.captionDur = 2
                $0.noteRow = 2; $0.noteName = "G6"; $0.step = 3
                $0.kick = 10; $0.snare = 10; $0.hat = 10
                $0.touchWaitUntil = 0
            }
            // A new renderer produces a complete frame, independent of the
            // previous scene's unchanged text cells.
            frame = draw(ActivityRenderer())
            check(frame.contains(expected), "missing \(mode) scene content")
            checkCursorBounds(frame)
        }
        playbackControls.update {
            $0.mode = "music"; $0.title = "Custom song"; $0.canSeek = true
            $0.tones = [(1000, 0.7), (1600, 0.3)]; $0.carrierHz = 110
        }
        frame = draw(ActivityRenderer())
        check(frame.contains("LIVE TONES"), "song spectrum was not rendered")
        check(frame.contains("Bass pulse 110 Hz"), "song carrier was not rendered")
        check(frame.contains("seek 5 seconds"), "song seeking controls were not rendered")
        print("PASS: original scene panels and custom-song feedback type-check and render")

        let canvas = Canvas()
        canvas.text(2, 2, "A界e\u{301}🙂Z", inkC)
        check(canvas.cells[2 * 80 + 2].ch == "A", "ASCII position changed")
        check(canvas.cells[2 * 80 + 3].ch == "界", "wide character position changed")
        check(canvas.cells[2 * 80 + 4].continuation, "wide character has no continuation cell")
        check(canvas.cells[2 * 80 + 5].ch == "e\u{301}", "combining character consumed extra columns")
        check(canvas.cells[2 * 80 + 6].ch == "🙂" && canvas.cells[2 * 80 + 7].continuation,
              "emoji did not occupy two cells")
        check(canvas.cells[2 * 80 + 8].ch == "Z", "text following wide characters drifted")
        check(playbackClip("A界🙂Z", width: 5) == "A界🙂", "wide-character clipping split or exceeded the limit")
        canvas.text(79, 4, "界", inkC)
        check(canvas.cells[4 * 80 + 79].ch == " ", "wide glyph was drawn across the right edge")
        _ = canvas.changes(originX: 0, originY: 0)
        check(canvas.changes(originX: 0, originY: 0).isEmpty, "unchanged wide cells emitted output")
        canvas.clear()
        canvas.text(2, 2, "AX", inkC)
        check(!canvas.cells[2 * 80 + 4].continuation, "wide continuation survived clear")
        check(!canvas.changes(originX: 0, originY: 0).isEmpty, "replacing a wide glyph did not update output")
        print("PASS: wide characters, combining marks, emoji, clipping and cell replacement")

        rendererTestSize = (50, 12)
        playbackControls.update { $0.title = String(repeating: "界🙂", count: 40); $0.detail = "Custom song" }
        frame = draw(renderer)
        check(frame.contains("TouchSpeaker / PLAYING"), "compact player heading was not rendered")
        check(frame.contains("Space pause"), "compact playback controls disappeared")
        check(frame.contains("B / Esc back"), "compact back controls disappeared")
        check(frame.contains(String(repeating: "界🙂", count: 12)), "compact title was clipped too early")
        check(!frame.contains(String(repeating: "界🙂", count: 13)), "compact title exceeded its column budget")
        checkCursorBounds(frame)
        check(draw(renderer).isEmpty, "an unchanged compact frame emitted a redraw")
        rendererTestSize = (80, 24)
        frame = draw(renderer)
        check(frame.contains("TOUCHSPEAKER"), "expanding after compact mode did not repaint the canvas")
        checkCursorBounds(frame)
        print("PASS: compact resize preserves controls and Unicode titles; expanding repaints")

        playbackControls.update {
            $0.mode = "touch"; $0.title = "Touch instrument"; $0.duration = 0
            $0.canSeek = false; $0.detail = "Slide left/right for pitch"
        }
        live {
            $0.scene = .touch; $0.touchSeen = false; $0.touchDown = false
            $0.touchWaitUntil = 0; $0.touchEnds = Double.greatestFiniteMagnitude
        }
        frame = draw(ActivityRenderer())
        check(frame.contains("ready whenever you are"), "unlimited touch showed a waiting countdown")
        live { $0.touchSeen = true; $0.touchDown = true; $0.noteName = "C6" }
        frame = draw(ActivityRenderer())
        check(frame.contains("no time limit"), "unlimited touch did not show its duration correctly")
        check(frame.range(of: "[0-9]{18,}", options: .regularExpression) == nil,
              "unlimited touch rendered a huge numeric countdown")
        checkCursorBounds(frame)
        print("PASS: unlimited touch waiting/playing labels remain bounded")
        print("\(checks) production-renderer checks passed.")
    }
}
