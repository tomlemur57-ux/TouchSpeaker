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
    private let songsDirectory: URL
    private let indexURL: URL
    private let manager = FileManager.default

    init(root: URL? = nil) throws {
        self.root = root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NoSpeaker", isDirectory: true)
        songsDirectory = self.root.appendingPathComponent("Songs", isDirectory: true)
        indexURL = self.root.appendingPathComponent("songs.json")
        try manager.createDirectory(at: songsDirectory, withIntermediateDirectories: true)
        _ = try entries() // Never silently discard an unreadable library index.
    }

    func entries() throws -> [SongEntry] {
        guard manager.fileExists(atPath: indexURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: indexURL)
            guard data.count <= 4 * 1024 * 1024 else { throw SongError.message("The song index is too large.") }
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
        var committed = false
        defer {
            try? manager.removeItem(at: staged)
            if !committed { try? manager.removeItem(at: destination) }
        }
        try copyForImport(source, to: staged, cancelled: cancelled, progress: { progress($0 * 0.1) })
        // Decode exactly the copied bytes that will be stored. An original
        // edited while importing cannot leave unvalidated bytes in the library.
        let samples = try decodeSongSamples(staged, cancelled: cancelled, progress: { progress(0.1 + $0 * 0.8) })
        let duration = Double(samples.count) / musicSampleRate
        guard duration > 0 else { throw SongError.message("This audio file is empty.") }
        if cancelled() { throw SongError.cancelled }
        let song = SongEntry(id: id, title: source.deletingPathExtension().lastPathComponent,
                             filename: id + "." + ext, duration: duration)
        try manager.moveItem(at: staged, to: destination)
        var songs = try entries()
        songs.append(song)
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
                      cancelled: () -> Bool = { false },
                      progress: (Double) -> Void = { _ in }) throws -> [MusicFrame] {
    let source = try checkedSongURL(url)
    let samples = try decodeSongSamples(source, cancelled: cancelled, progress: { progress($0 * 0.25) })
    return try analyseMusicSamples(samples, cancelled: cancelled, progress: { progress(0.25 + $0 * 0.75) })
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
