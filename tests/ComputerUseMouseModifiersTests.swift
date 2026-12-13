import CoreGraphics
import Foundation

@main
struct ComputerUseMouseModifiersTests {
    static func main() {
        let cases: [(String, CGEventFlags)] = [
            ("cmd", .maskCommand),
            ("shift", .maskShift),
            ("alt", .maskAlternate),
            ("ctrl", .maskControl),
        ]
        for (name, expected) in cases {
            precondition(ComputerUseMouseModifiers.flags(for: [name]) == expected,
                         "\(name) must map to its CGEventFlags mask")
        }

        let combined = ComputerUseMouseModifiers.flags(for: ["cmd", "shift", "alt", "ctrl"])
        precondition(combined == [.maskCommand, .maskShift, .maskAlternate, .maskControl],
                     "all supported mouse modifiers must combine into the same event flag mask")
        precondition(ComputerUseMouseModifiers.flags(for: []) == [],
                     "omitting modifiers must preserve unmodified click behavior")
        precondition(ComputerUseMouseModifiers.flags(for: ["shift", "shift"]) == nil,
                     "duplicate modifiers must be rejected")
        precondition(ComputerUseMouseModifiers.flags(for: ["fn"]) == nil,
                     "unknown modifiers must be rejected")
        precondition(ComputerUseMouseModifiers.flags(for: ["Shift"]) == nil,
                     "modifier names are exact and case-sensitive")

        print("Computer-use mouse modifier flag tests passed")
    }
}
