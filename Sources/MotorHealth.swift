import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Driver submissions are observable; sound and physical movement are not.
/// Keep the counters separate so a rejected request never appears as playback.
final class MotorHealth {
    struct Snapshot {
        var attempts = 0
        var successful = 0
        var rejected = 0
        var creationFailures = 0
        var consecutiveFailures = 0
        var lastStatus: Int32?
        var lastError: String?
        var failure: String?
    }

    private let lock = NSLock()
    private var state = Snapshot()
    private let failureLimit = 8

    var failure: String? { snapshot().failure }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        state = Snapshot()
    }

    @discardableResult
    func recordSubmission(_ status: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        state.attempts += 1
        state.lastStatus = status
        if status == 0 {
            state.successful += 1
            state.consecutiveFailures = 0
            return true
        }
        state.rejected += 1
        state.consecutiveFailures += 1
        state.lastError = motorStatusDescription(status)
        stopIfUnavailable()
        return false
    }

    func recordCreationFailure() {
        lock.lock(); defer { lock.unlock() }
        state.attempts += 1
        state.creationFailures += 1
        state.consecutiveFailures += 1
        state.lastError = "macOS could not create a trackpad waveform"
        stopIfUnavailable()
    }

    private func stopIfUnavailable() {
        guard state.failure == nil, state.consecutiveFailures >= failureLimit else { return }
        state.failure = "Trackpad playback stopped after \(state.consecutiveFailures) consecutive driver failures. " +
            (state.lastError ?? "The motor did not accept the requests.") +
            ". Run ./touchspeaker --diagnose for the device status."
    }
}

let motorHealth = MotorHealth()

func motorStatusDescription(_ status: Int32) -> String {
    let code = String(format: "0x%08X", UInt32(bitPattern: status))
    if status == 0 { return code + " (success)" }
    #if canImport(Darwin)
    if let message = mach_error_string(status) {
        return code + " (" + String(cString: message) + ")"
    }
    #endif
    return code
}
