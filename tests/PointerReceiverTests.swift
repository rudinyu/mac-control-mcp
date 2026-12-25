// Unit tests for what a pointer action's result says it acted on. Built with Sources/MacControl/PointerReceiver.swift
// by scripts/ci.sh.

import Foundation

private var failures = 0

private func check(_ name: String, _ result: PointerReceiver, app: String, window: String?, place: String) {
    if result == PointerReceiver(app: app, window: window, place: place) {
        print("ok   \(name)")
    } else {
        failures += 1
        print("FAIL \(name)\n     \(result)")
    }
}

@main
private enum PointerReceiverTests {
    static func main() {
        check("without app, the app and window under the point are reported",
              .resolve(named: nil, pointed: .init(app: "Behind", window: "Back window")),
              app: "Behind", window: "Back window", place: " over Behind")
        check("a window without a title is not replaced by another window's title",
              .resolve(named: nil, pointed: .init(app: "Behind", window: nil)),
              app: "Behind", window: nil, place: " over Behind")
        check("a named app is reported with the window under the point",
              .resolve(named: "Front", pointed: .init(app: "Front", window: "Second window")),
              app: "Front", window: "Second window", place: " in Front")
        for pointed in [nil, PointerReceiver.Pointed(app: nil, window: "Orphan")] {
            check("an unidentified receiver is not guessed", .resolve(named: nil, pointed: pointed),
                  app: "unknown", window: nil, place: ", but the app under the pointer could not be identified")
        }
        if failures > 0 {
            print("\(failures) pointer receiver test(s) failed")
            exit(1)
        }
        print("All pointer receiver tests passed")
    }
}
