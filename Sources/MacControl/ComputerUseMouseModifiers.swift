import CoreGraphics

struct ComputerUseMouseEventPlan: Equatable {
    let type: CGEventType
    let modifierFlags: CGEventFlags
    let clickCount: Int64

    init(type: CGEventType, modifierFlags: CGEventFlags, clickCount: Int64 = 1) {
        self.type = type
        self.modifierFlags = modifierFlags
        self.clickCount = clickCount
    }
}

enum ComputerUseScrollEventRoute: Equatable {
    case backgroundWindow
    case visibleDesktop
}

struct ComputerUseScrollEventPlan: Equatable {
    let route: ComputerUseScrollEventRoute
    let modifierFlags: CGEventFlags
}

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

    static func rightClickEventPlan(modifierFlags: CGEventFlags) -> [ComputerUseMouseEventPlan] {
        [
            ComputerUseMouseEventPlan(type: .rightMouseDown, modifierFlags: modifierFlags),
            ComputerUseMouseEventPlan(type: .rightMouseUp, modifierFlags: modifierFlags),
        ]
    }

    static func middleClickEventPlan(modifierFlags: CGEventFlags) -> [ComputerUseMouseEventPlan] {
        [
            ComputerUseMouseEventPlan(type: .otherMouseDown, modifierFlags: modifierFlags),
            ComputerUseMouseEventPlan(type: .otherMouseUp, modifierFlags: modifierFlags),
        ]
    }

    static func tripleClickEventPlan(modifierFlags: CGEventFlags) -> [ComputerUseMouseEventPlan] {
        (1...3).flatMap { clickCount in
            let clickState = Int64(clickCount)
            return [
                ComputerUseMouseEventPlan(type: .leftMouseDown, modifierFlags: modifierFlags, clickCount: clickState),
                ComputerUseMouseEventPlan(type: .leftMouseUp, modifierFlags: modifierFlags, clickCount: clickState),
            ]
        }
    }

    static func scrollEventPlan(background: Bool, modifiers: [String]) -> ComputerUseScrollEventPlan? {
        guard let modifierFlags = flags(for: modifiers) else { return nil }
        return ComputerUseScrollEventPlan(
            route: background ? .backgroundWindow : .visibleDesktop,
            modifierFlags: modifierFlags
        )
    }
}
