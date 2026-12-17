import AppKit
import ApplicationServices
import CoreFoundation
import Dispatch
import Foundation

/// Reads only the public app-scoped NSAccessibilityExtrasMenuBarAttribute tree.
/// This deliberately has no calls to activate an app, open a menu, or perform an AX action.
struct MenuBarExtraAXReader: MenuBarExtraSnapshotReader {
    private let maximumItems = MenuBarExtraDiscovery.maximumItems
    private let maximumReadDurationNanoseconds: UInt64 = 5_000_000_000

    func snapshot(for owner: MenuBarExtraProcessIdentity) -> MenuBarExtraSnapshot {
        guard owner.pid > 0,
              let app = NSRunningApplication(processIdentifier: pid_t(owner.pid)),
              !app.isTerminated,
              app.bundleIdentifier == owner.bundleIdentifier,
              let start = processStartTime(pid_t(owner.pid)),
              Int64(start.tv_sec) == owner.processStartSeconds,
              start.tv_usec == owner.processStartMicroseconds else {
            return unavailable(.failed)
        }

        let deadline = ReadDeadline(maximumDurationNanoseconds: maximumReadDurationNanoseconds)
        let appElement = AXUIElementCreateApplication(pid_t(owner.pid))
        guard deadline.setMessagingTimeout(for: appElement) else { return unavailable(.failed) }
        var extrasValue: CFTypeRef?
        let extrasAttribute = NSAccessibility.Attribute.extrasMenuBar.rawValue as CFString
        switch AXUIElementCopyAttributeValue(appElement, extrasAttribute, &extrasValue) {
        case .success:
            guard let extrasValue, CFGetTypeID(extrasValue) == AXUIElementGetTypeID() else {
                return unavailable(.malformed)
            }
            let extras = extrasValue as! AXUIElement
            guard deadline.setMessagingTimeout(for: extras) else { return unavailable(.failed) }
            let rootPID = Self.processID(of: extras)
            let rootOwner = rootPID.map { Self.identity(owner, pid: $0) }
            let role = Self.requiredString(extras, attribute: kAXRoleAttribute as CFString,
                                           deadline: deadline)
            let children = Self.children(of: extras, owner: owner,
                                         maximum: maximumItems,
                                         deadline: deadline)
            guard Self.processIdentityStillMatches(owner) else { return unavailable(.failed) }
            return MenuBarExtraSnapshot(extrasMenuBar: .value(MenuBarExtraRootObservation(
                owner: rootOwner, role: role, children: children)))
        case .noValue:
            return unavailable(.missing)
        case .attributeUnsupported:
            return unavailable(.unsupported)
        default:
            return unavailable(.failed)
        }
    }

    private func unavailable(_ state: MenuBarExtraRootRead) -> MenuBarExtraSnapshot {
        MenuBarExtraSnapshot(extrasMenuBar: state)
    }

    private static func processIdentityStillMatches(_ owner: MenuBarExtraProcessIdentity) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid_t(owner.pid)),
              !app.isTerminated,
              app.bundleIdentifier == owner.bundleIdentifier,
              let start = processStartTime(pid_t(owner.pid)) else { return false }
        return Int64(start.tv_sec) == owner.processStartSeconds
            && start.tv_usec == owner.processStartMicroseconds
    }

    private static func identity(_ owner: MenuBarExtraProcessIdentity, pid: pid_t)
        -> MenuBarExtraProcessIdentity {
        MenuBarExtraProcessIdentity(bundleIdentifier: owner.bundleIdentifier,
                                    pid: Int32(pid),
                                    processStartSeconds: owner.processStartSeconds,
                                    processStartMicroseconds: owner.processStartMicroseconds)
    }

    private static func processID(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    private static func children(of root: AXUIElement,
                                 owner: MenuBarExtraProcessIdentity,
                                 maximum: Int,
                                 deadline: ReadDeadline) -> MenuBarExtraChildrenRead {
        guard deadline.setMessagingTimeout(for: root) else { return .failed }
        var count: CFIndex = 0
        switch AXUIElementGetAttributeValueCount(root, kAXChildrenAttribute as CFString, &count) {
        case .success: break
        case .attributeUnsupported, .noValue: return .unsupported
        default: return .failed
        }
        guard count >= 0 else { return .failed }
        guard count <= maximum else { return .exceededLimit }
        guard count > 0 else { return .complete([]) }

        var values: CFArray?
        guard AXUIElementCopyAttributeValues(root, kAXChildrenAttribute as CFString,
                                             0, count, &values) == .success,
              let values, CFArrayGetCount(values) == count else { return .incomplete }
        let rawItems = values as [AnyObject]
        var elements: [AXUIElement] = []
        elements.reserveCapacity(rawItems.count)
        for raw in rawItems {
            guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { return .incomplete }
            let element = raw as! AXUIElement
            guard !elements.contains(where: { CFEqual($0, element) }) else { return .incomplete }
            elements.append(element)
        }

        var observations: [MenuBarExtraItemObservation] = []
        observations.reserveCapacity(elements.count)
        for element in elements {
            guard deadline.setMessagingTimeout(for: element) else { return .incomplete }
            let itemOwner = processID(of: element).map { identity(owner, pid: $0) }
            let role = requiredString(element, attribute: kAXRoleAttribute as CFString,
                                      deadline: deadline)
            let label = label(element, deadline: deadline)
            observations.append(MenuBarExtraItemObservation(owner: itemOwner,
                                                           role: role,
                                                           label: label))
        }
        return .complete(observations)
    }

    private static func requiredString(_ element: AXUIElement,
                                       attribute: CFString,
                                       deadline: ReadDeadline) -> MenuBarExtraRequiredStringRead {
        guard deadline.setMessagingTimeout(for: element) else { return .failed }
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute, &value) {
        case .success:
            guard let value, let string = value as? String else { return .malformed }
            return .value(string)
        case .noValue: return .missing
        case .attributeUnsupported: return .unsupported
        default: return .failed
        }
    }

    private static func label(_ element: AXUIElement, deadline: ReadDeadline) -> MenuBarExtraLabelRead {
        switch optionalString(element, attribute: kAXTitleAttribute as CFString, deadline: deadline) {
        case .value(let value): return .value(value)
        case .failed, .malformed: return .failed
        case .missing, .unsupported:
            switch optionalString(element, attribute: kAXDescriptionAttribute as CFString, deadline: deadline) {
            case .value(let value): return .value(value)
            case .missing: return .missing
            case .unsupported: return .unsupported
            case .failed, .malformed: return .failed
            }
        }
    }

    private enum OptionalStringRead {
        case value(String)
        case missing
        case unsupported
        case failed
        case malformed
    }

    private static func optionalString(_ element: AXUIElement,
                                       attribute: CFString,
                                       deadline: ReadDeadline) -> OptionalStringRead {
        guard deadline.setMessagingTimeout(for: element) else { return .failed }
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute, &value) {
        case .success:
            guard let value, let string = value as? String else { return .malformed }
            return .value(string)
        case .noValue: return .missing
        case .attributeUnsupported: return .unsupported
        default: return .failed
        }
    }

    private struct ReadDeadline {
        private let expiresAt: UInt64

        init(maximumDurationNanoseconds: UInt64) {
            let now = DispatchTime.now().uptimeNanoseconds
            let (end, overflow) = now.addingReportingOverflow(maximumDurationNanoseconds)
            expiresAt = overflow ? UInt64.max : end
        }

        func setMessagingTimeout(for element: AXUIElement) -> Bool {
            let now = DispatchTime.now().uptimeNanoseconds
            guard expiresAt > now else { return false }
            let remaining = Float(Double(expiresAt - now) / 1_000_000_000)
            return MenuBarExtraAXReadPolicy.acceptsMessagingTimeoutResult(
                AXUIElementSetMessagingTimeout(element, min(1, remaining)))
        }
    }
}
