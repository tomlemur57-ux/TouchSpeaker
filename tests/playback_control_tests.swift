import Foundation

// The production PlaybackControls and playMusicFrames are compiled unchanged;
// only the trackpad output and Darwin clock boundary are replaced for this test.
var stopRequested = false
#if canImport(Darwin)
import Darwin
let ticksPerSecond: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return 1e9 * Double(info.denom) / Double(info.numer)
}()
#else
import Glibc
let ticksPerSecond = 1_000_000_000.0
func mach_absolute_time() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
#endif
func waitUntil(_ t: UInt64) {
    while !stopRequested && mach_absolute_time() < t { usleep(500) }
}
let eventLock = NSLock()
var played: [Double] = []
func play(_ tones: [(hz: Double, amp: Double)], ms: Double, level: Float) {
    eventLock.lock(); defer { eventLock.unlock() }
    played.append(tones.first?.hz ?? -1)
}
func events() -> [Double] { eventLock.lock(); defer { eventLock.unlock() }; return played }
func eventually(_ message: String, timeout: Double = 1.0, _ test: () -> Bool) {
    let until = Date().addingTimeInterval(timeout)
    while !test() && Date() < until { usleep(1000) }
    precondition(test(), message)
}

@main struct PlaybackControlTest {
    static func main() {
        playbackControls.update { $0.strength = 0.35; $0.running = true }
        precondition(abs(currentOutputStrength() - 0.35) < 0.0001, "strength access")
        let frames = (0..<100).map { MusicFrame(tones: [(Double(1000 + $0), 1)], level: 0.5) }
        let finished = DispatchGroup(); finished.enter()
        Thread { playMusicFrames(frames); finished.leave() }.start()
        eventually("playback did not begin") { events().count >= 4 }
        playbackControls.update { $0.paused = true }
        usleep(60_000) // Let any already-issued 20 ms frame finish.
        let pausedAt = events().count
        usleep(100_000)
        precondition(events().count == pausedAt, "pause emitted additional frames")
        print("PASS: pause holds the output count steady for 100 ms")
        playbackControls.update { $0.paused = false }
        eventually("resume failed") { events().count >= pausedAt + 2 }
        print("PASS: resume advances frames")
        let restartAt = events().count
        playbackControls.update { $0.restart = true; $0.paused = false }
        eventually("restart did not replay frame zero") { events().dropFirst(restartAt).contains(1000) }
        print("PASS: restart emits the first frame again")
        let stoppedAt = Date()
        stopRequested = true
        precondition(finished.wait(timeout: .now() + 0.3) == .success, "stop failed to exit promptly")
        let stopMs = Int(Date().timeIntervalSince(stoppedAt) * 1000)
        print("PASS: stop exits in \(stopMs) ms")
        let endCount = events().count
        usleep(60_000)
        precondition(events().count == endCount, "playback continued after stop")
        precondition(playbackControls.read().canPause, "song did not enable pause control")
        precondition(abs(playbackControls.read().duration - 2) < 0.001, "duration mismatch")
        precondition(abs(currentOutputStrength() - 0.35) < 0.0001, "strength changed unexpectedly")
        print("PASS: final stop, duration, pause capability and strength")
    }
}
