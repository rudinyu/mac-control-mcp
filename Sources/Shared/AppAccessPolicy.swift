import Foundation
import CoreFoundation

/// JSONSerialization discards duplicate object keys. This bounded lexical pass rejects them first,
/// including keys whose escape sequences decode to the same string.
private struct AppAccessPolicyJSONScanner {
    private static let maximumDepth = 64
    private let bytes: [UInt8]
    private var offset = 0

    init(data: Data) {
        bytes = Array(data)
    }

    mutating func hasUniqueObjectKeys() -> Bool {
        skipWhitespace()
        guard scanValue(depth: 0) else { return false }
        skipWhitespace()
        return offset == bytes.count
    }

    private mutating func scanValue(depth: Int) -> Bool {
        skipWhitespace()
        guard offset < bytes.count else { return false }
        switch bytes[offset] {
        case 0x7B: return scanObject(depth: depth)
        case 0x5B: return scanArray(depth: depth)
        case 0x22: return scanString() != nil
        case 0x74: return scanLiteral("true")
        case 0x66: return scanLiteral("false")
        case 0x6E: return scanLiteral("null")
        case 0x2D, 0x30...0x39: return scanNumber()
        default: return false
        }
    }

    private mutating func scanObject(depth: Int) -> Bool {
        guard depth < Self.maximumDepth else { return false }
        offset += 1
        skipWhitespace()
        if consume(0x7D) { return true }

        var keys: Set<String> = []
        while let key = scanString() {
            guard keys.insert(key).inserted else { return false }
            skipWhitespace()
            guard consume(0x3A), scanValue(depth: depth + 1) else { return false }
            skipWhitespace()
            if consume(0x7D) { return true }
            guard consume(0x2C) else { return false }
            skipWhitespace()
        }
        return false
    }

    private mutating func scanArray(depth: Int) -> Bool {
        guard depth < Self.maximumDepth else { return false }
        offset += 1
        skipWhitespace()
        if consume(0x5D) { return true }
        while scanValue(depth: depth + 1) {
            skipWhitespace()
            if consume(0x5D) { return true }
            guard consume(0x2C) else { return false }
            skipWhitespace()
        }
        return false
    }

    private mutating func scanString() -> String? {
        guard consume(0x22) else { return nil }
        let start = offset - 1
        var escaped = false
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            if escaped {
                escaped = false
            } else if byte == 0x5C {
                escaped = true
            } else if byte == 0x22 {
                let encodedString = Data(bytes[start..<offset])
                return try? JSONDecoder().decode(String.self, from: encodedString)
            } else if byte < 0x20 {
                return nil
            }
        }
        return nil
    }

    private mutating func scanNumber() -> Bool {
        let start = offset
        while offset < bytes.count {
            switch bytes[offset] {
            case 0x2B, 0x2D, 0x2E, 0x30...0x39, 0x45, 0x65:
                offset += 1
            default:
                return offset > start
            }
        }
        return offset > start
    }

    private mutating func scanLiteral(_ value: String) -> Bool {
        let literal = Array(value.utf8)
        guard offset + literal.count <= bytes.count,
              bytes[offset..<(offset + literal.count)].elementsEqual(literal) else { return false }
        offset += literal.count
        return true
    }

    private mutating func skipWhitespace() {
        while offset < bytes.count {
            switch bytes[offset] {
            case 0x20, 0x09, 0x0A, 0x0D: offset += 1
            default: return
            }
        }
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard offset < bytes.count, bytes[offset] == byte else { return false }
        offset += 1
        return true
    }
}

enum AppAccessPolicyOperation: String, Equatable {
    case observation
    case backgroundInput
    case foregroundInput
}

/// Process identity captured without reading an Accessibility element. Ref based routes compare
/// this live identity with the process identity recorded when the ref was created.
struct AppAccessPolicyAXProcessIdentity: Equatable {
    let pid: Int32
    let processStartSeconds: Int64
    let processStartMicroseconds: Int32
    let bundleIdentifier: String?
}

enum AppAccessPolicyAXTargetResolution: Equatable {
    case unavailable
    case identified(AppAccessPolicyAXProcessIdentity)
}

enum AppAccessPolicyAXObservationRoute: Equatable {
    case uiTree(hasRootRef: Bool)
    case find(hasRootRef: Bool)
    case wait(hasRootRef: Bool)
    case dialogInspect
    case menuBarExtras
    case dockApplicationItem
    case windowList(appScoped: Bool)
    case menuResolve(openSubmenus: Bool, pressTarget: Bool)
    case prepareWebAccessibility
    case windowAction(action: String, background: Bool, hasRef: Bool)

    var requiresRefOwner: Bool {
        switch self {
        case .uiTree(let hasRootRef), .find(let hasRootRef), .wait(let hasRootRef): hasRootRef
        case .dialogInspect: true
        case .windowAction(_, _, let hasRef): hasRef
        case .menuBarExtras, .dockApplicationItem, .windowList, .menuResolve, .prepareWebAccessibility: false
        }
    }

    var requiredOperations: [AppAccessPolicyOperation]? {
        switch self {
        case .uiTree, .find, .wait, .dialogInspect, .menuBarExtras, .dockApplicationItem:
            return [.observation]
        case .windowList(let appScoped):
            return appScoped ? [.observation] : nil
        case .menuResolve(let openSubmenus, let pressTarget):
            return openSubmenus || pressTarget ? [.observation, .foregroundInput] : [.observation]
        case .prepareWebAccessibility:
            return [.observation, .backgroundInput]
        case .windowAction(let action, let background, _):
            return AppAccessPolicyEnforcement.requiredNativeInputOperations(
                tool: "mac_window", background: background,
                consumesScreenshotBaseline: false, action: action)
        }
    }
}

struct AppAccessPolicyGrants: Equatable {
    let observation: Bool
    let backgroundInput: Bool
    let foregroundInput: Bool

    func allows(_ operation: AppAccessPolicyOperation) -> Bool {
        switch operation {
        case .observation: observation
        case .backgroundInput: backgroundInput
        case .foregroundInput: foregroundInput
        }
    }
}

/// The managed per-app policy. Its only identity key is a stable bundle identifier; UI labels
/// such as an app's display name are deliberately not accepted or persisted here.
struct AppAccessPolicy: Equatable {
    let grantsByBundleIdentifier: [String: AppAccessPolicyGrants]

    init(grantsByBundleIdentifier: [String: AppAccessPolicyGrants]) throws {
        var canonicalGrants: [String: AppAccessPolicyGrants] = [:]
        for (bundleIdentifier, grants) in grantsByBundleIdentifier {
            guard Self.isValidBundleIdentifier(bundleIdentifier) else {
                throw CurtainPrivateFile.error(EINVAL, path: "app access policy bundle identifier")
            }
            let canonicalIdentifier = bundleIdentifier.lowercased()
            guard canonicalGrants[canonicalIdentifier] == nil else {
                throw CurtainPrivateFile.error(EINVAL, path: "duplicate canonical app access policy bundle identifier")
            }
            canonicalGrants[canonicalIdentifier] = grants
        }
        self.grantsByBundleIdentifier = canonicalGrants
    }

    func allows(bundleIdentifier: String?, operation: AppAccessPolicyOperation) -> Bool {
        guard let bundleIdentifier,
              Self.isValidBundleIdentifier(bundleIdentifier),
              let grants = grantsByBundleIdentifier[bundleIdentifier.lowercased()] else { return false }
        return grants.allows(operation)
    }

    static func isValidBundleIdentifier(_ value: String) -> Bool {
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 2 else { return false }
        return components.allSatisfy { component in
            !component.isEmpty && component.contains(where: isASCIIAlphaNumeric) &&
                component.allSatisfy { isASCIIAlphaNumeric($0) || $0 == "-" }
        }
    }

    private static func isASCIIAlphaNumeric(_ character: Character) -> Bool {
        guard let value = character.asciiValue else { return false }
        return (65...90).contains(value) || (97...122).contains(value) || (48...57).contains(value)
    }

    func encoded() throws -> Data {
        let apps: [String: [String: Bool]] = grantsByBundleIdentifier.mapValues { grants in
            [
                "observation": grants.observation,
                "backgroundInput": grants.backgroundInput,
                "foregroundInput": grants.foregroundInput
            ]
        }
        let document: [String: Any] = [
            "schemaVersion": AppAccessPolicyStore.schemaVersion,
            "mode": "managed",
            "apps": apps
        ]
        guard JSONSerialization.isValidJSONObject(document) else {
            throw CurtainPrivateFile.error(EINVAL, path: "app access policy")
        }
        let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        guard data.count <= AppAccessPolicyStore.maxFileBytes else {
            throw CurtainPrivateFile.error(EFBIG, path: "app access policy")
        }
        return data
    }

    fileprivate static func decode(_ data: Data, path: String) throws -> AppAccessPolicy {
        var scanner = AppAccessPolicyJSONScanner(data: data)
        guard scanner.hasUniqueObjectKeys() else {
            throw CurtainPrivateFile.error(EINVAL, path: path)
        }
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(document.keys) == Set(["schemaVersion", "mode", "apps"]),
              let version = document["schemaVersion"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.doubleValue == Double(AppAccessPolicyStore.schemaVersion),
              let mode = document["mode"] as? String, mode == "managed",
              let apps = document["apps"] as? [String: Any] else {
            throw CurtainPrivateFile.error(EINVAL, path: path)
        }

        var grantsByBundleIdentifier: [String: AppAccessPolicyGrants] = [:]
        for (bundleIdentifier, rawGrants) in apps {
            guard isValidBundleIdentifier(bundleIdentifier),
                  let grants = rawGrants as? [String: Any],
                  Set(grants.keys) == Set(["observation", "backgroundInput", "foregroundInput"]),
                  let observation = strictBoolean(grants["observation"]),
                  let backgroundInput = strictBoolean(grants["backgroundInput"]),
                  let foregroundInput = strictBoolean(grants["foregroundInput"]) else {
                throw CurtainPrivateFile.error(EINVAL, path: path)
            }
            grantsByBundleIdentifier[bundleIdentifier] = AppAccessPolicyGrants(
                observation: observation,
                backgroundInput: backgroundInput,
                foregroundInput: foregroundInput
            )
        }
        return try AppAccessPolicy(grantsByBundleIdentifier: grantsByBundleIdentifier)
    }

    private static func strictBoolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

enum AppAccessPolicyStoreState {
    /// No managed-policy file exists. Callers retain the pre-policy behavior.
    case legacy
    case managed(AppAccessPolicy)
    /// A present policy could not be read and validated. Callers must reject all policy-gated work.
    case unavailable

    func allows(bundleIdentifier: String?, operation: AppAccessPolicyOperation) -> Bool {
        switch self {
        case .legacy:
            return true
        case .managed(let policy):
            return policy.allows(bundleIdentifier: bundleIdentifier, operation: operation)
        case .unavailable:
            return false
        }
    }
}

struct AppAccessPolicyRunningApp: Equatable {
    let displayName: String
    let bundleIdentifier: String
}

struct AppAccessPolicyAppEntry: Equatable, Identifiable {
    let displayName: String
    let bundleIdentifier: String
    let isRunning: Bool
    let grants: AppAccessPolicyGrants

    var id: String { bundleIdentifier }
}

/// Pure editing helpers shared by the local setup UI and offline tests. Bundle identifiers are
/// the only merge key; a configured app remains visible after it exits.
enum AppAccessPolicyEditor {
    private static let deniedGrants = AppAccessPolicyGrants(
        observation: false, backgroundInput: false, foregroundInput: false)

    static func entries(runningApps: [AppAccessPolicyRunningApp],
                        policy: AppAccessPolicy?) -> [AppAccessPolicyAppEntry] {
        var namesByBundleIdentifier: [String: String] = [:]
        for app in runningApps.sorted(by: {
            let lhs = $0.bundleIdentifier.lowercased()
            let rhs = $1.bundleIdentifier.lowercased()
            if lhs != rhs { return lhs < rhs }
            return $0.displayName < $1.displayName
        }) {
            guard AppAccessPolicy.isValidBundleIdentifier(app.bundleIdentifier) else { continue }
            let bundleIdentifier = app.bundleIdentifier.lowercased()
            let displayName = app.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if namesByBundleIdentifier[bundleIdentifier] == nil ||
                displayName < (namesByBundleIdentifier[bundleIdentifier] ?? "") {
                namesByBundleIdentifier[bundleIdentifier] = displayName.isEmpty ? bundleIdentifier : displayName
            }
        }

        for bundleIdentifier in policy?.grantsByBundleIdentifier.keys.sorted() ?? [] {
            namesByBundleIdentifier[bundleIdentifier] = namesByBundleIdentifier[bundleIdentifier] ?? bundleIdentifier
        }

        return namesByBundleIdentifier.keys.sorted().map { bundleIdentifier in
            AppAccessPolicyAppEntry(
                displayName: namesByBundleIdentifier[bundleIdentifier] ?? bundleIdentifier,
                bundleIdentifier: bundleIdentifier,
                isRunning: runningApps.contains {
                    $0.bundleIdentifier.lowercased() == bundleIdentifier &&
                        AppAccessPolicy.isValidBundleIdentifier($0.bundleIdentifier)
                },
                grants: policy?.grantsByBundleIdentifier[bundleIdentifier] ?? deniedGrants
            )
        }
    }

    static func updating(policy: AppAccessPolicy,
                         bundleIdentifier: String,
                         operation: AppAccessPolicyOperation,
                         allowed: Bool) throws -> AppAccessPolicy {
        guard AppAccessPolicy.isValidBundleIdentifier(bundleIdentifier) else {
            throw CurtainPrivateFile.error(EINVAL, path: "app access policy bundle identifier")
        }
        let canonicalIdentifier = bundleIdentifier.lowercased()
        var grantsByBundleIdentifier = policy.grantsByBundleIdentifier
        var grants = grantsByBundleIdentifier[canonicalIdentifier] ?? deniedGrants
        switch operation {
        case .observation:
            grants = AppAccessPolicyGrants(observation: allowed,
                                           backgroundInput: grants.backgroundInput,
                                           foregroundInput: grants.foregroundInput)
        case .backgroundInput:
            grants = AppAccessPolicyGrants(observation: grants.observation,
                                           backgroundInput: allowed,
                                           foregroundInput: grants.foregroundInput)
        case .foregroundInput:
            grants = AppAccessPolicyGrants(observation: grants.observation,
                                           backgroundInput: grants.backgroundInput,
                                           foregroundInput: allowed)
        }
        grantsByBundleIdentifier[canonicalIdentifier] = grants
        return try AppAccessPolicy(grantsByBundleIdentifier: grantsByBundleIdentifier)
    }

    /// Returns a deny-all managed policy only for an explicit confirmation from legacy mode.
    static func managedPolicyAfterLegacyConfirmation(state: AppAccessPolicyStoreState,
                                                     confirmed: Bool) -> AppAccessPolicy? {
        guard confirmed, case .legacy = state else { return nil }
        return try? AppAccessPolicy(grantsByBundleIdentifier: [:])
    }
}

/// A fail-closed result from resolving the one live application instance expected for a browser.
/// Browser routes that need a fresh dispatch-time check use `.identifiedProcess` so a relaunched process
/// with the same bundle ID cannot inherit the prior process's grant check.
enum BrowserProcessIdentityResolution: Equatable {
    case unavailable
    case missing
    case ambiguous
    case identified(bundleIdentifier: String, isRunning: Bool)
    case identifiedProcess(bundleIdentifier: String,
                           pid: pid_t,
                           processStartSeconds: Int,
                           processStartMicroseconds: Int,
                           isRunning: Bool)
}

enum AppAccessPolicyEnforcement {
    static func allows(_ state: AppAccessPolicyStoreState,
                       bundleIdentifier: String?,
                       operations: [AppAccessPolicyOperation]) -> Bool {
        operations.allSatisfy { state.allows(bundleIdentifier: bundleIdentifier, operation: $0) }
    }

    /// Maps the app-targeted native AX and menu observation routes to the grants they need.
    /// Window list-all deliberately has no managed mapping because it can expose unauthorized apps.
    static func axObservationRoute(tool: String,
                                   action: String? = nil,
                                   hasRef: Bool = false,
                                   appScoped: Bool = false,
                                   background: Bool = false,
                                   openSubmenus: Bool = false,
                                   pressTarget: Bool = false) -> AppAccessPolicyAXObservationRoute? {
        switch tool {
        case "mac_ui_tree": return .uiTree(hasRootRef: hasRef)
        case "mac_find": return .find(hasRootRef: hasRef)
        case "mac_wait": return .wait(hasRootRef: hasRef)
        case "mac_dialog_inspect": return .dialogInspect
        case "mac_menu_bar_extras": return .menuBarExtras
        case "mac_dock_app_item": return .dockApplicationItem
        case "mac_window":
            guard let action else { return nil }
            if action == "list" { return .windowList(appScoped: appScoped) }
            return .windowAction(action: action, background: background, hasRef: hasRef)
        case "mac_menu_resolve": return .menuResolve(openSubmenus: openSubmenus, pressTarget: pressTarget)
        case "mac_prepare_web_accessibility": return .prepareWebAccessibility
        default: return nil
        }
    }

    /// The pre-AX gate shared by production routes and deterministic fake dispatch tests.
    static func allowsAXObservationRequest(state: AppAccessPolicyStoreState,
                                           route: AppAccessPolicyAXObservationRoute,
                                           target: AppAccessPolicyAXTargetResolution,
                                           refOwner: AppAccessPolicyAXProcessIdentity? = nil) -> Bool {
        if case .legacy = state { return true }
        guard let operations = route.requiredOperations,
              case .identified(let identity) = target,
              let bundleIdentifier = identity.bundleIdentifier,
              AppAccessPolicy.isValidBundleIdentifier(bundleIdentifier) else { return false }

        if route.requiresRefOwner {
            guard let refOwner, matchesAXProcessIdentity(identity, refOwner) else { return false }
        } else if refOwner != nil {
            return false
        }

        return allows(state, bundleIdentifier: bundleIdentifier, operations: operations)
    }

    /// Revalidates an AX request at a mutation boundary without allowing a managed request to
    /// silently inherit legacy allow behavior if the policy marker disappears after entry.
    /// Requests that entered in legacy mode retain the existing legacy behavior while the
    /// current state remains legacy; any current managed state still requires its live grant.
    static func allowsAXObservationRequestAfterEntry(entryState: AppAccessPolicyStoreState,
                                                    currentState: AppAccessPolicyStoreState,
                                                    route: AppAccessPolicyAXObservationRoute,
                                                    target: AppAccessPolicyAXTargetResolution,
                                                    refOwner: AppAccessPolicyAXProcessIdentity? = nil) -> Bool {
        if case .legacy = currentState {
            if case .legacy = entryState { return true }
            return false
        }
        return allowsAXObservationRequest(state: currentState, route: route,
                                          target: target, refOwner: refOwner)
    }

    /// Rechecks a read that lasts, such as a wait, each time it looks at the app again. A request that began under
    /// per-app rules never falls back to allowing everything if those rules disappear while it runs.
    static func allowsContinuedObservation(entryState: AppAccessPolicyStoreState,
                                           currentState: AppAccessPolicyStoreState,
                                           bundleIdentifier: String?) -> Bool {
        if case .legacy = currentState {
            if case .legacy = entryState { return true }
            return false
        }
        return allows(currentState, bundleIdentifier: bundleIdentifier, operations: [.observation])
    }

    /// Rechecks a browser request while it waits for the page and before its reply is returned.
    static func allowsContinuedBrowserRequest(entryState: AppAccessPolicyStoreState,
                                              currentState: AppAccessPolicyStoreState,
                                              browserKind: String,
                                              tool: String) -> Bool {
        guard let bundleIdentifier = browserBundleIdentifier(for: browserKind),
              let operations = requiredBrowserOperations(tool: tool) else { return false }
        if case .legacy = currentState {
            if case .legacy = entryState { return true }
            return false
        }
        return allows(currentState, bundleIdentifier: bundleIdentifier, operations: operations)
    }

    static func matchesAXProcessIdentity(_ lhs: AppAccessPolicyAXProcessIdentity,
                                         _ rhs: AppAccessPolicyAXProcessIdentity) -> Bool {
        guard let lhsBundle = lhs.bundleIdentifier,
              let rhsBundle = rhs.bundleIdentifier,
              AppAccessPolicy.isValidBundleIdentifier(lhsBundle),
              lhsBundle == rhsBundle else { return false }
        return lhs.pid == rhs.pid &&
            lhs.processStartSeconds == rhs.processStartSeconds &&
            lhs.processStartMicroseconds == rhs.processStartMicroseconds
    }

    static func allowsNamedCapture(_ state: AppAccessPolicyStoreState,
                                   bundleIdentifier: String?,
                                   isDisplayWide: Bool) -> Bool {
        if isDisplayWide {
            if case .legacy = state { return true }
            return false
        }
        return allows(state, bundleIdentifier: bundleIdentifier, operations: [.observation])
    }

    static func requiredComputerUseOperations(action: String,
                                              background: Bool) -> [AppAccessPolicyOperation]? {
        switch action {
        case "screenshot", "zoom", "wait_region":
            return [.observation]
        case "click", "double_click", "triple_click", "right_click", "middle_click",
             "move", "drag", "scroll", "type", "key":
            return [.observation, background ? .backgroundInput : .foregroundInput]
        default:
            return nil
        }
    }

    /// Rechecks a screenshot-bound computer-use input route against the policy that was active
    /// when the request began. Managed requests never inherit the legacy allow path, while a
    /// legacy request may enter managed mode only after its validated screenshot target still
    /// resolves to the same process identity and the mapped route grants remain active.
    static func allowsComputerUseInputAfterEntry(
        entryState: AppAccessPolicyStoreState,
        currentState: AppAccessPolicyStoreState,
        action: String,
        background: Bool,
        requiredOperations: [AppAccessPolicyOperation],
        expectedTargetIdentity: AppAccessPolicyAXProcessIdentity?,
        currentTargetIdentity: AppAccessPolicyAXProcessIdentity?,
        screenTargetValidated: Bool
    ) -> Bool {
        guard screenTargetValidated,
              let operations = requiredComputerUseOperations(action: action, background: background),
              operations == requiredOperations,
              operations.contains(background ? .backgroundInput : .foregroundInput) else {
            return false
        }
        if case .unavailable = entryState { return false }

        switch currentState {
        case .legacy:
            if case .legacy = entryState { return true }
            return false
        case .unavailable:
            return false
        case .managed:
            guard let expectedTargetIdentity, let currentTargetIdentity,
                  matchesAXProcessIdentity(expectedTargetIdentity, currentTargetIdentity),
                  let bundleIdentifier = expectedTargetIdentity.bundleIdentifier,
                  AppAccessPolicy.isValidBundleIdentifier(bundleIdentifier) else { return false }
            return allows(currentState, bundleIdentifier: bundleIdentifier, operations: operations)
        }
    }

    /// Returns the grants required by a native input route. Screenshot-bound background routes
    /// need both an observation grant and background input; AX/process-targeted background routes
    /// need only background input. Foreground routes need foreground input; screenshot-bound
    /// foreground mouse also needs observation.
    static func requiredNativeInputOperations(tool: String,
                                              background: Bool,
                                              consumesScreenshotBaseline: Bool,
                                              action: String? = nil) -> [AppAccessPolicyOperation]? {
        switch tool {
        case "mac_ax_action":
            guard !consumesScreenshotBaseline, let action else { return nil }
            if ["focus", "raise"].contains(action) { return [.foregroundInput] }
            return [background ? .backgroundInput : .foregroundInput]
        case "mac_window":
            guard !consumesScreenshotBaseline, let action else { return nil }
            if action == "focus" { return [.foregroundInput] }
            guard ["move", "resize", "minimize", "restore"].contains(action) else { return nil }
            return [background ? .backgroundInput : .foregroundInput]
        case "mac_ax_select_text":
            // The route is based on whether the ref-owning process is frontmost. The tool never activates it.
            guard !consumesScreenshotBaseline else { return nil }
            return [background ? .backgroundInput : .foregroundInput]
        case "mac_mouse":
            if background {
                return consumesScreenshotBaseline ? [.observation, .backgroundInput] : nil
            }
            return consumesScreenshotBaseline ? [.observation, .foregroundInput] : [.foregroundInput]
        case "mac_scroll":
            guard !background, !consumesScreenshotBaseline else { return nil }
            return [.foregroundInput]
        case "mac_type_text", "mac_key":
            if background {
                return consumesScreenshotBaseline ? [.observation, .backgroundInput] : [.backgroundInput]
            }
            return [.foregroundInput]
        case "mac_paste_file", "mac_paste_clipboard":
            guard background, consumesScreenshotBaseline else { return nil }
            return [.observation, .backgroundInput]
        default:
            return nil
        }
    }

    /// Revalidates an input route at dispatch time. Legacy requests retain their established
    /// behavior only while the store remains legacy. A request that entered in legacy mode may
    /// continue after a policy appears only when the current managed grant covers its route and
    /// the exact target process identity is still available.
    static func allowsNativeInputAfterEntry(entryState: AppAccessPolicyStoreState,
                                            currentState: AppAccessPolicyStoreState,
                                            tool: String,
                                            background: Bool,
                                            action: String? = nil,
                                            targetIdentity: AppAccessPolicyAXProcessIdentity?,
                                            currentTargetIdentity: AppAccessPolicyAXProcessIdentity?) -> Bool {
        if case .unavailable = entryState { return false }
        guard let operations = requiredNativeInputOperations(
            tool: tool, background: background, consumesScreenshotBaseline: false, action: action) else {
            return false
        }

        switch currentState {
        case .legacy:
            if case .legacy = entryState { return true }
            return false
        case .unavailable:
            return false
        case .managed:
            guard let targetIdentity, let currentTargetIdentity,
                  matchesAXProcessIdentity(targetIdentity, currentTargetIdentity),
                  let bundleIdentifier = targetIdentity.bundleIdentifier,
                  AppAccessPolicy.isValidBundleIdentifier(bundleIdentifier) else { return false }
            return allows(currentState, bundleIdentifier: bundleIdentifier, operations: operations)
        }
    }

    /// Revalidates the two ref-backed AX mutation routes at dispatch time using the same
    /// process-identity and entry-mode rules as native keyboard and mouse input.
    static func allowsAXNativeInputAfterEntry(entryState: AppAccessPolicyStoreState,
                                              currentState: AppAccessPolicyStoreState,
                                              tool: String,
                                              background: Bool,
                                              action: String? = nil,
                                              targetIdentity: AppAccessPolicyAXProcessIdentity?,
                                              refOwnerIdentity: AppAccessPolicyAXProcessIdentity?) -> Bool {
        allowsNativeInputAfterEntry(entryState: entryState, currentState: currentState,
                                    tool: tool, background: background, action: action,
                                    targetIdentity: targetIdentity,
                                    currentTargetIdentity: refOwnerIdentity)
    }

    /// Browser labels are protocol selectors only. Managed authorization uses this fixed mapping
    /// to the browser app's bundle ID and never trusts a display name or process name.
    static func browserBundleIdentifier(for browserKind: String) -> String? {
        switch browserKind {
        case "chrome": "com.google.Chrome"
        case "firefox": "org.mozilla.firefox"
        case "safari": "com.apple.Safari"
        default: nil
        }
    }

    /// What the caller can do about a refused browser request, or nil if the access policy itself refused it.
    static func browserProcessRefusal(state: AppAccessPolicyStoreState,
                                      browserKind: String,
                                      tool: String,
                                      processIdentity: BrowserProcessIdentityResolution) -> String? {
        guard let bundleIdentifier = browserBundleIdentifier(for: browserKind),
              let operations = requiredBrowserOperations(tool: tool),
              allows(state, bundleIdentifier: bundleIdentifier, operations: operations) else { return nil }
        let name = browserKind.prefix(1).uppercased() + browserKind.dropFirst()
        switch processIdentity {
        case .ambiguous:
            return "More than one copy of \(name) is running, so MacControl cannot tell which one to use. Quit the other copies and retry. Nothing was sent."
        case .missing:
            return "\(name) is not running. Open it and retry. Nothing was sent."
        case .unavailable:
            return "\(name) is running but could not be identified. Wait until it has finished opening and retry. Nothing was sent."
        case .identified, .identifiedProcess:
            return nil
        }
    }

    static func requiredBrowserOperations(tool: String) -> [AppAccessPolicyOperation]? {
        switch tool {
        case "mac_browser_tabs", "mac_browser_snapshot", "mac_browser_download_status":
            return [.observation]
        case "mac_browser_action":
            return [.observation, .backgroundInput]
        case "mac_browser_navigate", "mac_browser_download":
            return [.backgroundInput]
        default:
            return nil
        }
    }

    static func allowsBrowserRequest(state: AppAccessPolicyStoreState,
                                     browserKind: String,
                                     tool: String,
                                     processIdentity: BrowserProcessIdentityResolution?) -> Bool {
        guard let expectedBundleIdentifier = browserBundleIdentifier(for: browserKind),
              let operations = requiredBrowserOperations(tool: tool) else { return false }

        switch state {
        case .legacy:
            // Preserve pre-policy behavior; legacy mode does not require browser process lookup.
            return true
        case .unavailable:
            return false
        case .managed:
            guard let processIdentity else { return false }
            if (tool == "mac_browser_tabs" || tool == "mac_browser_snapshot" ||
                tool == "mac_browser_download_status" || tool == "mac_browser_action" ||
                tool == "mac_browser_navigate" || tool == "mac_browser_download") &&
                (browserKind == "chrome" || browserKind == "firefox") {
                guard case .identifiedProcess(let bundleIdentifier, _, _, _, let isRunning) = processIdentity,
                      isRunning, bundleIdentifier == expectedBundleIdentifier else { return false }
                return allows(state, bundleIdentifier: expectedBundleIdentifier, operations: operations)
            }
            let bundleIdentifier: String
            let isRunning: Bool
            switch processIdentity {
            case .identified(let resolvedBundleIdentifier, let running):
                bundleIdentifier = resolvedBundleIdentifier
                isRunning = running
            case .identifiedProcess(let resolvedBundleIdentifier, _, _, _, let running):
                bundleIdentifier = resolvedBundleIdentifier
                isRunning = running
            case .unavailable, .missing, .ambiguous:
                return false
            }
            guard isRunning, bundleIdentifier == expectedBundleIdentifier else { return false }
            return allows(state, bundleIdentifier: expectedBundleIdentifier, operations: operations)
        }
    }

    /// The production route and its deterministic fake tests share this pre-bridge gate.
    static func dispatchBrowserRequestIfAllowed<T>(state: AppAccessPolicyStoreState,
                                                   browserKind: String,
                                                   tool: String,
                                                   processIdentity: BrowserProcessIdentityResolution?,
                                                   dispatch: () throws -> T) rethrows -> T? {
        guard allowsBrowserRequest(state: state, browserKind: browserKind,
                                   tool: tool, processIdentity: processIdentity) else { return nil }
        return try dispatch()
    }

    /// Rechecks a Chrome/Firefox request that entered in legacy mode immediately before bridge
    /// dispatch. Legacy mode keeps its process-lookup-free path; if management appears, the
    /// current process identity and route grant must remain exact through the dispatch gate.
    static func dispatchBrowserRequestAfterLegacyEntryWithFreshPolicy<T>(
        entryState: AppAccessPolicyStoreState,
        browserKind: String,
        tool: String,
        resolveCurrentIdentity: () -> BrowserProcessIdentityResolution?,
        loadCurrentPolicy: () -> AppAccessPolicyStoreState,
        dispatch: () throws -> T
    ) rethrows -> T? {
        guard case .legacy = entryState,
              (browserKind == "chrome" || browserKind == "firefox"),
              requiredBrowserOperations(tool: tool) != nil else { return nil }

        let currentPolicy = loadCurrentPolicy()
        switch currentPolicy {
        case .legacy:
            return try dispatch()
        case .unavailable:
            return nil
        case .managed:
            let initiallyResolvedIdentity = resolveCurrentIdentity()
            let refreshedIdentity = resolveCurrentIdentity()
            let latestPolicy = loadCurrentPolicy()
            switch latestPolicy {
            case .legacy:
                return try dispatch()
            case .unavailable:
                return nil
            case .managed:
                guard let initiallyResolvedIdentity,
                      refreshedIdentity == initiallyResolvedIdentity,
                      allowsBrowserRequest(state: latestPolicy, browserKind: browserKind,
                                           tool: tool, processIdentity: refreshedIdentity) else {
                    return nil
                }
                return try dispatch()
            }
        }
    }

    /// Refreshes the exact live browser identity and current policy immediately before a managed
    /// Chrome/Firefox bridge dispatch for a route that requires a process-scoped gate.
    static func dispatchBrowserActionWithFreshPolicy<T>(
        browserKind: String,
        initiallyResolvedIdentity: BrowserProcessIdentityResolution,
        resolveCurrentIdentity: () -> BrowserProcessIdentityResolution?,
        loadCurrentPolicy: () -> AppAccessPolicyStoreState,
        dispatch: () throws -> T
    ) rethrows -> T? {
        try dispatchManagedBrowserRequestWithFreshPolicy(
            browserKind: browserKind, tool: "mac_browser_action",
            initiallyResolvedIdentity: initiallyResolvedIdentity,
            resolveCurrentIdentity: resolveCurrentIdentity,
            loadCurrentPolicy: loadCurrentPolicy,
            dispatch: dispatch)
    }

    /// Navigation requires a fresh Chrome/Firefox process identity and current background-input grant.
    static func dispatchBrowserNavigationWithFreshPolicy<T>(
        browserKind: String,
        initiallyResolvedIdentity: BrowserProcessIdentityResolution,
        resolveCurrentIdentity: () -> BrowserProcessIdentityResolution?,
        loadCurrentPolicy: () -> AppAccessPolicyStoreState,
        dispatch: () throws -> T
    ) rethrows -> T? {
        try dispatchManagedBrowserRequestWithFreshPolicy(
            browserKind: browserKind, tool: "mac_browser_navigate",
            initiallyResolvedIdentity: initiallyResolvedIdentity,
            resolveCurrentIdentity: resolveCurrentIdentity,
            loadCurrentPolicy: loadCurrentPolicy,
            dispatch: dispatch)
    }

    /// Downloads require the same fresh process identity check as other managed browser mutations.
    static func dispatchBrowserDownloadWithFreshPolicy<T>(
        browserKind: String,
        initiallyResolvedIdentity: BrowserProcessIdentityResolution,
        resolveCurrentIdentity: () -> BrowserProcessIdentityResolution?,
        loadCurrentPolicy: () -> AppAccessPolicyStoreState,
        dispatch: () throws -> T
    ) rethrows -> T? {
        try dispatchManagedBrowserRequestWithFreshPolicy(
            browserKind: browserKind, tool: "mac_browser_download",
            initiallyResolvedIdentity: initiallyResolvedIdentity,
            resolveCurrentIdentity: resolveCurrentIdentity,
            loadCurrentPolicy: loadCurrentPolicy,
            dispatch: dispatch)
    }

    /// Read-only managed Chrome/Firefox observations also refresh the exact process identity and
    /// policy immediately before Native Messaging dispatch. A request that entered managed mode
    /// must still have a managed observation grant at dispatch time.
    static func dispatchBrowserObservationWithFreshPolicy<T>(
        browserKind: String,
        tool: String,
        initiallyResolvedIdentity: BrowserProcessIdentityResolution,
        resolveCurrentIdentity: () -> BrowserProcessIdentityResolution?,
        loadCurrentPolicy: () -> AppAccessPolicyStoreState,
        dispatch: () throws -> T
    ) rethrows -> T? {
        guard tool == "mac_browser_tabs" || tool == "mac_browser_snapshot" ||
                tool == "mac_browser_download_status" else { return nil }
        return try dispatchManagedBrowserRequestWithFreshPolicy(
            browserKind: browserKind, tool: tool,
            initiallyResolvedIdentity: initiallyResolvedIdentity,
            resolveCurrentIdentity: resolveCurrentIdentity,
            loadCurrentPolicy: loadCurrentPolicy,
            dispatch: dispatch)
    }

    private static func dispatchManagedBrowserRequestWithFreshPolicy<T>(
        browserKind: String,
        tool: String,
        initiallyResolvedIdentity: BrowserProcessIdentityResolution,
        resolveCurrentIdentity: () -> BrowserProcessIdentityResolution?,
        loadCurrentPolicy: () -> AppAccessPolicyStoreState,
        dispatch: () throws -> T
    ) rethrows -> T? {
        guard (browserKind == "chrome" || browserKind == "firefox"),
              (tool == "mac_browser_action" || tool == "mac_browser_navigate" ||
               tool == "mac_browser_download" || tool == "mac_browser_tabs" ||
               tool == "mac_browser_snapshot" || tool == "mac_browser_download_status"),
              case .identifiedProcess = initiallyResolvedIdentity else { return nil }

        let currentIdentity = resolveCurrentIdentity()
        let currentPolicy = loadCurrentPolicy()
        guard case .identifiedProcess = currentIdentity,
              currentIdentity == initiallyResolvedIdentity else { return nil }
        guard case .managed = currentPolicy else { return nil }
        return try dispatchBrowserRequestIfAllowed(
            state: currentPolicy, browserKind: browserKind, tool: tool,
            processIdentity: currentIdentity, dispatch: dispatch)
    }
}

enum AppAccessPolicyStore {
    static let schemaVersion = 1
    static let maxFileBytes = 65_536
    private static let fileName = "app-access-policy.json"
    private static let managedMarkerFileName = "app-access-policy-managed"
    private static let managedMarkerContents = Data("managed-v1\n".utf8)

    /// Missing policy and marker is the legacy mode. Unsafe, malformed, duplicate-key, unsupported,
    /// or oversized state becomes unavailable so authorization checks fail closed.
    static func load(at baseDirectory: URL? = nil) -> AppAccessPolicyStoreState {
        do {
            guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory,
                                                                    create: false) else {
                return .legacy
            }
            let file = directory.appendingPathComponent(fileName, isDirectory: false)
            if let data = try CurtainPrivateFile.read(file, maxBytes: maxFileBytes) {
                return .managed(try AppAccessPolicy.decode(data, path: file.path))
            }
            // The marker is published before the first managed policy. Its presence prevents a
            // deleted or interrupted policy from silently restoring legacy allow behavior.
            let marker = directory.appendingPathComponent(managedMarkerFileName, isDirectory: false)
            if try CurtainPrivateFile.read(marker, maxBytes: 64) != nil { return .unavailable }
            return .legacy
        } catch {
            return .unavailable
        }
    }

    static func save(_ policy: AppAccessPolicy, at baseDirectory: URL? = nil) throws {
        let data = try policy.encoded()
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: baseDirectory,
                                                                create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: "app access policy IPC directory")
        }
        let marker = directory.appendingPathComponent(managedMarkerFileName, isDirectory: false)
        try CurtainPrivateFile.writeAtomically(managedMarkerContents, to: marker)
        let file = directory.appendingPathComponent(fileName, isDirectory: false)
        try CurtainPrivateFile.writeAtomically(data, to: file)
    }
}
