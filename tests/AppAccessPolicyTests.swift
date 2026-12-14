import Foundation
import Darwin

@main
private enum AppAccessPolicyTests {
    private static var failures = 0

    private static func check(_ name: String, _ passed: Bool) {
        if passed {
            print("ok   \(name)")
        } else {
            failures += 1
            print("FAIL \(name)")
        }
    }

    private static func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppAccessPolicyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return root
    }

    private static func policyFile(in root: URL) throws -> URL {
        guard let directory = try CurtainIPCStore.directoryURL(baseDirectory: root, create: true) else {
            throw CurtainPrivateFile.error(ENOENT, path: root.path)
        }
        return directory.appendingPathComponent("app-access-policy.json", isDirectory: false)
    }

    private static func writeRaw(_ data: Data, to file: URL) throws {
        try data.write(to: file)
        guard chmod(file.path, mode_t(0o600)) == 0 else {
            throw CurtainPrivateFile.error(errno, path: file.path)
        }
    }

    private static func remove(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
    }

    static func main() throws {
        let missingRoot = try temporaryRoot()
        defer { remove(missingRoot) }
        let legacy = AppAccessPolicyStore.load(at: missingRoot)
        check("missing policy preserves legacy behavior, including unresolved identity",
              legacy.allows(bundleIdentifier: nil, operation: .observation) &&
                legacy.allows(bundleIdentifier: "not a bundle identifier", operation: .foregroundInput))
        let emptyStoreRoot = try temporaryRoot()
        defer { remove(emptyStoreRoot) }
        _ = try policyFile(in: emptyStoreRoot)
        let emptyStore = AppAccessPolicyStore.load(at: emptyStoreRoot)
        check("empty IPC directory without policy marker preserves legacy behavior",
              emptyStore.allows(bundleIdentifier: nil, operation: .backgroundInput))

        let sameNameApps = [
            (displayName: "Shared Editor", bundleIdentifier: "com.example.editor.alpha"),
            (displayName: "Shared Editor", bundleIdentifier: "org.example.editor.beta")
        ]
        let policy = try AppAccessPolicy(grantsByBundleIdentifier: [
            sameNameApps[0].bundleIdentifier: AppAccessPolicyGrants(
                observation: true, backgroundInput: false, foregroundInput: true),
            sameNameApps[1].bundleIdentifier: AppAccessPolicyGrants(
                observation: false, backgroundInput: true, foregroundInput: false)
        ])
        let policyRoot = try temporaryRoot()
        defer { remove(policyRoot) }
        try AppAccessPolicyStore.save(policy, at: policyRoot)

        let file = try policyFile(in: policyRoot)
        let serialized = try Data(contentsOf: file)
        let serializedText = String(data: serialized, encoding: .utf8) ?? ""
        check("managed policy serialization contains no display-name identity",
              !serializedText.contains("displayName") && !serializedText.contains("Shared Editor"))
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: file.path)
        check("policy file is owner-only 0600",
              (fileAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(
            atPath: file.deletingLastPathComponent().path)
        check("policy resides in the existing private 0700 IPC directory",
              (directoryAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let marker = file.deletingLastPathComponent().appendingPathComponent("app-access-policy-managed")
        let markerAttributes = try FileManager.default.attributesOfItem(atPath: marker.path)
        check("managed-mode marker is owner-only 0600",
              (markerAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        switch AppAccessPolicyStore.load(at: policyRoot) {
        case .managed(let loaded):
            check("policy serialization and store round-trip",
                  loaded == policy && loaded.grantsByBundleIdentifier.count == 2)
            check("same display name does not merge stable bundle-ID identities",
                  loaded.allows(bundleIdentifier: sameNameApps[0].bundleIdentifier,
                                operation: .observation) &&
                    !loaded.allows(bundleIdentifier: sameNameApps[0].bundleIdentifier,
                                   operation: .backgroundInput) &&
                    loaded.allows(bundleIdentifier: sameNameApps[1].bundleIdentifier,
                                  operation: .backgroundInput) &&
                    !loaded.allows(bundleIdentifier: sameNameApps[1].bundleIdentifier,
                                   operation: .observation))
            check("managed grants independently control observe, background, and foreground paths",
                  loaded.allows(bundleIdentifier: sameNameApps[0].bundleIdentifier,
                                operation: .foregroundInput) &&
                    !loaded.allows(bundleIdentifier: sameNameApps[1].bundleIdentifier,
                                   operation: .foregroundInput) &&
                    !loaded.allows(bundleIdentifier: nil, operation: .observation))
        case .legacy, .unavailable:
            check("policy serialization and store round-trip", false)
            check("same display name does not merge stable bundle-ID identities", false)
            check("managed grants independently control observe, background, and foreground paths", false)
        }

        let deletedPolicyRoot = try temporaryRoot()
        defer { remove(deletedPolicyRoot) }
        try AppAccessPolicyStore.save(policy, at: deletedPolicyRoot)
        let deletedPolicyFile = try policyFile(in: deletedPolicyRoot)
        try FileManager.default.removeItem(at: deletedPolicyFile)
        let deletedPolicy = AppAccessPolicyStore.load(at: deletedPolicyRoot)
        check("deleting a managed policy cannot restore legacy allow behavior",
              !deletedPolicy.allows(bundleIdentifier: sameNameApps[0].bundleIdentifier,
                                    operation: .observation))
        if case .unavailable = deletedPolicy {
            check("deleted policy with managed marker is unavailable", true)
        } else {
            check("deleted policy with managed marker is unavailable", false)
        }

        let mixedCaseRoot = try temporaryRoot()
        defer { remove(mixedCaseRoot) }
        let mixedCaseFile = try policyFile(in: mixedCaseRoot)
        try writeRaw(Data(#"{"schemaVersion":1,"mode":"managed","apps":{"Com.Example.CaseApp":{"observation":true,"backgroundInput":false,"foregroundInput":true}}}"#.utf8),
                     to: mixedCaseFile)
        let mixedCase = AppAccessPolicyStore.load(at: mixedCaseRoot)
        check("bundle-ID case variants resolve to the same canonical managed grant",
              mixedCase.allows(bundleIdentifier: "com.example.caseapp", operation: .observation) &&
                mixedCase.allows(bundleIdentifier: "COM.EXAMPLE.CASEAPP", operation: .foregroundInput))
        if case .managed(let canonical) = mixedCase {
            check("decoded policy stores lowercased bundle-ID keys",
                  Set(canonical.grantsByBundleIdentifier.keys) == ["com.example.caseapp"])
        } else {
            check("decoded policy stores lowercased bundle-ID keys", false)
        }

        let collisionRoot = try temporaryRoot()
        defer { remove(collisionRoot) }
        let collisionFile = try policyFile(in: collisionRoot)
        try writeRaw(Data(#"{"schemaVersion":1,"mode":"managed","apps":{"Com.Example.CaseApp":{"observation":true,"backgroundInput":false,"foregroundInput":false},"com.example.caseapp":{"observation":false,"backgroundInput":true,"foregroundInput":false}}}"#.utf8),
                     to: collisionFile)
        let collision = AppAccessPolicyStore.load(at: collisionRoot)
        check("case-colliding bundle-ID records fail closed",
              !collision.allows(bundleIdentifier: "com.example.caseapp", operation: .observation))
        if case .unavailable = collision {
            check("case-colliding bundle-ID records are unavailable, not last-wins", true)
        } else {
            check("case-colliding bundle-ID records are unavailable, not last-wins", false)
        }

        let corruptMarkerRoot = try temporaryRoot()
        defer { remove(corruptMarkerRoot) }
        try AppAccessPolicyStore.save(policy, at: corruptMarkerRoot)
        let corruptMarkerPolicyFile = try policyFile(in: corruptMarkerRoot)
        let corruptMarker = corruptMarkerPolicyFile.deletingLastPathComponent()
            .appendingPathComponent("app-access-policy-managed")
        try writeRaw(Data("corrupt marker".utf8), to: corruptMarker)
        let policyWithCorruptMarker = AppAccessPolicyStore.load(at: corruptMarkerRoot)
        check("valid policy remains readable when its auxiliary marker is damaged",
              policyWithCorruptMarker.allows(bundleIdentifier: sameNameApps[0].bundleIdentifier,
                                             operation: .observation))
        try FileManager.default.removeItem(at: corruptMarkerPolicyFile)
        let missingPolicyWithCorruptMarker = AppAccessPolicyStore.load(at: corruptMarkerRoot)
        check("corrupt marker without policy fails closed",
              !missingPolicyWithCorruptMarker.allows(bundleIdentifier: nil, operation: .observation))
        if case .unavailable = missingPolicyWithCorruptMarker {
            check("corrupt marker without policy is unavailable", true)
        } else {
            check("corrupt marker without policy is unavailable", false)
        }

        var invalidDocuments: [(String, Data)] = [
            ("corrupt JSON", Data("{not json".utf8)),
            ("unknown policy version", Data(#"{"schemaVersion":2,"mode":"managed","apps":{}}"#.utf8)),
            ("unknown policy mode", Data(#"{"schemaVersion":1,"mode":"future","apps":{}}"#.utf8)),
            ("unknown policy field", Data(#"{"schemaVersion":1,"mode":"managed","apps":{},"allowAll":true}"#.utf8)),
            ("duplicate top-level JSON key", Data(#"{"schemaVersion":1,"schemaVersion":1,"mode":"managed","apps":{}}"#.utf8)),
            ("duplicate escaped grant JSON key", Data(#"{"schemaVersion":1,"mode":"managed","apps":{"com.example.editor":{"observation":true,"observ\u0061tion":false,"backgroundInput":false,"foregroundInput":false}}}"#.utf8)),
            ("unknown grant field", Data(#"{"schemaVersion":1,"mode":"managed","apps":{"com.example.editor":{"observation":true,"backgroundInput":false,"foregroundInput":false,"displayName":"Editor"}}}"#.utf8)),
            ("invalid bundle identifier", Data(#"{"schemaVersion":1,"mode":"managed","apps":{"Shared Editor":{"observation":true,"backgroundInput":false,"foregroundInput":false}}}"#.utf8))
        ]
        let malformedRoot = try temporaryRoot()
        defer { remove(malformedRoot) }
        let malformedFile = try policyFile(in: malformedRoot)
        for (name, data) in invalidDocuments {
            try writeRaw(data, to: malformedFile)
            let state = AppAccessPolicyStore.load(at: malformedRoot)
            check("\(name) fails closed", !state.allows(bundleIdentifier: "com.example.editor",
                                                          operation: .observation))
            let isUnavailable: Bool
            if case .unavailable = state { isUnavailable = true }
            else { isUnavailable = false }
            check("\(name) is classified unavailable, not legacy", isUnavailable)
        }
        invalidDocuments.removeAll()

        let oversizedRoot = try temporaryRoot()
        defer { remove(oversizedRoot) }
        let oversizedFile = try policyFile(in: oversizedRoot)
        try writeRaw(Data(repeating: 0x20, count: AppAccessPolicyStore.maxFileBytes + 1), to: oversizedFile)
        let oversized = AppAccessPolicyStore.load(at: oversizedRoot)
        check("oversized policy fails closed", !oversized.allows(bundleIdentifier: nil,
                                                                  operation: .backgroundInput))
        if case .unavailable = oversized {
            check("oversized policy is unavailable, not legacy", true)
        } else {
            check("oversized policy is unavailable, not legacy", false)
        }

        let unsafeModeRoot = try temporaryRoot()
        defer { remove(unsafeModeRoot) }
        try AppAccessPolicyStore.save(policy, at: unsafeModeRoot)
        let unsafeModeFile = try policyFile(in: unsafeModeRoot)
        guard chmod(unsafeModeFile.path, mode_t(0o644)) == 0 else {
            throw CurtainPrivateFile.error(errno, path: unsafeModeFile.path)
        }
        let unsafeMode = AppAccessPolicyStore.load(at: unsafeModeRoot)
        check("group-readable policy file fails closed", !unsafeMode.allows(
            bundleIdentifier: sameNameApps[0].bundleIdentifier, operation: .foregroundInput))
        do {
            try AppAccessPolicyStore.save(policy, at: unsafeModeRoot)
            check("store refuses to overwrite a policy with unsafe permissions", false)
        } catch {
            check("store refuses to overwrite a policy with unsafe permissions", true)
        }

        let symlinkRoot = try temporaryRoot()
        defer { remove(symlinkRoot) }
        let symlinkFile = try policyFile(in: symlinkRoot)
        let outsideFile = symlinkRoot.appendingPathComponent("outside-policy.json")
        try writeRaw(serialized, to: outsideFile)
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: outsideFile)
        let symlinkState = AppAccessPolicyStore.load(at: symlinkRoot)
        check("symbolic-link policy file fails closed", !symlinkState.allows(
            bundleIdentifier: sameNameApps[0].bundleIdentifier, operation: .observation))

        let unsafeDirectoryRoot = try temporaryRoot()
        defer { remove(unsafeDirectoryRoot) }
        let unsafeDirectoryFile = try policyFile(in: unsafeDirectoryRoot)
        guard chmod(unsafeDirectoryFile.deletingLastPathComponent().path, mode_t(0o755)) == 0 else {
            throw CurtainPrivateFile.error(errno, path: unsafeDirectoryFile.deletingLastPathComponent().path)
        }
        let unsafeDirectory = AppAccessPolicyStore.load(at: unsafeDirectoryRoot)
        check("non-private IPC directory fails closed", !unsafeDirectory.allows(
            bundleIdentifier: sameNameApps[0].bundleIdentifier, operation: .observation))

        let runningApps = [
            AppAccessPolicyRunningApp(displayName: "Shared Editor",
                                      bundleIdentifier: sameNameApps[1].bundleIdentifier),
            AppAccessPolicyRunningApp(displayName: "Shared Editor",
                                      bundleIdentifier: "com.example.newapp"),
            AppAccessPolicyRunningApp(displayName: "Invalid app", bundleIdentifier: "Shared Editor")
        ]
        let entries = AppAccessPolicyEditor.entries(runningApps: runningApps, policy: policy)
        let entryByBundleIdentifier = Dictionary(uniqueKeysWithValues: entries.map { ($0.bundleIdentifier, $0) })
        check("app list merges by exact bundle ID, keeps configured offline apps, and ignores invalid IDs",
              entries.count == 3 &&
                entryByBundleIdentifier[sameNameApps[0].bundleIdentifier]?.isRunning == false &&
                entryByBundleIdentifier[sameNameApps[1].bundleIdentifier]?.isRunning == true &&
                entryByBundleIdentifier["com.example.newapp"]?.isRunning == true)
        check("running apps with the same display name remain separate bundle-ID entries",
              entryByBundleIdentifier[sameNameApps[0].bundleIdentifier]?.displayName == sameNameApps[0].bundleIdentifier &&
                entryByBundleIdentifier[sameNameApps[1].bundleIdentifier]?.displayName == "Shared Editor")
        check("new running apps start with all grants denied",
              entryByBundleIdentifier["com.example.newapp"]?.grants == AppAccessPolicyGrants(
                observation: false, backgroundInput: false, foregroundInput: false))

        let editedObservation = try AppAccessPolicyEditor.updating(
            policy: policy, bundleIdentifier: sameNameApps[1].bundleIdentifier,
            operation: .observation, allowed: true)
        let editedForeground = try AppAccessPolicyEditor.updating(
            policy: editedObservation, bundleIdentifier: "com.example.newapp",
            operation: .foregroundInput, allowed: true)
        check("editing one grant preserves other grants and existing apps",
              editedForeground.allows(bundleIdentifier: sameNameApps[1].bundleIdentifier, operation: .observation) &&
                editedForeground.allows(bundleIdentifier: sameNameApps[1].bundleIdentifier, operation: .backgroundInput) &&
                !editedForeground.allows(bundleIdentifier: sameNameApps[1].bundleIdentifier, operation: .foregroundInput) &&
                editedForeground.allows(bundleIdentifier: "com.example.newapp", operation: .foregroundInput) &&
                !editedForeground.allows(bundleIdentifier: "com.example.newapp", operation: .observation) &&
                policy.allows(bundleIdentifier: sameNameApps[1].bundleIdentifier, operation: .backgroundInput))

        let unconfirmedLegacyTransition = AppAccessPolicyEditor.managedPolicyAfterLegacyConfirmation(
            state: .legacy, confirmed: false)
        let confirmedLegacyTransition = AppAccessPolicyEditor.managedPolicyAfterLegacyConfirmation(
            state: .legacy, confirmed: true)
        let managedTransition = AppAccessPolicyEditor.managedPolicyAfterLegacyConfirmation(
            state: .managed(policy), confirmed: true)
        let unavailableTransition = AppAccessPolicyEditor.managedPolicyAfterLegacyConfirmation(
            state: .unavailable, confirmed: true)
        check("legacy remains unchanged until explicit managed-mode confirmation",
              unconfirmedLegacyTransition == nil && confirmedLegacyTransition?.grantsByBundleIdentifier.isEmpty == true &&
                confirmedLegacyTransition?.allows(bundleIdentifier: "com.example.newapp", operation: .observation) == false)
        check("managed and unavailable modes cannot use the legacy transition helper",
              managedTransition == nil && unavailableTransition == nil)

        if failures > 0 {
            fputs("\(failures) app access policy checks failed\n", stderr)
            exit(1)
        }
        print("All app access policy checks passed")
    }
}
