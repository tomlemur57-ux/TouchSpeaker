// Custom songs are reduced to two changing tones for the trackpad's motor.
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
    // A clear bass component sets the retrigger period, as in the original
    // beat player. Zero means there is no reliable low-frequency carrier.
    var carrierHz: Double = 0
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

private struct MusicPeak {
    let bin: Int
    let hz: Double
    let power: Double
}

/// Analyse mono 16 kHz samples into two tracked tones and an optional bass
/// carrier. The spectral window overlaps, but loudness belongs to the actual
/// 20 ms slice: an attack cannot start early or ring into digital silence.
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
    let firstBin = max(2, Int(floor(60 * Double(size) / musicSampleRate)))
    let lastBin = min(half - 1, Int(floor(4000 * Double(size) / musicSampleRate)))
    let frameCount = (samples.count + hop - 1) / hop
    var result: [MusicFrame] = []
    result.reserveCapacity(frameCount)
    var real = [Double](repeating: 0, count: size)
    var imaginary = [Double](repeating: 0, count: size)
    var power = [Double](repeating: 0, count: half + 1)
    var levels: [Double] = []
    levels.reserveCapacity(frameCount)
    var previousTones: [(hz: Double, amp: Double)] = []
    var previousCarrier = 0.0

    func sample(at index: Int) -> Double {
        guard index >= 0 && index < samples.count else { return 0 }
        let value = Double(samples[index])
        return value.isFinite ? min(1, max(-1, value)) : 0
    }

    func silence() {
        result.append(MusicFrame(tones: [], level: 0))
        previousTones.removeAll(keepingCapacity: true)
        previousCarrier = 0
    }

    for frame in 0..<frameCount {
        if frame % 16 == 0 {
            if cancelled() { throw SongError.cancelled }
            progress(Double(frame) / Double(frameCount))
        }
        let start = frame * hop, end = min(samples.count, start + hop)
        var energy = 0.0, sum = 0.0
        for index in start..<end {
            let value = sample(at: index)
            energy += value * value
            sum += value
        }
        let used = Double(end - start)
        let rms = sqrt(max(0, energy / used - pow(sum / used, 2)))
        guard rms >= 0.0005 else { silence(); continue }

        let center = start + hop / 2
        var windowMean = 0.0
        for i in 0..<size {
            let value = sample(at: center + i - half)
            real[i] = value
            windowMean += value
        }
        windowMean /= Double(size)
        for i in 0..<size {
            real[i] = (real[i] - windowMean) * window[i]
            imaginary[i] = 0
        }
        fft.transform(real: &real, imaginary: &imaginary)
        for i in 0...half { power[i] = real[i] * real[i] + imaginary[i] * imaginary[i] }
        let allEnergy = power[1..<half].reduce(0, +)
        let audibleEnergy = power[firstBin...lastBin].reduce(0, +)
        guard audibleEnergy > max(1e-8, allEnergy * 0.015) else {
            silence()
            continue
        }
        var candidates: [MusicPeak] = []
        for i in firstBin...lastBin where power[i] >= power[i - 1] && power[i] > power[i + 1] {
            // Interpolate log power for pitches between FFT bins.
            let left = log(max(1e-20, power[i - 1]))
            let middle = log(max(1e-20, power[i]))
            let right = log(max(1e-20, power[i + 1]))
            let denominator = left - 2 * middle + right
            let delta = abs(denominator) > 1e-12 ? min(0.5, max(-0.5, 0.5 * (left - right) / denominator)) : 0
            let frequency = (Double(i) + delta) * musicSampleRate / Double(size)
            guard frequency >= 58 && frequency <= 4005 else { continue }
            let interpolatedPower = exp(middle - 0.25 * (left - right) * delta)
            candidates.append(MusicPeak(bin: i, hz: min(4000, max(60, frequency)), power: interpolatedPower))
        }
        let strongest = candidates.map(\.power).max() ?? 0

        func motorFrequency(_ frequency: Double) -> Double {
            // Keep sub-100 Hz bass represented inside the motor's measured
            // range. Its original pitch is carried by the retrigger period.
            frequency < 98 ? frequency * 2 : max(100, frequency)
        }

        func continuationScore(_ peak: MusicPeak) -> Double {
            let hz = motorFrequency(peak.hz)
            let continues = previousTones.contains { abs(log2(hz / $0.hz)) < 0.06 }
            return peak.power * (continues ? 1.2 : 1)
        }

        candidates.sort {
            let a = continuationScore($0), b = continuationScore($1)
            return a == b ? $0.hz < $1.hz : a > b
        }
        var chosen: [MusicPeak] = []
        for candidate in candidates where candidate.power >= strongest * 0.06 {
            let hz = motorFrequency(candidate.hz)
            if chosen.allSatisfy({ abs($0.bin - candidate.bin) >= 3 && abs(log2(motorFrequency($0.hz) / hz)) > 0.04 }) {
                chosen.append(candidate)
            }
            if chosen.count == 2 { break }
        }
        let strengths = chosen.map { sqrt($0.power) }
        let total = strengths.reduce(0, +)
        guard total > 1e-9 else {
            silence()
            continue
        }
        let tones: [(hz: Double, amp: Double)] = chosen.enumerated().map { index, peak in
            var frequency = motorFrequency(peak.hz)
            if let previous = previousTones.min(by: { abs(log2(frequency / $0.hz)) < abs(log2(frequency / $1.hz)) }),
               abs(log2(frequency / previous.hz)) < 0.06 {
                frequency = 0.65 * frequency + 0.35 * previous.hz
            }
            return (min(4000, max(100, frequency)), strengths[index] / total)
        }

        // A pronounced low peak is a useful carrier. Broad transients and
        // noise do not qualify merely because they contain low-frequency energy.
        let bass = candidates.filter { peak in
            let outside = power[max(1, peak.bin - 3)] + power[min(half, peak.bin + 3)]
            let around = power[peak.bin - 1] + power[peak.bin] + power[peak.bin + 1]
            return peak.hz <= 250 && peak.power >= strongest * 0.12 &&
                peak.power > outside * 3 && around >= allEnergy * 0.08
        }.max { a, b in
            let aBonus = previousCarrier > 0 && abs(log2(a.hz / previousCarrier)) < 0.08 ? 1.2 : 1.0
            let bBonus = previousCarrier > 0 && abs(log2(b.hz / previousCarrier)) < 0.08 ? 1.2 : 1.0
            return a.power * aBonus < b.power * bBonus
        }
        var carrier = bass?.hz ?? 0
        if carrier > 0 && previousCarrier > 0 && abs(log2(carrier / previousCarrier)) < 0.08 {
            carrier = 0.65 * carrier + 0.35 * previousCarrier
        }
        previousTones = tones
        previousCarrier = carrier
        levels.append(rms)
        result.append(MusicFrame(tones: tones, level: Float(rms), carrierHz: carrier))
    }
    // A single loud click must not attenuate the rest of a song. A fixed floor
    // keeps very quiet recordings quiet; mild compression retains dynamics.
    levels.sort()
    let typicalPeak = levels.isEmpty ? 0 : levels[min(levels.count - 1, Int(Double(levels.count - 1) * 0.95))]
    let reference = max(0.02, typicalPeak)
    for i in result.indices where result[i].level > 0 {
        result[i].level = Float(min(1, pow(Double(result[i].level) / reference, 0.8)))
    }
    if cancelled() { throw SongError.cancelled }
    progress(1)
    return result
}
