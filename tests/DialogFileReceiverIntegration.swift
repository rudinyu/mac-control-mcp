import Darwin
import Foundation

private struct FixtureFailure: Error, CustomStringConvertible {
    let description: String
}

private struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let owner: uid_t
}

/// Owns one freshly created private temporary root and refuses cleanup if its identity or contents drift.
private final class PrivateDialogFixtureRoot {
    private let root: URL
    private let rootIdentity: FileIdentity
    private let markerName = ".maccontrol-dialog-fixture-owner"
    private let markerData: Data
    private var createdNames: Set<String>
    private var fileIdentities: [String: FileIdentity]

    var url: URL { root }

    init() throws {
        let fileManager = FileManager.default
        let candidate = fileManager.temporaryDirectory
            .appendingPathComponent("maccontrol-dialog-fixture-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try fileManager.createDirectory(at: candidate, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])

        let marker = Data("maccontrol-dialog-fixture-\(UUID().uuidString)".utf8)
        var candidateIdentity: FileIdentity?
        do {
            let (identity, mode) = try Self.identity(at: candidate)
            candidateIdentity = identity
            guard mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  identity.owner == getuid(), mode & 0o777 == 0o700 else {
                throw FixtureFailure(description: "The private fixture root was not owned by this user with mode 0700.")
            }
            guard try Self.createExclusiveFile(at: candidate.appendingPathComponent(".maccontrol-dialog-fixture-owner"),
                                               contents: marker) else {
                throw FixtureFailure(description: "The private fixture ownership marker unexpectedly existed.")
            }
            let (markerIdentity, markerMode) = try Self.identity(at: candidate.appendingPathComponent(markerName))
            guard markerIdentity.owner == getuid(), markerMode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  markerMode & 0o077 == 0 else {
                throw FixtureFailure(description: "The private fixture ownership marker was not a private regular file.")
            }
            self.root = candidate
            self.rootIdentity = identity
            self.markerData = marker
            self.createdNames = [markerName]
            self.fileIdentities = [markerName: markerIdentity]
        } catch {
            guard let candidateIdentity,
                  let (currentIdentity, currentMode) = try? Self.identity(at: candidate),
                  currentIdentity == candidateIdentity,
                  currentIdentity.owner == getuid(), currentMode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                throw FixtureFailure(description: "Fixture setup failed; cleanup refused because the private root identity could not be verified.")
            }
            do { try fileManager.removeItem(at: candidate) }
            catch { throw FixtureFailure(description: "Fixture setup failed and its new private directory could not be cleaned up.") }
            throw error
        }
    }

    func createFixtureFile(named name: String, contents: Data) throws -> URL {
        try validateRoot()
        let target = try childURL(named: name)
        guard try Self.createExclusiveFile(at: target, contents: contents) else {
            throw FixtureFailure(description: "A unique fixture file unexpectedly existed.")
        }
        let identity = try recordNewRegularFile(target)
        createdNames.insert(name)
        fileIdentities[name] = identity
        return target
    }

    func readExactFixtureSelection(_ selection: URL, expectedName: String) throws -> Data {
        try validateRoot()
        let expected = try childURL(named: expectedName)
        guard selection.isFileURL,
              selection.standardizedFileURL == expected,
              selection.resolvingSymlinksInPath().standardizedFileURL == expected else {
            throw FixtureFailure(description: "The receiver rejected a selection outside its exact fixture target.")
        }
        try validateRegularFile(expected)
        return try Data(contentsOf: expected)
    }

    /// Creates only a new file. O_EXCL prevents replacement even if a collision appears after preflight.
    func createNewFileIfAbsent(named name: String, contents: Data) throws -> Bool {
        try validateRoot()
        let target = try childURL(named: name)
        let created = try Self.createExclusiveFile(at: target, contents: contents)
        if created {
            let identity = try recordNewRegularFile(target)
            createdNames.insert(name)
            fileIdentities[name] = identity
        }
        return created
    }

    func snapshot() throws -> [String: Data] {
        try validateRoot()
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        guard Set(names) == createdNames else {
            throw FixtureFailure(description: "The private fixture directory contains an unexpected entry.")
        }
        var result: [String: Data] = [:]
        for name in names {
            let file = try childURL(named: name)
            try validateRegularFile(file)
            result[name] = try Data(contentsOf: file)
        }
        return result
    }

    func cleanup() throws {
        let before = try snapshot()
        guard before[markerName] == markerData else {
            throw FixtureFailure(description: "Fixture cleanup refused because the ownership marker changed.")
        }
        try FileManager.default.removeItem(at: root)
        var info = stat()
        guard lstat(root.path, &info) == -1, errno == ENOENT else {
            throw FixtureFailure(description: "The private fixture root was not confirmed removed.")
        }
    }

    private func childURL(named name: String) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), name == URL(fileURLWithPath: name).lastPathComponent else {
            throw FixtureFailure(description: "The fixture receiver rejected a non-basename path component.")
        }
        let child = root.appendingPathComponent(name, isDirectory: false).standardizedFileURL
        guard child.deletingLastPathComponent() == root else {
            throw FixtureFailure(description: "The fixture receiver rejected a path outside its private root.")
        }
        return child
    }

    private func validateRoot() throws {
        let (identity, mode) = try Self.identity(at: root)
        guard identity == rootIdentity,
              identity.owner == getuid(), mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              mode & 0o777 == 0o700 else {
            throw FixtureFailure(description: "Fixture access refused because the private root identity or permissions changed.")
        }
    }

    private func validateRegularFile(_ file: URL) throws {
        let (identity, mode) = try Self.identity(at: file)
        guard let expectedIdentity = fileIdentities[file.lastPathComponent],
              identity == expectedIdentity, identity.owner == getuid(),
              mode & mode_t(S_IFMT) == mode_t(S_IFREG), mode & 0o077 == 0,
              file.deletingLastPathComponent().standardizedFileURL == root else {
            throw FixtureFailure(description: "Fixture access refused because an entry was not an owned regular file under the private root.")
        }
    }

    private func recordNewRegularFile(_ file: URL) throws -> FileIdentity {
        let (identity, mode) = try Self.identity(at: file)
        guard identity.owner == getuid(), mode & mode_t(S_IFMT) == mode_t(S_IFREG), mode & 0o077 == 0,
              file.deletingLastPathComponent().standardizedFileURL == root else {
            throw FixtureFailure(description: "The new fixture file did not remain a private regular file under its root.")
        }
        return identity
    }

    private static func identity(at url: URL) throws -> (FileIdentity, mode_t) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw FixtureFailure(description: "Could not verify a private fixture filesystem identity.")
        }
        return (FileIdentity(device: info.st_dev, inode: info.st_ino, owner: info.st_uid), info.st_mode)
    }

    private static func createExclusiveFile(at url: URL, contents: Data) throws -> Bool {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            if errno == EEXIST { return false }
            throw FixtureFailure(description: "Could not create an exclusive file inside the private fixture root.")
        }

        var descriptorOpen = true
        var completed = false
        defer {
            if descriptorOpen { _ = Darwin.close(descriptor) }
            if !completed { _ = Darwin.unlink(url.path) }
        }
        try contents.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                throw FixtureFailure(description: "An empty fixture payload was rejected.")
            }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, baseAddress.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw FixtureFailure(description: "A bounded fixture write did not complete.")
                }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else {
            throw FixtureFailure(description: "A private fixture file could not be flushed.")
        }
        let closeResult = Darwin.close(descriptor)
        descriptorOpen = false
        guard closeResult == 0 else {
            throw FixtureFailure(description: "A private fixture file could not be closed cleanly.")
        }
        completed = true
        return true
    }
}

private enum SyntheticSaveRequest {
    case cancel
    case submit(name: String, contents: Data)
}

private enum SyntheticSaveOutcome: Equatable {
    case cancelled
    case created
    case refusedExisting
}

/// Test-only receiver contract. It does not represent or drive an NSOpenPanel/NSSavePanel.
private struct SyntheticDialogReceiver {
    let root: PrivateDialogFixtureRoot
    let exactOpenTargetName: String
    private(set) var openReceiptCount = 0
    private(set) var writeCount = 0

    mutating func receiveOpenSelection(_ selections: [URL]) throws -> Data {
        guard selections.count == 1, let selection = selections.first else {
            throw FixtureFailure(description: "The receiver requires exactly one selected fixture URL.")
        }
        let contents = try root.readExactFixtureSelection(selection, expectedName: exactOpenTargetName)
        openReceiptCount += 1
        return contents
    }

    mutating func receiveSave(_ request: SyntheticSaveRequest) throws -> SyntheticSaveOutcome {
        switch request {
        case .cancel:
            return .cancelled
        case .submit(let name, let contents):
            guard try root.createNewFileIfAbsent(named: name, contents: contents) else {
                return .refusedExisting
            }
            writeCount += 1
            return .created
        }
    }
}

@main
private struct DialogFileReceiverIntegration {
    static func main() {
        do {
            let root = try PrivateDialogFixtureRoot()
            do {
                try runContractChecks(in: root)
                try root.cleanup()
            } catch {
                do { try root.cleanup() }
                catch { throw FixtureFailure(description: "Dialog receiver checks failed and private fixture cleanup was not verified.") }
                throw error
            }
            print("DialogFileReceiverIntegration passed: exact fixture selection, ambiguous-selection rejection, cancel with zero writes, and overwrite refusal with unchanged sentinel bytes. No native panel, GUI, MCP server, or user file was used.")
        } catch {
            fputs("DialogFileReceiverIntegration failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func runContractChecks(in root: PrivateDialogFixtureRoot) throws {
        let suffix = UUID().uuidString
        let targetName = "selected-\(suffix).bin"
        let decoyName = "decoy-\(suffix).bin"
        let sentinelName = "existing-\(suffix).bin"
        let targetBytes = Data("synthetic-open-target-v1".utf8)
        let decoyBytes = Data("synthetic-open-decoy-v1".utf8)
        let sentinelBytes = Data("immutable-sentinel-v1".utf8)
        let replacementBytes = Data("must-not-replace-sentinel".utf8)
        let target = try root.createFixtureFile(named: targetName, contents: targetBytes)
        let decoy = try root.createFixtureFile(named: decoyName, contents: decoyBytes)
        _ = try root.createFixtureFile(named: sentinelName, contents: sentinelBytes)
        var receiver = SyntheticDialogReceiver(root: root, exactOpenTargetName: targetName)

        guard try receiver.receiveOpenSelection([target]) == targetBytes,
              receiver.openReceiptCount == 1 else {
            throw FixtureFailure(description: "The receiver did not accept exactly the configured fixture target.")
        }
        try expectRejectedSelection([decoy], by: &receiver)
        try expectRejectedSelection([target, decoy], by: &receiver)
        guard receiver.openReceiptCount == 1 else {
            throw FixtureFailure(description: "An ambiguous selection was delivered to the synthetic receiver.")
        }

        let beforeCancel = try root.snapshot()
        guard try receiver.receiveSave(.cancel) == .cancelled,
              try root.snapshot() == beforeCancel,
              receiver.writeCount == 0 else {
            throw FixtureFailure(description: "Synthetic save cancellation changed fixture contents or performed a write.")
        }

        let beforeCollision = try root.snapshot()
        guard try receiver.receiveSave(.submit(name: sentinelName, contents: replacementBytes)) == .refusedExisting,
              try root.snapshot() == beforeCollision,
              beforeCollision[sentinelName] == sentinelBytes,
              receiver.writeCount == 0 else {
            throw FixtureFailure(description: "The receiver did not refuse an existing target without changing its sentinel bytes.")
        }
    }

    private static func expectRejectedSelection(_ selections: [URL],
                                                by receiver: inout SyntheticDialogReceiver) throws {
        do {
            _ = try receiver.receiveOpenSelection(selections)
        } catch is FixtureFailure {
            return
        }
        throw FixtureFailure(description: "The synthetic receiver accepted a non-unique selection.")
    }
}
