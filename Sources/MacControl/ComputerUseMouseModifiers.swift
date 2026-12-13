import CoreGraphics

enum ComputerUseMouseModifiers {
    static let supportedNames = ["cmd", "shift", "alt", "ctrl"]

    static func flags(for names: [String]) -> CGEventFlags? {
        guard names.count <= supportedNames.count,
              Set(names).count == names.count,
              names.allSatisfy(supportedNames.contains) else { return nil }

        var flags: CGEventFlags = []
        for name in names {
            switch name {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            default: return nil
            }
        }
        return flags
    }
}
