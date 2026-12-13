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

        let rightClickPlan = ComputerUseMouseModifiers.rightClickEventPlan(modifierFlags: combined!)
        precondition(rightClickPlan.map(\.type) == [.rightMouseDown, .rightMouseUp],
                     "right click must retain one down followed by one up")
        precondition(rightClickPlan.allSatisfy { $0.modifierFlags == combined },
                     "right mouse down and up must carry the same combined modifier flags")
        let unmodifiedRightClick = ComputerUseMouseModifiers.rightClickEventPlan(modifierFlags: [])
        precondition(unmodifiedRightClick.allSatisfy { $0.modifierFlags == [] },
                     "omitted right-click modifiers must preserve empty event flags")

        let middleClickPlan = ComputerUseMouseModifiers.middleClickEventPlan(modifierFlags: combined!)
        precondition(middleClickPlan.map(\.type) == [.otherMouseDown, .otherMouseUp],
                     "middle click must retain one center-button down followed by one up")
        precondition(middleClickPlan.allSatisfy { $0.modifierFlags == combined },
                     "middle mouse down and up must carry the same combined modifier flags")
        let unmodifiedMiddleClick = ComputerUseMouseModifiers.middleClickEventPlan(modifierFlags: [])
        precondition(unmodifiedMiddleClick.allSatisfy { $0.modifierFlags == [] },
                     "omitted middle-click modifiers must preserve empty event flags")

        let tripleClickPlan = ComputerUseMouseModifiers.tripleClickEventPlan(modifierFlags: combined!)
        precondition(tripleClickPlan.map(\.type) == [
            .leftMouseDown, .leftMouseUp,
            .leftMouseDown, .leftMouseUp,
            .leftMouseDown, .leftMouseUp,
        ], "triple click must preserve three ordered left-button down/up pairs")
        precondition(tripleClickPlan.map(\.clickCount) == [1, 1, 2, 2, 3, 3],
                     "triple click pairs must carry click states one, two, and three")
        precondition(tripleClickPlan.allSatisfy { $0.modifierFlags == combined },
                     "all three triple-click pairs must carry the same modifiers")
        let unmodifiedTripleClick = ComputerUseMouseModifiers.tripleClickEventPlan(modifierFlags: [])
        precondition(unmodifiedTripleClick.allSatisfy { $0.modifierFlags == [] },
                     "omitted triple-click modifiers must preserve empty event flags")

        let backgroundScroll = ComputerUseMouseModifiers.scrollEventPlan(
            background: true, modifiers: ["cmd", "shift", "alt", "ctrl"]
        )
        precondition(backgroundScroll == ComputerUseScrollEventPlan(
            route: .backgroundWindow,
            modifierFlags: [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        ), "background window-numbered scroll must preserve all modifier flags")
        let visibleScroll = ComputerUseMouseModifiers.scrollEventPlan(
            background: false, modifiers: ["cmd", "shift", "alt", "ctrl"]
        )
        precondition(visibleScroll == ComputerUseScrollEventPlan(
            route: .visibleDesktop,
            modifierFlags: [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        ), "visible desktop scroll must preserve the same modifier flags")
        precondition(ComputerUseMouseModifiers.scrollEventPlan(background: true, modifiers: []) ==
                     ComputerUseScrollEventPlan(route: .backgroundWindow, modifierFlags: []),
                     "unmodified background scroll must preserve empty flags")
        precondition(ComputerUseMouseModifiers.scrollEventPlan(background: false, modifiers: []) ==
                     ComputerUseScrollEventPlan(route: .visibleDesktop, modifierFlags: []),
                     "unmodified visible scroll must preserve empty flags")
        precondition(ComputerUseMouseModifiers.scrollEventPlan(background: true, modifiers: ["shift", "shift"]) == nil,
                     "scroll plan must reject duplicate modifiers")
        precondition(ComputerUseMouseModifiers.scrollEventPlan(background: false, modifiers: ["capslock"]) == nil,
                     "scroll plan must reject unknown modifiers")

        print("Computer-use mouse modifier flag tests passed")
    }
}
