import AppKit
import ApplicationServices
import CoreFoundation
import Dispatch
import Foundation

/// Reads only the Dock process's direct AXList and that list's direct children. It never
/// traverses an app's own UI or invokes an AX action.
struct DockApplicationItemAXReader: DockApplicationItemSnapshotReader {
    private let maximumReadDurationNanoseconds: UInt64 = 5_000_000_000

    func snapshot() -> DockApplicationItemSnapshot {
        guard let owner = dockProcessIdentity() else { return .init(root: .failed) }
        let deadline = ReadDeadline(maximumDurationNanoseconds: maximumReadDurationNanoseconds)
        let root = AXUIElementCreateApplication(pid_t(owner.pid))
        guard deadline.setMessagingTimeout(for: root) else { return .init(root: .failed) }

        let rootRole = string(root, attribute: kAXRoleAttribute as CFString, deadline: deadline)
        guard case .complete(let firstRootChildren) = children(
            of: root, maximum: DockApplicationItemDiscovery.maximumRootChildren, deadline: deadline) else {
            return .init(root: .value(DockApplicationItemRootObservation(
                owner: owner, role: rootRole, children: .incomplete)))
        }

        var rootChildren: [DockApplicationItemRootChildObservation] = []
        rootChildren.reserveCapacity(firstRootChildren.count)
        for child in firstRootChildren {
            guard deadline.setMessagingTimeout(for: child) else { return .init(root: .failed) }
            let childOwner = processIdentity(of: child, expected: owner)
            let role = string(child, attribute: kAXRoleAttribute as CFString, deadline: deadline)
            guard role == string(child, attribute: kAXRoleAttribute as CFString, deadline: deadline) else {
                return .init(root: .value(DockApplicationItemRootObservation(
                    owner: owner, role: rootRole, children: .incomplete)))
            }

            let listChildren: DockApplicationItemChildrenRead?
            if role == .value(kAXListRole as String) {
                listChildren = applicationItems(in: child, owner: owner, deadline: deadline)
            } else {
                listChildren = nil
            }
            rootChildren.append(DockApplicationItemRootChildObservation(
                owner: childOwner, role: role, listChildren: listChildren))
        }

        guard case .complete(let finalRootChildren) = children(
            of: root, maximum: DockApplicationItemDiscovery.maximumRootChildren, deadline: deadline),
              sameElements(firstRootChildren, finalRootChildren),
              rootRole == string(root, attribute: kAXRoleAttribute as CFString, deadline: deadline),
              processIdentityStillMatches(owner) else {
            return .init(root: .value(DockApplicationItemRootObservation(
                owner: owner, role: rootRole, children: .incomplete)))
        }

        return DockApplicationItemSnapshot(root: .value(DockApplicationItemRootObservation(
            owner: owner, role: rootRole, children: .complete(rootChildren))))
    }

    private func applicationItems(in list: AXUIElement,
                                  owner: DockApplicationItemProcessIdentity,
                                  deadline: ReadDeadline) -> DockApplicationItemChildrenRead {
        guard deadline.setMessagingTimeout(for: list) else { return .failed }
        guard case .complete(let firstItems) = children(
            of: list, maximum: DockApplicationItemDiscovery.maximumItems, deadline: deadline) else {
            return .incomplete
        }

        var observations: [DockApplicationItemObservation] = []
        observations.reserveCapacity(firstItems.count)
        for item in firstItems {
            guard deadline.setMessagingTimeout(for: item) else { return .incomplete }
            let itemOwner = processIdentity(of: item, expected: owner)
            let role = string(item, attribute: kAXRoleAttribute as CFString, deadline: deadline)
            guard role == string(item, attribute: kAXRoleAttribute as CFString, deadline: deadline) else {
                return .incomplete
            }
            guard role == .value(kAXDockItemRole as String) else {
                observations.append(DockApplicationItemObservation(
                    owner: itemOwner, role: role, subrole: .notRequested,
                    title: .notRequested, isRunning: .notRequested))
                continue
            }

            let subrole = string(item, attribute: kAXSubroleAttribute as CFString, deadline: deadline)
            guard subrole == string(item, attribute: kAXSubroleAttribute as CFString, deadline: deadline) else {
                return .incomplete
            }
            if subrole == .value(kAXApplicationDockItemSubrole as String) {
                let title = string(item, attribute: kAXTitleAttribute as CFString, deadline: deadline)
                let running = boolean(item, attribute: kAXIsApplicationRunningAttribute as CFString,
                                      deadline: deadline)
                guard title == string(item, attribute: kAXTitleAttribute as CFString, deadline: deadline),
                      running == boolean(item, attribute: kAXIsApplicationRunningAttribute as CFString,
                                        deadline: deadline) else { return .incomplete }
                observations.append(DockApplicationItemObservation(
                    owner: itemOwner, role: role, subrole: subrole,
                    title: title, isRunning: running))
            } else {
                observations.append(DockApplicationItemObservation(
                    owner: itemOwner, role: role, subrole: subrole,
                    title: .notRequested, isRunning: .notRequested))
            }
        }

        guard case .complete(let finalItems) = children(
            of: list, maximum: DockApplicationItemDiscovery.maximumItems, deadline: deadline),
              sameElements(firstItems, finalItems),
              processIdentityStillMatches(owner) else { return .incomplete }
        return .complete(observations)
    }

    private func children(of element: AXUIElement, maximum: Int,
                          deadline: ReadDeadline) -> DirectChildrenRead {
        guard deadline.setMessagingTimeout(for: element) else { return .failed }
        var initialCount: CFIndex = 0
        switch AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &initialCount) {
        case .success: break
        case .attributeUnsupported, .noValue: return .unsupported
        default: return .failed
        }
        guard initialCount >= 0 else { return .failed }
        guard initialCount <= maximum else { return .exceededLimit }
        guard let first = copyChildren(element, count: initialCount, deadline: deadline) else { return .incomplete }

        var middleCount: CFIndex = -1
        guard AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString,
                                                &middleCount) == .success,
              middleCount == initialCount,
              let second = copyChildren(element, count: initialCount, deadline: deadline) else {
            return .incomplete
        }
        var finalCount: CFIndex = -1
        guard AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString,
                                                &finalCount) == .success,
              finalCount == initialCount, sameElements(first, second) else { return .incomplete }
        return .complete(second)
    }

    private func copyChildren(_ element: AXUIElement, count: CFIndex,
                              deadline: ReadDeadline) -> [AXUIElement]? {
        guard deadline.setMessagingTimeout(for: element) else { return nil }
        if count == 0 { return [] }
        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString,
                                             0, count, &raw) == .success,
              let raw, CFArrayGetCount(raw) == count else { return nil }
        let values = raw as [AnyObject]
        var elements: [AXUIElement] = []
        elements.reserveCapacity(values.count)
        for value in values {
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            let child = value as! AXUIElement
            guard !elements.contains(where: { CFEqual($0, child) }) else { return nil }
            elements.append(child)
        }
        return elements
    }

    private func string(_ element: AXUIElement, attribute: CFString,
                        deadline: ReadDeadline) -> DockApplicationItemStringRead {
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

    private func boolean(_ element: AXUIElement, attribute: CFString,
                         deadline: ReadDeadline) -> DockApplicationItemBooleanRead {
        guard deadline.setMessagingTimeout(for: element) else { return .failed }
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute, &value) {
        case .success:
            guard let value, let number = value as? NSNumber,
                  CFGetTypeID(number) == CFBooleanGetTypeID() else { return .malformed }
            return .value(number.boolValue)
        case .noValue: return .missing
        case .attributeUnsupported: return .unsupported
        default: return .failed
        }
    }

    private func dockProcessIdentity() -> DockApplicationItemProcessIdentity? {
        let applications = NSRunningApplication.runningApplications(
            withBundleIdentifier: DockApplicationItemDiscovery.dockBundleIdentifier)
            .filter { !$0.isTerminated && $0.bundleIdentifier == DockApplicationItemDiscovery.dockBundleIdentifier }
        guard applications.count == 1, let application = applications.first,
              application.processIdentifier > 0,
              let start = processStartTime(application.processIdentifier) else { return nil }
        return DockApplicationItemProcessIdentity(
            bundleIdentifier: DockApplicationItemDiscovery.dockBundleIdentifier,
            pid: Int32(application.processIdentifier),
            processStartSeconds: Int64(start.tv_sec),
            processStartMicroseconds: start.tv_usec)
    }

    private func processIdentity(of element: AXUIElement,
                                 expected: DockApplicationItemProcessIdentity)
        -> DockApplicationItemProcessIdentity? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }
        return DockApplicationItemProcessIdentity(
            bundleIdentifier: expected.bundleIdentifier, pid: Int32(pid),
            processStartSeconds: expected.processStartSeconds,
            processStartMicroseconds: expected.processStartMicroseconds)
    }

    private func processIdentityStillMatches(_ expected: DockApplicationItemProcessIdentity) -> Bool {
        guard let application = NSRunningApplication(processIdentifier: pid_t(expected.pid)),
              !application.isTerminated,
              application.bundleIdentifier == expected.bundleIdentifier,
              let start = processStartTime(pid_t(expected.pid)) else { return false }
        return Int64(start.tv_sec) == expected.processStartSeconds
            && start.tv_usec == expected.processStartMicroseconds
    }

    private func sameElements(_ lhs: [AXUIElement], _ rhs: [AXUIElement]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { CFEqual($0.0, $0.1) }
    }

    private enum DirectChildrenRead {
        case complete([AXUIElement])
        case unsupported
        case failed
        case incomplete
        case exceededLimit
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
            return AXUIElementSetMessagingTimeout(element, min(1, remaining)) == .success
        }
    }
}
