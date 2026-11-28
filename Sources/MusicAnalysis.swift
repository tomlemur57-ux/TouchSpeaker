// Custom songs are reduced to a few changing tones for the trackpad's motor.
// This is intentionally not a normal speaker/audio-output path.
import Foundation

let musicSampleRate = 16_000.0
let musicHop = 0.020
let maximumSongDuration = 15.0 * 60.0
let maximumSongBytes: Int64 = 200 * 1024 * 1024

enum SongError: LocalizedError {
    case cancelled
    case message(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Cancelled. Your song library has not changed."
        case .message(let message): return message
        }
    }
}

struct MusicFrame {
    let tones: [(hz: Double, amp: Double)]
    var level: Float
}

/// A reusable radix-2 FFT. No additional libraries are needed for analysis.
private struct MusicFFT {
    let size: Int
    let reversed: [Int]
    let cosines: [Double]
    let sines: [Double]

    init(size: Int) {
        self.size = size
        let bits = Int(log2(Double(size)))
        reversed = (0..<size).map { value in
            var input = value, output = 0
            for _ in 0..<bits { output = (output << 1) | (input & 1); input >>= 1 }
            return output
        }
        cosines = (0..<(size / 2)).map { cos(-2 * .pi * Double($0) / Double(size)) }
        sines = (0..<(size / 2)).map { sin(-2 * .pi * Double($0) / Double(size)) }
    }

    func transform(real: inout [Double], imaginary: inout [Double]) {
        for i in 0..<size where reversed[i] > i {
            real.swapAt(i, reversed[i])
            imaginary.swapAt(i, reversed[i])
        }
        var length = 2
        while length <= size {
            let half = length / 2, stride = size / length
            for start in Swift.stride(from: 0, to: size, by: length) {
                for j in 0..<half {
                    let a = start + j, b = a + half, angle = j * stride
                    let re = real[b] * cosines[angle] - imaginary[b] * sines[angle]
                    let im = real[b] * sines[angle] + imaginary[b] * cosines[angle]
                    real[b] = real[a] - re; imaginary[b] = imaginary[a] - im
                    real[a] += re; imaginary[a] += im
                }
            }
            length *= 2
        }
    }
}

/// Analyse mono 16 kHz samples, retaining up to three strong peaks per 20 ms.
/// Centered windows and zero padding retain the original duration and silence.
/// All output strengths are finite and bounded by the original motor limit.
func analyseMusicSamples(_ samples: [Float],
                         cancelled: () -> Bool = { false },
                         progress: (Double) -> Void = { _ in }) throws -> [MusicFrame] {
    guard !samples.isEmpty else { throw SongError.message("The audio file has no samples.") }
    guard Double(samples.count) / musicSampleRate <= maximumSongDuration + 0.1 else {
        throw SongError.message("Choose a song up to 15 minutes long.")
    }
    if cancelled() { throw SongError.cancelled }
    let size = 1024, half = size / 2, hop = Int(musicHop * musicSampleRate)
    let fft = MusicFFT(size: size)
    let window = (0..<size).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(size - 1)) }
    let firstBin = max(1, Int(floor(100 * Double(size) / musicSampleRate)))
    let lastBin = min(half - 1, Int(floor(4000 * Double(size) / musicSampleRate)))
    let frameCount = (samples.count + hop - 1) / hop
    var result: [MusicFrame] = []
    result.reserveCapacity(frameCount)
    var real = [Double](repeating: 0, count: size)
    var imaginary = [Double](repeating: 0, count: size)
    var power = [Double](repeating: 0, count: half + 1)
    var peakRMS = 0.0

    for frame in 0..<frameCount {
        if frame % 16 == 0 {
            if cancelled() { throw SongError.cancelled }
            progress(Double(frame) / Double(frameCount))
        }
        let center = frame * hop + hop / 2
        var energy = 0.0, used = 0
        for i in 0..<size {
            let offset = center + i - half
            var value = 0.0
            if offset >= 0 && offset < samples.count {
                let sample = Double(samples[offset])
                value = sample.isFinite ? min(1, max(-1, sample)) : 0
                energy += value * value
                used += 1
            }
            real[i] = value * window[i]
            imaginary[i] = 0
        }
        let rms = sqrt(energy / Double(max(1, used)))
        guard rms >= 0.0005 else {
            result.append(MusicFrame(tones: [], level: 0))
            continue
        }
        fft.transform(real: &real, imaginary: &imaginary)
        for i in 0...half { power[i] = real[i] * real[i] + imaginary[i] * imaginary[i] }
        let allEnergy = power[1..<half].reduce(0, +)
        let audibleEnergy = power[firstBin...lastBin].reduce(0, +)
        guard audibleEnergy > max(1e-8, allEnergy * 0.015) else {
            result.append(MusicFrame(tones: [], level: 0))
            continue
        }
        var candidates: [Int] = []
        for i in firstBin...lastBin where power[i] >= power[i - 1] && power[i] > power[i + 1] {
            candidates.append(i)
        }
        candidates.sort { power[$0] > power[$1] }
        let strongest = candidates.first.map { power[$0] } ?? 0
        var chosen: [Int] = []
        for candidate in candidates where power[candidate] >= strongest * 0.06 {
            if chosen.allSatisfy({ abs($0 - candidate) >= 3 }) { chosen.append(candidate) }
            if chosen.count == 3 { break }
        }
        let strengths = chosen.map { sqrt(power[$0]) }
        let sum = strengths.reduce(0, +)
        guard sum > 1e-9 else {
            result.append(MusicFrame(tones: [], level: 0))
            continue
        }
        let tones: [(hz: Double, amp: Double)] = chosen.enumerated().map { index, bin in
            // Parabolic interpolation of log magnitudes improves note accuracy
            // without the cost of a larger FFT.
            let left = log(max(1e-20, power[bin - 1]))
            let middle = log(max(1e-20, power[bin]))
            let right = log(max(1e-20, power[bin + 1]))
            let denominator = left - 2 * middle + right
            let delta = abs(denominator) > 1e-12 ? min(0.5, max(-0.5, 0.5 * (left - right) / denominator)) : 0
            let frequency = (Double(bin) + delta) * musicSampleRate / Double(size)
            return (min(4000, max(100, frequency)), strengths[index] / sum)
        }
        peakRMS = max(peakRMS, rms)
        result.append(MusicFrame(tones: tones, level: Float(rms)))
    }
    // Preserve relative dynamics; do not turn very quiet input into maximum
    // strength. The 0.85 ceiling also leaves headroom for individual peaks.
    let reference = max(0.02, peakRMS)
    for i in result.indices where result[i].level > 0 {
        result[i].level = Float(min(0.85, 0.85 * pow(Double(result[i].level) / reference, 0.6)))
    }
    if cancelled() { throw SongError.cancelled }
    progress(1)
    return result
}
