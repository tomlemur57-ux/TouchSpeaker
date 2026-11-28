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
        check(chord[5].tones.count == 2, "polyphonic music uses two motor tones")
        check(chord[5].tones.allSatisfy { tone in [440.0, 880.0, 1760.0].contains { abs(tone.hz - $0) < 4 } }, "chord tones remain actual source components")
        for frames in [tone, offBin, chord] {
            check(frames.allSatisfy { $0.tones.count <= 2 }, "at most two motor tones")
            check(frames.allSatisfy { $0.level.isFinite && $0.level >= 0 && $0.level <= 1 }, "bounded strength")
            check(frames.allSatisfy { $0.tones.allSatisfy { $0.hz.isFinite && $0.hz >= 100 && $0.hz <= 4000 && $0.amp.isFinite && $0.amp > 0 && $0.amp <= 1 } }, "valid motor frequencies and amplitudes")
            check(frames.allSatisfy { $0.tones.isEmpty || abs($0.tones.reduce(0) { $0 + $1.amp } - 1) < 1e-9 }, "tone amplitudes sum to one")
            check(frames.allSatisfy { $0.carrierHz.isFinite && ($0.carrierHz == 0 || (60...250).contains($0.carrierHz)) }, "bounded bass carrier")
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

        try dynamicsAndTrackingTests()
        try fingerprintTests()
        try cacheTests()
        try pathAndLibraryTests()
        #if os(macOS)
        try nativeDecodeTests()
        #endif
        print("Passed \(checks) music, path and library checks.")
    }

    static func dynamicsAndTrackingTests() throws {
        let empty = [Float](repeating: 0, count: 1920)
        let gated = try analyseMusicSamples(empty + signal([1000], seconds: 0.12) + empty)
        check(gated[0..<6].allSatisfy { $0.level == 0 }, "spectral window cannot start a note before the source")
        check(gated[6..<12].allSatisfy { $0.level > 0.9 }, "note attacks retain full strength")
        check(gated[12..<18].allSatisfy { $0.level == 0 }, "spectral window cannot ring into silence")

        let transient = try analyseMusicSamples([Float](repeating: 0, count: 640) + signal([1000], seconds: musicHop) + [Float](repeating: 0, count: 640))
        check(transient.enumerated().filter { $0.element.level > 0 }.map(\.offset) == [2], "short attacks remain in their original time slice")
        let quiet = try analyseMusicSamples(signal([1000]).map { $0 * 0.003 })
        check(quiet.allSatisfy { $0.level < 0.15 }, "very quiet recordings are not normalized to full output")
        let dynamic = try analyseMusicSamples(signal([1000], seconds: 0.2) + signal([1000], seconds: 0.2).map { $0 * 0.1 })
        check(dynamic[4].level > 0.99 && dynamic[14].level < 0.2 && dynamic[14].level > 0.1, "quiet passages retain their dynamic contrast")
        let dc = try analyseMusicSamples([Float](repeating: 0.7, count: 1600))
        check(dc.allSatisfy { $0.level == 0 }, "DC offset cannot drive the motor")

        let bass = try analyseMusicSamples(signal([82.41]))
        check(abs(bass[5].carrierHz - 82.41) < 2, "sub-100 Hz bass controls its own retrigger period")
        check(bass[5].tones.contains { abs($0.hz - 164.82) < 4 }, "sub-bass tone is represented inside the motor band")
        let mixedBass = try analyseMusicSamples(signal([110, 880]))
        check(abs(mixedBass[5].carrierHz - 110) < 3, "bass carrier survives a simultaneous upper tone")
        let high = try analyseMusicSamples(signal([1000]))
        check(high.allSatisfy { $0.carrierHz == 0 }, "upper tone does not invent an unrelated bass pitch")

        let transition = try analyseMusicSamples(signal([440], seconds: 0.2) + signal([880], seconds: 0.2))
        check(transition[4].tones.contains { abs($0.hz - 440) < 4 } && transition[16].tones.contains { abs($0.hz - 880) < 4 }, "tracking follows genuine note changes")
        let competing: [Float] = (0..<16000).map { index in
            let t = Double(index) / musicSampleRate
            let change = index / 320 % 2 == 0 ? 0.003 : -0.003
            return Float(0.35 * sin(2 * .pi * 440 * t) + (0.2 + change) * sin(2 * .pi * 880 * t) + (0.2 - change) * sin(2 * .pi * 1760 * t))
        }
        let stable = try analyseMusicSamples(competing)
        let secondNotes = stable[5..<45].map { frame in frame.tones.first { $0.hz > 600 }!.hz }
        let switches = zip(secondNotes, secondNotes.dropFirst()).filter { abs($0 - $1) > 100 }.count
        check(switches == 0, "small competing-peak changes do not flicker between notes")
    }

    static func fingerprintTests() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("nospeaker-fingerprint-tests-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let source = root.appendingPathComponent("reused-url.mp3")
        try Data("old".utf8).write(to: source)
        let oldValues = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        check(oldValues.fileSize == 3, "test warms the original URL's file metadata")
        let replacement = Data("a different size after editing".utf8)
        try replacement.write(to: source)
        let updated = try MusicAnalysisCache.fingerprint(source)
        check(updated.byteCount == replacement.count, "fingerprinting ignores stale metadata on a reused URL")
        check(try MusicAnalysisCache.fingerprint(URL(fileURLWithPath: source.path)) == updated, "fresh and prewarmed URLs fingerprint the same file")

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        for replaceFile in [false, true] {
            let target = root.appendingPathComponent(replaceFile ? "replaced.mp3" : "modified.mp3")
            try Data(repeating: 1, count: 1_048_576).write(to: target)
            try manager.setAttributes([.modificationDate: fixedDate], ofItemAtPath: target.path)
            var calls = 0, mutationError: Error?, rejectedChange = false
            do {
                _ = try MusicAnalysisCache.fingerprint(target, cancelled: {
                    calls += 1
                    if calls == 3 {
                        do {
                            if replaceFile {
                                try Data(repeating: 2, count: 1_048_576).write(to: target, options: .atomic)
                                // Size and mtime match; file identity must catch
                                // a pathname replaced while the old fd is open.
                                try manager.setAttributes([.modificationDate: fixedDate], ofItemAtPath: target.path)
                            } else {
                                let output = try FileHandle(forWritingTo: target)
                                defer { try? output.close() }
                                try output.write(contentsOf: Data(repeating: 2, count: 262_144))
                                try output.synchronize()
                                try manager.setAttributes([.modificationDate: fixedDate.addingTimeInterval(1)], ofItemAtPath: target.path)
                            }
                        } catch { mutationError = error }
                    }
                    return false
                })
            } catch SongError.message(let message) { rejectedChange = message.contains("changed while") }
            if let mutationError { throw mutationError }
            check(rejectedChange, replaceFile ? "same-size pathname replacement during hashing is rejected" : "in-place modification during hashing is rejected")
        }
    }

    static func cacheTests() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("nospeaker-cache-tests-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let source = root.appendingPathComponent("tone.mp3")
        try Data("sample source".utf8).write(to: source)
        let cache = MusicAnalysisCache(directory: root.appendingPathComponent("Analysis"))
        let frames = try analyseMusicSamples(signal([110, 880]))
        let fingerprint = try MusicAnalysisCache.fingerprint(source)
        check(try cache.load(for: source, fingerprint: fingerprint) == nil, "new source has no cached analysis")
        try cache.store(frames, for: source, fingerprint: fingerprint)
        let loaded = try cache.load(for: source, fingerprint: fingerprint)!
        check(loaded.count == frames.count && zip(loaded, frames).allSatisfy { a, b in
            a.level == b.level && a.carrierHz == b.carrierHz && a.tones.count == b.tones.count &&
                zip(a.tones, b.tones).allSatisfy { $0.hz == $1.hz && $0.amp == $1.amp }
        }, "cache round trip preserves exact motor frames")
        let hit = try analyseMusicFile(source, cacheDirectory: cache.directory)
        check(hit.count == frames.count, "cache hit bypasses decoding entirely")

        let entryURL = cache.fileURL(for: source)
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: entryURL)) as! [String: Any]
        json["version"] = MusicAnalysisCache.version + 1
        try JSONSerialization.data(withJSONObject: json).write(to: entryURL)
        check(try cache.load(for: source, fingerprint: fingerprint) == nil, "analysis version changes invalidate cache")
        check(!manager.fileExists(atPath: entryURL.path), "invalid entry is removed")
        try cache.store(frames, for: source, fingerprint: fingerprint)
        json = try JSONSerialization.jsonObject(with: Data(contentsOf: entryURL)) as! [String: Any]
        var payload = Data(base64Encoded: json["payload"] as! String)!
        payload[0] ^= 1
        json["payload"] = payload.base64EncodedString()
        try JSONSerialization.data(withJSONObject: json).write(to: entryURL)
        check(try cache.load(for: source, fingerprint: fingerprint) == nil, "payload checksum detects corruption")
        try Data("broken json".utf8).write(to: entryURL)
        check(try cache.load(for: source, fingerprint: fingerprint) == nil, "truncated cache becomes a miss")
        try cache.store(frames, for: source, fingerprint: fingerprint)
        let modificationDate = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        try Data("altered bytes".utf8).write(to: source)
        try manager.setAttributes([.modificationDate: modificationDate], ofItemAtPath: source.path)
        let changed = try MusicAnalysisCache.fingerprint(source)
        check(changed.byteCount == fingerprint.byteCount && changed != fingerprint, "full source checksum detects equal-size changes with the same timestamp")
        check(try cache.load(for: source, fingerprint: changed) == nil, "modified source cannot reuse old frames")
        expectFailure("invalid motor data cannot enter cache") {
            try cache.store([MusicFrame(tones: [(440, 1)], level: .nan)], for: source, fingerprint: changed)
        }

        var calls = 0
        let largeSource = root.appendingPathComponent("large.mp3")
        try Data(repeating: 1, count: 1_048_576).write(to: largeSource)
        expectFailure("source hashing responds to cancellation") {
            _ = try MusicAnalysisCache.fingerprint(largeSource, cancelled: { calls += 1; return calls > 2 })
        }
        check(calls == 3, "hashing checks cancellation between bounded reads")
        try cache.store(frames, for: source, fingerprint: changed)
        calls = 0
        expectFailure("cache serialization responds to cancellation") {
            try cache.store(Array(repeating: frames[4], count: 1024), for: source, fingerprint: changed, cancelled: {
                calls += 1; return calls > 2
            })
        }
        check(try cache.load(for: source, fingerprint: changed)?.count == frames.count, "cancelled cache write preserves previous complete entry")
        calls = 0
        expectFailure("reading a prepared song remains cancellable") {
            _ = try cache.load(for: source, fingerprint: changed, cancelled: { calls += 1; return calls > 2 })
        }
        let longFrames = Array(repeating: frames[4], count: Int(maximumSongDuration / musicHop))
        try cache.store(longFrames, for: largeSource, fingerprint: MusicAnalysisCache.fingerprint(largeSource))
        check(try cache.load(for: largeSource, fingerprint: MusicAnalysisCache.fingerprint(largeSource))?.count == longFrames.count, "a full-length song fits the bounded cache format")

        let bounded = MusicAnalysisCache(directory: root.appendingPathComponent("Bounded"), maximumEntries: 2)
        var sources: [URL] = []
        for index in 0..<3 {
            let item = root.appendingPathComponent("bounded-\(index).mp3")
            try Data([UInt8(index)]).write(to: item)
            sources.append(item)
            try bounded.store(frames, for: item, fingerprint: MusicAnalysisCache.fingerprint(item))
            if index == 0 { try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: bounded.fileURL(for: item).path) }
        }
        check(try manager.contentsOfDirectory(atPath: bounded.directory.path).count == 2, "cache entry count remains bounded")
        check(!manager.fileExists(atPath: bounded.fileURL(for: sources[0]).path), "least recently used entry is evicted")
        let entryBytes = try Data(contentsOf: bounded.fileURL(for: sources[2])).count
        let byteBounded = MusicAnalysisCache(directory: root.appendingPathComponent("ByteBounded"), maximumBytes: entryBytes + 32)
        for item in sources { try byteBounded.store(frames, for: item, fingerprint: MusicAnalysisCache.fingerprint(item)) }
        let files = try manager.contentsOfDirectory(at: byteBounded.directory, includingPropertiesForKeys: [.fileSizeKey])
        let totalBytes = try files.reduce(0) { try $0 + $1.resourceValues(forKeys: [.fileSizeKey]).fileSize! }
        check(totalBytes <= byteBounded.maximumBytes, "cache total bytes remain bounded")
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
        let cache = MusicAnalysisCache(directory: library.analysisCacheDirectory)
        try cache.store(analyseMusicSamples(signal([440])), for: library.fileURL(for: song),
                        fingerprint: MusicAnalysisCache.fingerprint(library.fileURL(for: song)))
        try library.remove(song)
        check(try library.entries().isEmpty, "remove updates index")
        check(!FileManager.default.fileExists(atPath: library.fileURL(for: song).path), "remove deletes imported copy")
        check(!FileManager.default.fileExists(atPath: cache.fileURL(for: library.fileURL(for: song)).path), "removing a song also removes its analysis")
        let unsafe = SongEntry(id: id, title: "Bad", filename: "../../outside.mp3", duration: 1)
        try JSONEncoder().encode([unsafe]).write(to: root.appendingPathComponent("songs.json"))
        expectFailure("invalid index cannot escape Songs folder") { _ = try library.entries() }
        try Data("invalid json".utf8).write(to: root.appendingPathComponent("songs.json"))
        expectFailure("corrupt index not silently reset") { _ = try SongLibrary(root: root) }
        try Data(repeating: 0x20, count: 4 * 1024 * 1024 + 1).write(to: root.appendingPathComponent("songs.json"))
        expectFailure("oversized library index is rejected by a bounded read") { _ = try library.entries() }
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
        var importProgress = -1.0
        let song = try library.importFile(source, progress: { value in
            check(value >= importProgress && value <= 1, "import and analysis progress is monotonic")
            importProgress = value
        })
        check(abs(song.duration - 0.25) < 0.03, "native decoder duration")
        check(song.title == "Synthetic tone", "original song title preserved")
        check(FileManager.default.fileExists(atPath: source.path), "import leaves original file intact")
        let cache = MusicAnalysisCache(directory: library.analysisCacheDirectory)
        let fingerprint = try MusicAnalysisCache.fingerprint(library.fileURL(for: song))
        check(try cache.load(for: library.fileURL(for: song), fingerprint: fingerprint) != nil, "import prepares analysis before the first play")
        let frames = try analyseMusicFile(library.fileURL(for: song), cacheDirectory: library.analysisCacheDirectory)
        check(frames.contains { $0.tones.contains { abs($0.hz - 440) < 5 } }, "decoded WAV feeds actual music analyser")
        try Data("corrupt cache".utf8).write(to: cache.fileURL(for: library.fileURL(for: song)))
        let rebuilt = try analyseMusicFile(library.fileURL(for: song), cacheDirectory: library.analysisCacheDirectory)
        check(rebuilt.count == frames.count && rebuilt.contains { $0.tones.contains { abs($0.hz - 440) < 5 } }, "corrupt cache is rebuilt from the stored audio")
        let song2 = try library.importFile(source)
        check(song.id != song2.id, "duplicate names remain separate songs")
        try library.remove(song)
        check(try library.entries().count == 1, "removing one duplicate preserves the other")
        expectFailure("native import cancels cleanly") {
            _ = try library.importFile(source, cancelled: { true })
        }
        check(try library.entries().count == 1, "cancel leaves library unchanged")
        var cancelAnalysis = false
        expectFailure("cancelling analysis during import leaves no half-imported song") {
            _ = try library.importFile(source, cancelled: { cancelAnalysis }, progress: { if $0 >= 0.35 { cancelAnalysis = true } })
        }
        check(try library.entries().count == 1, "analysis cancellation leaves the index unchanged")
        let staged = try FileManager.default.contentsOfDirectory(atPath: library.fileURL(for: song2).deletingLastPathComponent().path)
        check(staged.allSatisfy { !$0.hasPrefix(".importing-") }, "cancelled imports clean up staged files")
        let bad = root.appendingPathComponent("broken.mp3")
        try Data("not an mp3".utf8).write(to: bad)
        expectFailure("invalid MP3 does not enter library") { _ = try library.importFile(bad) }
        check(try library.entries().count == 1, "failed import leaves library unchanged")

        let uncachedLibrary = try SongLibrary(root: root.appendingPathComponent("Uncached"))
        try Data("cache unavailable".utf8).write(to: uncachedLibrary.analysisCacheDirectory)
        let uncachedSong = try uncachedLibrary.importFile(source)
        check(try uncachedLibrary.entries().first?.id == uncachedSong.id, "unavailable cache does not block a valid import")

        if let fixture = ProcessInfo.processInfo.environment["TEST_MP3_FIXTURE"] {
            let mp3 = try library.importFile(URL(fileURLWithPath: fixture))
            let mp3Frames = try analyseMusicFile(library.fileURL(for: mp3), cacheDirectory: library.analysisCacheDirectory)
            check(mp3Frames.contains { $0.level > 0 }, "MP3 fixture decodes to motor tones")
        }
    }
    #endif
}
