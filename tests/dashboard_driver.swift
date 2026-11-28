// Test-only executable: the actual production dashboard launches this stub in
// place of the Mac haptic engine. Never included in the application build.
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main
struct DashboardTestDriver {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("--dashboard-child") {
            let encoded = try! JSONEncoder().encode(arguments)
            print("CHILD-ARGUMENTS " + String(data: encoded, encoding: .utf8)!)
            print("CHILD-PGRP \(getpgrp()) FOREGROUND \(tcgetpgrp(STDIN_FILENO))")
            fflush(stdout)
            if arguments.starts(with: ["--mode", "heartbeat"]) {
                print("CHILD-INPUT-READY"); fflush(stdout)
                print("CHILD-INPUT \(readLine() ?? "EOF")")
            }
            if arguments.first == "--diagnose" {
                print("DIAGNOSTIC-REPORT test device status"); fflush(stdout)
            }
            if arguments.starts(with: ["--mode", "rap"]) { exit(7) }
            exit(0)
        }
        guard let support = ProcessInfo.processInfo.environment["NOSPEAKER_DASHBOARD_TEST_HOME"] else {
            fputs("Set NOSPEAKER_DASHBOARD_TEST_HOME to a temporary directory.\n", stderr)
            exit(2)
        }
        func value(_ option: String) -> String? {
            guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        let result = runDashboard(plain: arguments.contains("--plain"), initialVoice: value("--voice"),
            initialExternal: arguments.contains("--external"), initialStrength: Float(value("--strength") ?? "1") ?? 1,
            initialLoop: arguments.contains("--loop"), initialDark: !arguments.contains("--light"),
            explicitOptions: Set(arguments.filter { $0.hasPrefix("--") }), supportRoot: URL(fileURLWithPath: support))
        print("DASHBOARD-EXIT \(result)")
    }
}
