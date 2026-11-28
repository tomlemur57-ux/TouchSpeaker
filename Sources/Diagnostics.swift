import Foundation
#if canImport(Darwin)
import Darwin
#endif

#if os(macOS)
/// Inspects capability and opens/closes actuator handles. It never submits a
/// vibration, changes trackpad settings, or starts a touch stream.
func runDiagnostics() -> Int32 {
    print("\nTouchSpeaker / Trackpad diagnostics\n")
    print("Version: \(CommandOptions.appVersion)")
    print("Mac: \(macModel())")
    print("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
    #if arch(arm64)
    print("Process architecture: Apple Silicon (arm64)")
    #elseif arch(x86_64)
    print("Process architecture: Intel (x86_64)")
    #else
    print("Process architecture: unsupported")
    #endif
    print("Requested output: \(preferExternal ? "external trackpad only" : "automatic; built-in preferred")")
    if geteuid() == 0 { print("Speech: running as root; use your normal account for macOS voices.") }
    print("MultitouchSupport: \(mt == nil ? "unavailable" : "loaded")\n")

    let required = [
        ("MTDeviceCreateList", createList != nil),
        ("MTDeviceGetDeviceID", getID != nil),
        ("MTActuatorCreateFromDeviceID", actuatorCreate != nil),
        ("MTActuatorOpen", actuatorOpen != nil),
        ("MTActuatorClose", actuatorClose != nil),
        ("MTActuationCreateFromDictionary", actuationCreate != nil),
        ("MTActuationActuate", actuationPlay != nil)
    ]
    let optional = [
        ("MTDeviceIsBuiltIn", isBuiltIn != nil),
        ("MTRegisterContactFrameCallback", registerCallback != nil),
        ("MTUnregisterContactFrameCallback", unregisterCallback != nil),
        ("MTDeviceStart", deviceStart != nil),
        ("MTDeviceStop", deviceStop != nil)
    ]
    for (name, available) in required { print("  \(available ? "OK     " : "MISSING")  \(name)") }
    for (name, available) in optional { print("  \(available ? "OK     " : "MISSING")  \(name) (touch or output selection)") }
    guard let createList, let getID, let actuatorCreate, let actuatorOpen, let actuatorClose else {
        print("\nCannot inspect motors: a required device function is missing.\n")
        return 1
    }
    guard let devices = createList()?.takeRetainedValue(), CFArrayGetCount(devices) > 0 else {
        print("\nNo trackpad was found. Connect a Force Touch trackpad and try again.\n")
        return 1
    }
    print("\nDevices: \(CFArrayGetCount(devices))")
    var available = 0
    for index in 0..<CFArrayGetCount(devices) {
        guard let raw = CFArrayGetValueAtIndex(devices, index) else { continue }
        let device = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        let idStatus = getID(device, &id)
        guard idStatus == 0 else {
            print("  Device \(index + 1): cannot read ID — \(motorStatusDescription(idStatus))")
            continue
        }
        let builtIn = isBuiltIn?(device)
        let kind = builtIn.map { $0 ? "built-in" : "external" } ?? "location unknown"
        print("  Device \(index + 1): \(kind), ID \(String(format: "0x%016llX", id))")
        guard let actuator = actuatorCreate(id)?.takeRetainedValue() else {
            print("    Haptic actuator: unavailable (no Force Touch motor or unsupported driver)")
            continue
        }
        let status = actuatorOpen(actuator, 0)
        print("    Open: \(motorStatusDescription(status))")
        if status == 0 {
            if !preferExternal || builtIn == false { available += 1 }
            let closeStatus = actuatorClose(actuator)
            print("    Close: \(motorStatusDescription(closeStatus))")
        }
    }
    let canSubmit = available > 0 && required.allSatisfy { $0.1 }
    print(canSubmit ? "\nA motor is available for the selected output." : "\nNo usable motor is available for the selected output.")
    print("No vibration was sent. Use Settings → Trackpad diagnostics → 1 kHz sound test to check the sound.\n")
    return canSubmit ? 0 : 1
}
#endif
