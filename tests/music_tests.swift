import Foundation

@main
struct MusicTests {
    static var checks = 0

    static func check(_ value: Bool, _ message: String) {
        checks += 1
        if !value { fatalError("FAILED: " + message) }
    }

    static func expectFailure(_ message: String, _ body: () throws -> Void) {
        var failed = false
        do { try body() } catch { failed = true }
        check(failed, message)
    }

    static func signal(_ frequencies: [Double], seconds: Double = 0.3) -> [Float] {
        (0..<Int(musicSampleRate * seconds)).map { i in
            Float(frequencies.reduce(0) { total, frequency in
                total + 0.6 / Double(frequencies.count) * sin(2 * .pi * frequency * Double(i) / musicSampleRate)
            })
        }
    }

    static func main() throws {
        let silence = try analyseMusicSamples([Float](repeating: 0, count: 16000))
        check(silence.count == 50, "one second produces 50 frames")
        check(silence.allSatisfy { $0.level == 0 && $0.tones.isEmpty }, "silence remains silent")

        let tone = try analyseMusicSamples(signal([1000]))
        check(tone.count == 15, "duration preserved for a short tone")
        check(tone[3].tones.contains { abs($0.hz - 1000) < 2 }, "1 kHz tone detected")
        let offBin = try analyseMusicSamples(signal([443.5]))
        check(offBin[3].tones.contains { abs($0.hz - 443.5) < 3 }, "off-bin pitch interpolation")
        for frequency in [100.0, 4000.0] {
            let edge = try analyseMusicSamples(signal([frequency]))
            check(edge[3].tones.contains { abs($0.hz - frequency) < 3 }, "motor-band edge \(frequency) retained")
        }

        let chord = try analyseMusicSamples(signal([440, 880, 1760]))
        for frequency in [440.0, 880.0, 1760.0] {
            check(chord[5].tones.contains { abs($0.hz - frequency) < 4 }, "chord component \(frequency) retained")
        }
        for frames in [tone, offBin, chord] {
            check(frames.allSatisfy { $0.tones.count <= 3 }, "at most three motor tones")
            check(frames.allSatisfy { $0.level.isFinite && $0.level >= 0 && $0.level <= 0.851 }, "bounded strength")
            check(frames.allSatisfy { $0.tones.allSatisfy { $0.hz.isFinite && $0.hz >= 100 && $0.hz <= 4000 && $0.amp.isFinite && $0.amp > 0 && $0.amp <= 1 } }, "valid motor frequencies and amplitudes")
            check(frames.allSatisfy { $0.tones.isEmpty || abs($0.tones.reduce(0) { $0 + $1.amp } - 1) < 1e-9 }, "tone amplitudes sum to one")
        }

        let high = try analyseMusicSamples(signal([6000]))
        check(high[3].level == 0 && high[3].tones.isEmpty, "out-of-band signal is silent")
        let invalid = try analyseMusicSamples([Float](repeating: .nan, count: 640))
        check(invalid.allSatisfy { $0.level == 0 }, "nonfinite samples cannot drive motor")
        let partial = try analyseMusicSamples([Float](repeating: 0, count: 641))
        check(partial.count == 3, "last partial frame retained")

        var cancellationCalls = 0
        expectFailure("analysis responds to cancellation") {
            _ = try analyseMusicSamples(signal([440], seconds: 3), cancelled: {
                cancellationCalls += 1
                return cancellationCalls > 2
            })
        }
        check(cancellationCalls == 3, "analysis cancellation checked during work")
        expectFailure("empty files rejected") { _ = try analyseMusicSamples([]) }
        expectFailure("overlong files rejected") {
            _ = try analyseMusicSamples([Float](repeating: 0, count: Int((maximumSongDuration + 1) * musicSampleRate)))
        }
        var lastProgress = -1.0
        _ = try analyseMusicSamples(signal([1000]), progress: { value in
            check(value >= lastProgress && value <= 1, "analysis progress monotonic")
            lastProgress = value
        })
        check(lastProgress == 1, "analysis progress completes")

        try pathAndLibraryTests()
        #if os(macOS)
        try nativeDecodeTests()
        #endif
        print("Passed \(checks) music, path and library checks.")
    }

    static func pathAndLibraryTests() throws {
        check(try songURL(fromInput: "/tmp/My\\ Song.mp3").path == "/tmp/My Song.mp3", "Finder escaped spaces")
        check(try songURL(fromInput: "'/tmp/My Song.mp3'").path == "/tmp/My Song.mp3", "single quoted path")
        check(try songURL(fromInput: "\"/tmp/My Song.mp3\"").path == "/tmp/My Song.mp3", "double quoted path")
        check(try songURL(fromInput: "file:///tmp/My%20Song.mp3").path == "/tmp/My Song.mp3", "local file URL")
        check(try songURL(fromInput: "~/Music/song.mp3").path == NSHomeDirectory() + "/Music/song.mp3", "home folder expansion")
        check(try songURL(fromInput: "/tmp/\"\u{24}(not-executed)\".mp3").path == "/tmp/\u{24}(not-executed).mp3", "shell syntax remains inert")
        expectFailure("web URLs rejected") { _ = try songURL(fromInput: "https://example.com/song.mp3") }
        expectFailure("remote file URLs rejected") { _ = try songURL(fromInput: "file://remote/song.mp3") }
        expectFailure("unclosed quote rejected") { _ = try songURL(fromInput: "'/tmp/abc.mp3") }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nospeaker-tests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try SongLibrary(root: root)
        check(try library.entries().isEmpty, "new library is empty")
        let id = UUID().uuidString.lowercased()
        let song = SongEntry(id: id, title: "Test", filename: id + ".mp3", duration: 1)
        try Data("test".utf8).write(to: library.fileURL(for: song))
        try JSONEncoder().encode([song]).write(to: root.appendingPathComponent("songs.json"))
        check(try library.entries().first?.id == id, "library survives reopen")
        check(try SongLibrary(root: root).entries().count == 1, "persistent library metadata")
        try library.remove(song)
        check(try library.entries().isEmpty, "remove updates index")
        check(!FileManager.default.fileExists(atPath: library.fileURL(for: song).path), "remove deletes imported copy")
        let unsafe = SongEntry(id: id, title: "Bad", filename: "../../outside.mp3", duration: 1)
        try JSONEncoder().encode([unsafe]).write(to: root.appendingPathComponent("songs.json"))
        expectFailure("invalid index cannot escape Songs folder") { _ = try library.entries() }
        try Data("invalid json".utf8).write(to: root.appendingPathComponent("songs.json"))
        expectFailure("corrupt index not silently reset") { _ = try SongLibrary(root: root) }
    }

    #if os(macOS)
    static func nativeDecodeTests() throws {
        // A tiny synthesized PCM wave provides a real decode/import/remove test
        // without copyrighted music or a dependency on an external encoder.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nospeaker-decode-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Synthetic tone.wav")
        let samples = signal([440, 880], seconds: 0.25)
        var wav = Data()
        func text(_ value: String) { wav.append(contentsOf: value.utf8) }
        func u16(_ value: UInt16) { var le = value.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var le = value.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }
        text("RIFF"); u32(UInt32(36 + samples.count * 2)); text("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(16000); u32(32000); u16(2); u16(16); text("data"); u32(UInt32(samples.count * 2))
        for sample in samples { u16(UInt16(bitPattern: Int16(sample * 32767))) }
        try wav.write(to: source)
        let library = try SongLibrary(root: root.appendingPathComponent("Library"))
        let song = try library.importFile(source)
        check(abs(song.duration - 0.25) < 0.03, "native decoder duration")
        check(song.title == "Synthetic tone", "original song title preserved")
        check(FileManager.default.fileExists(atPath: source.path), "import leaves original file intact")
        let frames = try analyseMusicFile(library.fileURL(for: song))
        check(frames.contains { $0.tones.contains { abs($0.hz - 440) < 5 } }, "decoded WAV feeds actual music analyser")
        let song2 = try library.importFile(source)
        check(song.id != song2.id, "duplicate names remain separate songs")
        try library.remove(song)
        check(try library.entries().count == 1, "removing one duplicate preserves the other")
        expectFailure("native import cancels cleanly") {
            _ = try library.importFile(source, cancelled: { true })
        }
        check(try library.entries().count == 1, "cancel leaves library unchanged")
        let bad = root.appendingPathComponent("broken.mp3")
        try Data("not an mp3".utf8).write(to: bad)
        expectFailure("invalid MP3 does not enter library") { _ = try library.importFile(bad) }
        check(try library.entries().count == 1, "failed import leaves library unchanged")

        if let fixture = ProcessInfo.processInfo.environment["TEST_MP3_FIXTURE"] {
            let mp3 = try library.importFile(URL(fileURLWithPath: fixture))
            let mp3Frames = try analyseMusicFile(library.fileURL(for: mp3))
            check(mp3Frames.contains { $0.level > 0 }, "MP3 fixture decodes to motor tones")
        }
    }
    #endif
}
