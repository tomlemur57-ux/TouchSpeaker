import Foundation

// The production transport, scheduler and motor counters run unchanged here;
// only the physical motor and platform clock boundary are replaced.
var stopRequested = false
var skipRequested = false, jumpToCredits = false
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
let testStart = mach_absolute_time()
func now() -> Double { Double(playbackTimestamp() - testStart) / ticksPerSecond }
func interrupted() -> Bool { stopRequested || skipRequested || jumpToCredits || playbackTransportInterrupted() || motorHealth.failure != nil }
struct Event { let hz: Double; let time: UInt64; let duration: Double; let position: Double }
let eventLock = NSLock()
var played: [Event] = []
var delayNext: useconds_t = 0
func play(_ tones: [(hz: Double, amp: Double)], ms: Double, level: Float) {
    guard playbackCheckpoint() else { return }
    eventLock.lock()
    let delay = delayNext; delayNext = 0
    played.append(Event(hz: tones.first?.hz ?? -1, time: mach_absolute_time(), duration: ms,
                        position: playbackControls.read().elapsed))
    eventLock.unlock()
    if delay > 0 { usleep(delay) }
}
func events() -> [Event] { eventLock.lock(); defer { eventLock.unlock() }; return played }
func eventually(_ message: String, timeout: Double = 1.0, _ test: () -> Bool) {
    let until = Date().addingTimeInterval(timeout)
    while !test() && Date() < until { usleep(1000) }
    precondition(test(), message)
}
func reset() {
    stopRequested = false
    motorHealth.reset()
    playbackControls.update { $0 = PlaybackControls.State(); $0.running = true }
    eventLock.lock(); played = []; delayNext = 0; eventLock.unlock()
}
func launch(_ frames: [MusicFrame]) -> DispatchGroup {
    let group = DispatchGroup(); group.enter()
    Thread { playMusicFrames(frames); group.leave() }.start()
    return group
}

@main struct PlaybackControlTest {
    static func main() {
        _ = testStart // Initialize the test epoch before any pauses accumulate.
        activityPlayback = true
        reset()
        playbackControls.update { $0.strength = 0.35 }
        let frames = (0..<500).map { MusicFrame(tones: [(Double(1000 + $0), 1)], level: 0.5) }
        let finished = launch(frames)
        eventually("playback did not begin") { events().count >= 4 }
        playbackControls.update { $0.paused = true }
        usleep(50_000)
        let pausedAt = events().count, clockAt = playbackTimestamp()
        usleep(100_000)
        precondition(events().count == pausedAt, "pause emitted additional frames")
        precondition(playbackTimestamp() == clockAt, "paused logical clock advanced")
        print("PASS: pause freezes output and the shared synthesis clock")
        playbackControls.update { $0.paused = false }
        eventually("resume failed") { events().count >= pausedAt + 3 }
        let resumed = Array(events().dropFirst(pausedAt))
        precondition(Double(resumed[1].time - resumed[0].time) / ticksPerSecond > 0.008, "resume emitted a catch-up burst")
        print("PASS: resume advances without replaying expired deadlines")
        let seekAt = events().count
        playbackControls.update { $0.seekSeconds = 5 }
        eventually("forward seek failed") { events().dropFirst(seekAt).contains { $0.hz >= 1250 } }
        playbackControls.update { $0.paused = true }
        usleep(40_000)
        let beforeSeek = playbackControls.read().elapsed
        playbackControls.update { $0.seekSeconds = -5 }
        eventually("paused seek did not update position") { playbackControls.read().elapsed < beforeSeek - 4.9 }
        let beforeRestart = events().count
        playbackControls.update { $0.restart = true; $0.paused = false }
        eventually("restart did not replay frame zero") { events().dropFirst(beforeRestart).contains { $0.hz == 1000 } }
        print("PASS: forward/backward seek, paused seek, and restart")
        stopRequested = true
        precondition(finished.wait(timeout: .now() + 0.3) == .success, "stop failed to exit promptly")
        let endCount = events().count
        usleep(40_000)
        precondition(events().count == endCount, "playback continued after stop")
        precondition(abs(playbackControls.read().duration - 10) < 0.001, "duration mismatch")
        precondition(abs(currentOutputStrength() - 0.35) < 0.0001, "strength changed unexpectedly")
        print("PASS: prompt stop, exact track duration, and preserved strength")

        for delay: useconds_t in [30_000, 80_000] {
            reset()
            eventLock.lock(); delayNext = delay; eventLock.unlock()
            let group = launch(Array(repeating: MusicFrame(tones: [(1000, 1)], level: 1), count: 20))
            eventually("stalled playback did not recover") { events().count >= 5 }
            stopRequested = true
            precondition(group.wait(timeout: .now() + 0.3) == .success)
            let times = events().map(\.time)
            for index in 1..<times.count {
                precondition(Double(times[index] - times[index - 1]) / ticksPerSecond > 0.008,
                             "late motor call generated adjacent catch-up frames")
            }
        }
        print("PASS: 30/80 ms driver stalls do not generate catch-up bursts")

        reset()
        let carrier = launch(Array(repeating: MusicFrame(tones: [(1000, 1)], level: 1, carrierHz: 100), count: 5))
        precondition(carrier.wait(timeout: .now() + 1) == .success)
        let periods = events()
        precondition((9...11).contains(periods.count), "carrier periods were truncated at analysis boundaries")
        precondition(periods.prefix(9).allSatisfy { abs($0.duration - 10) < 0.01 }, "carrier period changed")
        print("PASS: bass uses whole carrier periods instead of a fixed 50 Hz trigger")

        reset()
        let alternating = (0..<10).map { index in
            index % 2 == 0 ? MusicFrame(tones: [(Double(1000 + index), 1)], level: 1, carrierHz: 60) : MusicFrame(tones: [], level: 0)
        }
        let gaps = launch(alternating)
        precondition(gaps.wait(timeout: .now() + 1) == .success)
        let gated = events()
        for index in stride(from: 0, to: 10, by: 2) {
            let start = Double(index) * musicHop, end = start + musicHop
            let notes = gated.filter { $0.hz == Double(1000 + index) }
            precondition(!notes.isEmpty && abs(notes[0].position - start) < 1e-8, "a short attack was delayed by the preceding silent frame")
            precondition(notes.allSatisfy { $0.position + $0.duration / 1000 <= end + 1e-8 }, "a carrier pulse rang into a silent frame")
        }
        print("PASS: alternating 20 ms attacks and silent gaps retain exact boundaries")

        reset()
        let lowNotes = (0..<12).map { MusicFrame(tones: [(Double(125 + $0), 1)], level: 1) }
        let lowPlayback = launch(lowNotes)
        precondition(lowPlayback.wait(timeout: .now() + 1) == .success)
        let lowEvents = events()
        precondition(lowEvents.allSatisfy { $0.duration <= musicHop * 1000 + 1e-8 }, "a non-carrier pulse exceeded one analysis frame")
        precondition(lowNotes.allSatisfy { frame in lowEvents.contains { $0.hz == frame.tones[0].hz } }, "whole-cycle rounding skipped a short low note")
        print("PASS: sub-200 Hz non-carrier notes cannot skip short analysis frames")

        for seekBack in [false, true] {
            reset()
            eventLock.lock(); delayNext = 30_000; eventLock.unlock()
            let lastSegment = launch([MusicFrame(tones: [(1000, 1)], level: 1)])
            eventually("final segment did not begin") { events().count == 1 }
            playbackControls.update { if seekBack { $0.seekSeconds = -5 } else { $0.restart = true } }
            eventually("transport request during final segment was discarded") { events().count >= 2 }
            precondition(lastSegment.wait(timeout: .now() + 0.5) == .success)
        }
        print("PASS: restart and backward seek are honored during the final segment")

        reset()
        let stoppedByDriver = launch(frames)
        eventually("driver test did not start") { events().count >= 2 }
        for _ in 0..<8 { motorHealth.recordSubmission(Int32(bitPattern: 0xe00002bc)) }
        precondition(stoppedByDriver.wait(timeout: .now() + 0.3) == .success, "driver failure did not stop playback")
        print("PASS: repeated driver failures stop the scheduler promptly")

        let voice = Array(repeating: Frame(level: 0.7, voiced: true, f0: 125), count: 500)
        let activities: [(String, () -> Void)] = [
            ("heartbeat", { heartbeat() }), ("sweep", { sweep(seconds: 1) }),
            ("melody", { sing() }), ("speech", { talk(voice, text: "test") }),
            ("beat", { groove(bars: 4, rapBar: 9, rap: [], rapText: "") }),
            ("rap", { groove(bars: 4, rapBar: 0, rap: voice, rapText: "test") })
        ]
        for (name, activity) in activities {
            reset()
            let done = DispatchGroup(); done.enter()
            Thread { activity(); done.leave() }.start()
            eventually(name + " did not play") { events().count >= 4 }
            playbackControls.update { $0.paused = true }
            usleep(50_000)
            let frozenCount = events().count
            usleep(60_000)
            precondition(events().count == frozenCount, name + " played while paused")
            playbackControls.update { $0.paused = false }
            eventually(name + " did not resume") { events().count > frozenCount + 1 }
            playbackControls.update { $0.restart = true }
            precondition(done.wait(timeout: .now() + 0.3) == .success, name + " ignored restart")
            print("PASS: original \(name) routine pauses, resumes and yields promptly to restart")
        }
    }
}
