import AppKit
import Darwin
import Foundation

@main
private enum DockAppItemAcceptanceFixture {
    static func main() {
        guard CommandLine.arguments.dropFirst().elementsEqual(["--synthetic-app"]) else {
            fputs("This executable is a synthetic regular-app fixture only.\n", stderr)
            exit(2)
        }
        let environment = ProcessInfo.processInfo.environment
        guard environment["MACCONTROL_RUN_DOCK_APP_ITEM_ACCEPTANCE"] == "1",
              environment["MACCONTROL_DOCK_APP_ITEM_USER_IDLE"] == "1" else {
            fputs("Exact Dock acceptance opt-in and idle attestation are required.\n", stderr)
            exit(2)
        }
        let application = NSApplication.shared
        guard application.activationPolicy() == .regular || application.setActivationPolicy(.regular) else {
            fputs("Could not register the synthetic fixture as a regular app.\n", stderr)
            exit(2)
        }
        application.finishLaunching()
        print("READY", terminator: "\n")
        fflush(stdout)
        application.run()
    }
}
