import Foundation

@main
struct MotorHealthTests {
    static func main() {
        let health = MotorHealth()
        let rejected = Int32(bitPattern: 0xe00002bc)
        precondition(health.snapshot().attempts == 0 && health.failure == nil)
        precondition(health.recordSubmission(0))
        precondition(!health.recordSubmission(rejected))
        var state = health.snapshot()
        precondition(state.attempts == 2 && state.successful == 1 && state.rejected == 1)
        precondition(state.lastStatus == rejected && state.consecutiveFailures == 1)
        precondition(state.lastError?.contains("0xE00002BC") == true)
        print("PASS: only accepted submissions count as playback; driver status is preserved")

        for _ in 0..<6 { health.recordSubmission(rejected) }
        precondition(health.failure == nil)
        health.recordSubmission(0)
        precondition(health.snapshot().consecutiveFailures == 0)
        for _ in 0..<7 { health.recordSubmission(rejected) }
        precondition(health.failure == nil)
        health.recordSubmission(rejected)
        precondition(health.failure?.contains("8 consecutive") == true)
        precondition(health.failure?.contains("0xE00002BC") == true)
        print("PASS: an accepted submission resets the streak; eight rejections stop playback")

        let latched = health.failure
        health.recordSubmission(0)
        precondition(health.failure == latched)
        health.reset()
        state = health.snapshot()
        precondition(state.attempts == 0 && state.successful == 0 && state.rejected == 0)
        precondition(state.failure == nil && state.lastStatus == nil && state.lastError == nil)
        print("PASS: a latched failure survives later events and resets for a new device session")

        for _ in 0..<8 { health.recordCreationFailure() }
        state = health.snapshot()
        precondition(state.attempts == 8 && state.creationFailures == 8)
        precondition(state.successful == 0 && state.rejected == 0 && state.failure != nil)
        precondition(state.lastStatus == nil)
        print("PASS: waveform creation failures are distinct from rejected submissions")

        health.reset()
        DispatchQueue.concurrentPerform(iterations: 2_000) { _ in
            precondition(health.recordSubmission(0))
            _ = health.snapshot()
        }
        state = health.snapshot()
        precondition(state.attempts == 2_000 && state.successful == 2_000 && state.failure == nil)
        print("PASS: concurrent submissions and snapshots keep exact counters")
    }
}
