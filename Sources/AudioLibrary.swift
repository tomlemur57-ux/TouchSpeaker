import Foundation
#if os(macOS)
import AVFoundation
import Darwin
#endif

struct SongEntry: Codable, Identifiable {
    let id: String
    let title: String
    let filename: String
    let duration: Double
}

/// Local files only. Import copies a validated original, never a shell command
/// or a remote URL, and leaves the original file untouched.
final class SongLibrary {
    let root: URL
    let analysisCacheDirectory: URL
    private let songsDirectory: URL
    private let indexURL: URL
    private let manager = FileManager.default

    init(root: URL? = nil) throws {
        self.root = root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NoSpeaker", isDirectory: true)
        songsDirectory = self.root.appendingPathComponent("Songs", isDirectory: true)
        analysisCacheDirectory = self.root.appendingPathComponent("Analysis", isDirectory: true)
        indexURL = self.root.appendingPathComponent("songs.json")
        try manager.createDirectory(at: songsDirectory, withIntermediateDirectories: true)
        _ = try entries() // Never silently discard an unreadable library index.
    }

    func entries() throws -> [SongEntry] {
        guard manager.fileExists(atPath: indexURL.path) else { return [] }
        do {
            let file = try FileHandle(forReadingFrom: indexURL)
            defer { try? file.close() }
            guard let data = try file.read(upToCount: 4 * 1024 * 1024 + 1),
                  data.count <= 4 * 1024 * 1024 else { throw SongError.message("The song index is too large.") }
            let songs = try JSONDecoder().decode([SongEntry].self, from: data)
            var identifiers = Set<String>()
            for song in songs {
                guard UUID(uuidString: song.id) != nil,
                      identifiers.insert(song.id).inserted,
                      song.filename == URL(fileURLWithPath: song.filename).lastPathComponent,
                      song.filename.hasPrefix(song.id + "."),
                      song.duration.isFinite, song.duration > 0,
                      song.duration <= maximumSongDuration + 0.1 else {
                    throw SongError.message("The song index contains an invalid entry.")
                }
            }
            return songs
        } catch {
            throw SongError.message("Could not read the song library at \(indexURL.path). \(error.localizedDescription)")
        }
    }

    func fileURL(for song: SongEntry) -> URL {
        // Entries from the index are validated above. lastPathComponent also
        // ensures even caller-created entries cannot escape Songs/.
        songsDirectory.appendingPathComponent(URL(fileURLWithPath: song.filename).lastPathComponent)
    }

    func importFile(_ url: URL,
                    cancelled: () -> Bool = { false },
                    progress: (Double) -> Void = { _ in }) throws -> SongEntry {
        let source = try checkedSongURL(url)
        if cancelled() { throw SongError.cancelled }
        progress(0)
        let id = UUID().uuidString.lowercased()
        let ext = source.pathExtension.lowercased()
        let staged = songsDirectory.appendingPathComponent(".importing-" + id + "." + ext)
        let destination = songsDirectory.appendingPathComponent(id + "." + ext)
        let cache = MusicAnalysisCache(directory: analysisCacheDirectory)
        var committed = false
        defer {
            try? manager.removeItem(at: staged)
            if !committed {
                try? manager.removeItem(at: destination)
                cache.remove(for: destination)
            }
        }
        try copyForImport(source, to: staged, cancelled: cancelled, progress: { progress($0 * 0.05) })
        // Decode exactly the copied bytes that will be stored. An original
        // edited while importing cannot leave unvalidated bytes in the library.
        let samples = try decodeSongSamples(staged, cancelled: cancelled, progress: { progress(0.05 + $0 * 0.3) })
        let duration = Double(samples.count) / musicSampleRate
        guard duration > 0 else { throw SongError.message("This audio file is empty.") }
        let frames = try analyseMusicSamples(samples, cancelled: cancelled, progress: { progress(0.35 + $0 * 0.55) })
        let fingerprint = try MusicAnalysisCache.fingerprint(staged, cancelled: cancelled)
        if cancelled() { throw SongError.cancelled }
        let song = SongEntry(id: id, title: source.deletingPathExtension().lastPathComponent,
                             filename: id + "." + ext, duration: duration)
        try manager.moveItem(at: staged, to: destination)
        // Cache failure must not prevent a valid song from being imported.
        // The first play can rebuild it if the cache directory is unavailable.
        try? cache.store(frames, for: destination, fingerprint: fingerprint, cancelled: cancelled)
        if cancelled() { throw SongError.cancelled }
        progress(0.98)
        var songs = try entries()
        songs.append(song)
        if cancelled() { throw SongError.cancelled }
        try save(songs)
        committed = true
        progress(1)
        return song
    }

    func remove(_ song: SongEntry) throws {
        var songs = try entries()
        guard let index = songs.firstIndex(where: { $0.id == song.id }) else { return }
        let stored = songs[index]
        let original = fileURL(for: stored)
        let staged = songsDirectory.appendingPathComponent(".removing-" + UUID().uuidString)
        let exists = manager.fileExists(atPath: original.path)
        if exists { try manager.moveItem(at: original, to: staged) }
        songs.remove(at: index)
        do { try save(songs) }
        catch {
            if exists { try? manager.moveItem(at: staged, to: original) }
            throw error
        }
        MusicAnalysisCache(directory: analysisCacheDirectory).remove(for: original)
        if exists { try manager.removeItem(at: staged) }
    }

    private func save(_ songs: [SongEntry]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(songs).write(to: indexURL, options: .atomic)
    }
}

/// Accept a pasted path, Finder's shell-escaped drag text, a quoted path, or
/// a local file:// URL. This parser does not execute or expand shell code.
func songURL(fromInput raw: String) throws -> URL {
    let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !input.isEmpty else { throw SongError.message("Choose an MP3 file or paste its path.") }
    let literal = input.hasPrefix("~/") ? NSHomeDirectory() + String(input.dropFirst()) : input
    if FileManager.default.fileExists(atPath: literal) {
        return URL(fileURLWithPath: literal).standardizedFileURL
    }
    if input.hasPrefix("file://") {
        guard let url = URL(string: input), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost" else {
            throw SongError.message("Choose a local file on this Mac.")
        }
        return url.standardizedFileURL
    }
    var output = "", quote: Character?, escaped = false
    for character in input {
        if escaped { output.append(character); escaped = false; continue }
        if character == "\\", quote != "'" { escaped = true; continue }
        if let active = quote {
            if character == active { quote = nil } else { output.append(character) }
        } else if character == "'" || character == "\"" {
            quote = character
        } else { output.append(character) }
    }
    guard !escaped && quote == nil else { throw SongError.message("The path has an unfinished quote or backslash. Drag the file into Terminal again.") }
    guard !output.isEmpty else { throw SongError.message("Choose an MP3 file or paste its path.") }
    if output == "~" { output = NSHomeDirectory() }
    else if output.hasPrefix("~/") { output = NSHomeDirectory() + String(output.dropFirst()) }
    guard !output.contains("://") else { throw SongError.message("Choose a local MP3 file. Web addresses cannot be imported.") }
    guard !output.unicodeScalars.contains(where: { $0.value == 0 || $0.value == 10 || $0.value == 13 }) else {
        throw SongError.message("Paste one local file path.")
    }
    return URL(fileURLWithPath: output).standardizedFileURL
}

private func copyForImport(_ source: URL, to destination: URL,
                           cancelled: () -> Bool, progress: (Double) -> Void) throws {
    try Data().write(to: destination, options: .withoutOverwriting)
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }
    let total = Double((try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 1)
    var copied: Int64 = 0
    while true {
        if cancelled() { throw SongError.cancelled }
        guard let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
        copied += Int64(chunk.count)
        guard copied <= maximumSongBytes else { throw SongError.message("Choose a file smaller than 200 MB.") }
        try output.write(contentsOf: chunk)
        progress(min(1, Double(copied) / max(1, total)))
    }
    guard copied > 0 else { throw SongError.message("The audio file is empty.") }
    try output.synchronize()
    progress(1)
}

private func checkedSongURL(_ url: URL) throws -> URL {
    guard url.isFileURL else { throw SongError.message("Only local audio files can be imported.") }
    let source = url.standardizedFileURL.resolvingSymlinksInPath()
    let supported: Set<String> = ["mp3", "m4a", "aac", "wav", "wave", "aif", "aiff", "caf"]
    guard supported.contains(source.pathExtension.lowercased()) else {
        throw SongError.message("Choose an MP3, M4A, AAC, WAV, AIFF or CAF audio file.")
    }
    let values: URLResourceValues
    do { values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) }
    catch { throw SongError.message("The audio file could not be opened. Check its path and permissions.") }
    guard values.isRegularFile == true else { throw SongError.message("Choose an audio file, not a folder.") }
    guard let size = values.fileSize, size > 0 else { throw SongError.message("The audio file is empty.") }
    guard Int64(size) <= maximumSongBytes else { throw SongError.message("Choose a file smaller than 200 MB.") }
    return source
}

func analyseMusicFile(_ url: URL,
                      cacheDirectory: URL? = nil,
                      cancelled: () -> Bool = { false },
                      progress: (Double) -> Void = { _ in }) throws -> [MusicFrame] {
    let source = try checkedSongURL(url)
    progress(0)
    let cache = MusicAnalysisCache(directory: cacheDirectory ?? MusicAnalysisCache.defaultDirectory)
    let fingerprint = try MusicAnalysisCache.fingerprint(source, cancelled: cancelled)
    if let frames = try cache.load(for: source, fingerprint: fingerprint, cancelled: cancelled) {
        progress(1)
        return frames
    }
    progress(0.03)
    let samples = try decodeSongSamples(source, cancelled: cancelled, progress: { progress(0.03 + $0 * 0.25) })
    let frames = try analyseMusicSamples(samples, cancelled: cancelled, progress: { progress(0.28 + $0 * 0.67) })
    guard try MusicAnalysisCache.fingerprint(source, cancelled: cancelled) == fingerprint else {
        throw SongError.message("The audio file changed while it was being read. Try playing it again.")
    }
    try? cache.store(frames, for: source, fingerprint: fingerprint, cancelled: cancelled)
    if cancelled() { throw SongError.cancelled }
    progress(1)
    return frames
}

struct MusicSourceFingerprint: Equatable {
    let byteCount: Int64
    let checksum: String
}

// FNV-1a detects accidental changes to source bytes and cache payloads. Cache
// integrity is checked independently of timestamps; this is not an auth token.
private struct MusicChecksum {
    var value: UInt64 = 14_695_981_039_346_656_037

    mutating func update(_ data: Data) {
        for byte in data { value = (value ^ UInt64(byte)) &* 1_099_511_628_211 }
    }

    var hex: String { String(value, radix: 16) }

    static func of(_ data: Data) -> String {
        var checksum = MusicChecksum()
        checksum.update(data)
        return checksum.hex
    }
}

/// Cached analysis is disposable. Source bytes, payload, version and every
/// motor value are verified before a hit is accepted; failures trigger analysis.
struct MusicAnalysisCache {
    static let version = 1
    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/NoSpeaker/Analysis", isDirectory: true)
    private static let maximumFileBytes = 8 * 1024 * 1024
    private static let maximumFrames = Int(ceil((maximumSongDuration + 0.1) / musicHop))

    let directory: URL
    let maximumEntries: Int
    let maximumBytes: Int
    private let manager = FileManager.default

    init(directory: URL, maximumEntries: Int = 64, maximumBytes: Int = 128 * 1024 * 1024) {
        self.directory = directory
        self.maximumEntries = max(0, maximumEntries)
        self.maximumBytes = max(0, maximumBytes)
    }

    private struct Entry: Codable {
        let version: Int
        let sourceBytes: Int64
        let sourceChecksum: String
        let frameCount: Int
        let payloadChecksum: String
        let payload: Data
    }

    static func fingerprint(_ source: URL, cancelled: () -> Bool = { false }) throws -> MusicSourceFingerprint {
        if cancelled() { throw SongError.cancelled }
        // NSURL caches resource values on macOS. Both snapshots must query the
        // filesystem directly, including when the caller reuses an edited URL.
        let before = try FileManager.default.attributesOfItem(atPath: source.path)
        guard let size = (before[.size] as? NSNumber)?.int64Value,
              size > 0, size <= maximumSongBytes else {
            throw SongError.message("Choose a nonempty audio file smaller than 200 MB.")
        }
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        var checksum = MusicChecksum(), byteCount: Int64 = 0
        while true {
            if cancelled() { throw SongError.cancelled }
            guard let bytes = try file.read(upToCount: 262_144), !bytes.isEmpty else { break }
            byteCount += Int64(bytes.count)
            guard byteCount <= maximumSongBytes else { throw SongError.message("Choose a file smaller than 200 MB.") }
            checksum.update(bytes)
        }
        let after = try FileManager.default.attributesOfItem(atPath: source.path)
        guard byteCount == size, (after[.size] as? NSNumber)?.int64Value == size,
              after[.modificationDate] as? Date == before[.modificationDate] as? Date,
              after[.systemNumber] as? NSNumber == before[.systemNumber] as? NSNumber,
              after[.systemFileNumber] as? NSNumber == before[.systemFileNumber] as? NSNumber else {
            throw SongError.message("The audio file changed while it was being read. Try again.")
        }
        if cancelled() { throw SongError.cancelled }
        return MusicSourceFingerprint(byteCount: byteCount, checksum: checksum.hex)
    }

    func fileURL(for source: URL) -> URL {
        let key = MusicChecksum.of(Data(source.standardizedFileURL.resolvingSymlinksInPath().path.utf8))
        return directory.appendingPathComponent(key + ".analysis")
    }

    func load(for source: URL, fingerprint: MusicSourceFingerprint,
              cancelled: () -> Bool = { false }) throws -> [MusicFrame]? {
        if cancelled() { throw SongError.cancelled }
        let url = fileURL(for: source)
        guard manager.fileExists(atPath: url.path) else { return nil }
        func miss() -> [MusicFrame]? { try? manager.removeItem(at: url); return nil }
        guard let file = try? FileHandle(forReadingFrom: url) else { return miss() }
        defer { try? file.close() }
        // Bound the read itself, including a file replaced between stat and read.
        guard let data = try? file.read(upToCount: Self.maximumFileBytes + 1),
              data.count <= Self.maximumFileBytes else { return miss() }
        if cancelled() { throw SongError.cancelled }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data),
              entry.version == Self.version,
              entry.sourceBytes == fingerprint.byteCount,
              entry.sourceChecksum == fingerprint.checksum,
              entry.frameCount > 0, entry.frameCount <= Self.maximumFrames,
              entry.payload.count <= Self.maximumFrames * 45,
              entry.payloadChecksum == MusicChecksum.of(entry.payload) else { return miss() }
        guard let frames = try decode(entry.payload, count: entry.frameCount, cancelled: cancelled) else { return miss() }
        if cancelled() { throw SongError.cancelled }
        try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return frames
    }

    func store(_ frames: [MusicFrame], for source: URL, fingerprint: MusicSourceFingerprint,
               cancelled: () -> Bool = { false }) throws {
        if cancelled() { throw SongError.cancelled }
        guard maximumEntries > 0, maximumBytes > 0, !frames.isEmpty,
              frames.count <= Self.maximumFrames else { return }
        var payload = Data()
        payload.reserveCapacity(frames.count * 45)
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { payload.append(contentsOf: $0) } }
        func u64(_ value: UInt64) { var value = value.littleEndian; withUnsafeBytes(of: &value) { payload.append(contentsOf: $0) } }
        for (index, frame) in frames.enumerated() {
            if index % 256 == 0 && cancelled() { throw SongError.cancelled }
            guard valid(frame) else { throw SongError.message("This song's analysis contains invalid motor values.") }
            u32(frame.level.bitPattern)
            u64(frame.carrierHz.bitPattern)
            payload.append(UInt8(frame.tones.count))
            for tone in frame.tones { u64(tone.hz.bitPattern); u64(tone.amp.bitPattern) }
        }
        let entry = Entry(version: Self.version, sourceBytes: fingerprint.byteCount,
                          sourceChecksum: fingerprint.checksum, frameCount: frames.count,
                          payloadChecksum: MusicChecksum.of(payload), payload: payload)
        let data = try JSONEncoder().encode(entry)
        guard data.count <= Self.maximumFileBytes && data.count <= maximumBytes else { return }
        if cancelled() { throw SongError.cancelled }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL(for: source), options: .atomic)
        prune()
    }

    func remove(for source: URL) { try? manager.removeItem(at: fileURL(for: source)) }

    private func valid(_ frame: MusicFrame) -> Bool {
        guard frame.level.isFinite, frame.level >= 0, frame.level <= 1,
              frame.carrierHz.isFinite, frame.carrierHz == 0 || (60...250).contains(frame.carrierHz),
              frame.tones.count <= 2 else { return false }
        if frame.tones.isEmpty { return frame.level == 0 && frame.carrierHz == 0 }
        guard frame.level > 0, frame.tones.allSatisfy({
            $0.hz.isFinite && (100...4000).contains($0.hz) && $0.amp.isFinite && $0.amp > 0 && $0.amp <= 1
        }) else { return false }
        return abs(frame.tones.reduce(0) { $0 + $1.amp } - 1) < 0.000001
    }

    private func decode(_ data: Data, count: Int, cancelled: () -> Bool) throws -> [MusicFrame]? {
        var offset = 0
        func integer(bytes: Int) -> UInt64? {
            guard offset + bytes <= data.count else { return nil }
            var value: UInt64 = 0
            for byte in 0..<bytes { value |= UInt64(data[offset + byte]) << (byte * 8) }
            offset += bytes
            return value
        }
        var frames: [MusicFrame] = []
        frames.reserveCapacity(count)
        for index in 0..<count {
            if index % 256 == 0 && cancelled() { throw SongError.cancelled }
            guard let levelBits = integer(bytes: 4), let carrierBits = integer(bytes: 8),
                  let toneCount = integer(bytes: 1), toneCount <= 2 else { return nil }
            var tones: [(hz: Double, amp: Double)] = []
            for _ in 0..<Int(toneCount) {
                guard let hz = integer(bytes: 8), let amp = integer(bytes: 8) else { return nil }
                tones.append((Double(bitPattern: hz), Double(bitPattern: amp)))
            }
            let frame = MusicFrame(tones: tones, level: Float(bitPattern: UInt32(levelBits)),
                                   carrierHz: Double(bitPattern: carrierBits))
            guard valid(frame) else { return nil }
            frames.append(frame)
        }
        return offset == data.count ? frames : nil
    }

    private func prune() {
        guard let urls = try? manager.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else { return }
        var entries: [(url: URL, bytes: Int, date: Date)] = []
        for url in urls where url.pathExtension == "analysis" {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true, let size = values.fileSize else { continue }
            entries.append((url, size, values.contentModificationDate ?? .distantPast))
        }
        entries.sort { $0.date == $1.date ? $0.url.path < $1.url.path : $0.date < $1.date }
        var total = entries.reduce(0) { $0 + $1.bytes }, remaining = entries.count
        for entry in entries where remaining > maximumEntries || total > maximumBytes {
            do {
                try manager.removeItem(at: entry.url)
                remaining -= 1
                total -= entry.bytes
            } catch { continue }
        }
    }
}

private func decodeSongSamples(_ source: URL,
                               cancelled: () -> Bool,
                               progress: (Double) -> Void) throws -> [Float] {
    #if os(macOS)
    if cancelled() { throw SongError.cancelled }
    let original: AVAudioFile
    do { original = try AVAudioFile(forReading: source) }
    catch { throw SongError.message("macOS could not read this audio file. It may be damaged, protected, or unsupported.") }
    let originalRate = original.processingFormat.sampleRate
    guard originalRate.isFinite && originalRate > 0 && original.length > 0 else {
        throw SongError.message("This audio file has no readable samples.")
    }
    guard Double(original.length) / originalRate <= maximumSongDuration + 0.1 else {
        throw SongError.message("Choose a song up to 15 minutes long.")
    }
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("nospeaker-audio-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let wav = temporary.appendingPathComponent("decoded.wav")
    let log = temporary.appendingPathComponent("decoder.log")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let logHandle = try FileHandle(forWritingTo: log)
    defer { try? logHandle.close() }
    let converter = Process()
    converter.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
    converter.arguments = ["-f", "WAVE", "-d", "LEF32@16000", "-c", "1", source.path, wav.path]
    converter.standardInput = FileHandle.nullDevice
    converter.standardOutput = FileHandle.nullDevice
    converter.standardError = logHandle
    do { try converter.run() }
    catch { throw SongError.message("macOS's audio converter could not be started.") }
    let deadline = Date().addingTimeInterval(120)
    let byteLimit = Int64((maximumSongDuration + 1) * musicSampleRate * 4) + 1_048_576
    var failure: SongError?
    while converter.isRunning {
        if cancelled() { failure = .cancelled; break }
        if Date() > deadline { failure = .message("Audio conversion timed out. Try a shorter MP3 file."); break }
        let bytes = (try? wav.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if Int64(bytes) > byteLimit { failure = .message("The decoded song exceeds 15 minutes."); break }
        progress(min(0.7, Double(bytes) / max(1, Double(original.length) / originalRate * musicSampleRate * 4) * 0.7))
        Thread.sleep(forTimeInterval: 0.03)
    }
    if let failure {
        converter.terminate()
        let stopDeadline = Date().addingTimeInterval(1)
        while converter.isRunning && Date() < stopDeadline { Thread.sleep(forTimeInterval: 0.01) }
        if converter.isRunning { kill(converter.processIdentifier, SIGKILL) }
        converter.waitUntilExit()
        throw failure
    }
    converter.waitUntilExit()
    guard converter.terminationStatus == 0 else {
        throw SongError.message("macOS could not decode this song. Try another MP3 or an unprotected WAV/M4A file.")
    }
    if cancelled() { throw SongError.cancelled }
    let file = try AVAudioFile(forReading: wav)
    let format = file.processingFormat
    let maxSamples = Int(maximumSongDuration * musicSampleRate) + 1600
    guard abs(format.sampleRate - musicSampleRate) < 1,
          format.channelCount == 1,
          file.length > 0, file.length <= Int64(maxSamples),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32768) else {
        throw SongError.message("The decoded song is empty, too long, or has an unsupported audio format.")
    }
    var samples: [Float] = []
    samples.reserveCapacity(Int(file.length))
    while file.framePosition < file.length {
        if cancelled() { throw SongError.cancelled }
        try file.read(into: buffer, frameCount: buffer.frameCapacity)
        guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else {
            throw SongError.message("The song ended before all its audio could be read.")
        }
        guard samples.count + Int(buffer.frameLength) <= maxSamples else {
            throw SongError.message("Choose a song up to 15 minutes long.")
        }
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        progress(0.7 + 0.3 * Double(file.framePosition) / Double(file.length))
    }
    if cancelled() { throw SongError.cancelled }
    progress(1)
    return samples
    #else
    throw SongError.message("Importing and decoding songs requires macOS.")
    #endif
}
