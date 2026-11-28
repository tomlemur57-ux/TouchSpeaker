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
            if arguments.contains("heartbeat") {
                print("CHILD-INPUT-READY"); fflush(stdout)
                print("CHILD-INPUT \(readLine() ?? "EOF")")
            }
            if arguments.contains("rap") { exit(7) }
            exit(0)
        }
        guard let support = ProcessInfo.processInfo.environment["NOSPEAKER_DASHBOARD_TEST_HOME"] else {
            fputs("Set NOSPEAKER_DASHBOARD_TEST_HOME to a temporary directory.\n", stderr)
            exit(2)
        }
        let result = runDashboard(plain: arguments.contains("--plain"), initialVoice: nil,
            initialExternal: false, initialStrength: 0.7, supportRoot: URL(fileURLWithPath: support))
        print("DASHBOARD-EXIT \(result)")
    }
}
