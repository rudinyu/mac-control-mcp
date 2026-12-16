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
    private let temporaryDirectory: URL
    private let temporaryDirectoryIdentity: FileIdentity
    private let root: URL
    private let rootIdentity: FileIdentity
    private let markerName = ".maccontrol-dialog-fixture-owner"
    private let markerData: Data
    private var createdNames: Set<String>
    private var fileIdentities: [String: FileIdentity]
    private var temporaryDirectoryDescriptor: Int32?
    private var rootDescriptor: Int32?

    var url: URL { root }

    init() throws {
        let fileManager = FileManager.default
        let temporaryDirectory = fileManager.temporaryDirectory
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let candidate = temporaryDirectory
            .appendingPathComponent("maccontrol-dialog-fixture-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try fileManager.createDirectory(at: candidate, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])

        let marker = Data("maccontrol-dialog-fixture-\(UUID().uuidString)".utf8)
        var candidateIdentity: FileIdentity?
        var markerIdentity: FileIdentity?
        var openedTemporaryDirectory: Int32 = -1
        var openedRoot: Int32 = -1
        do {
            let (identity, mode) = try Self.identity(at: candidate)
            candidateIdentity = identity
            guard mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  identity.owner == getuid(), mode & 0o777 == 0o700 else {
                throw FixtureFailure(description: "The private fixture root was not owned by this user with mode 0700.")
            }
            let (temporaryIdentity, temporaryMode) = try Self.identity(at: temporaryDirectory)
            guard temporaryMode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                throw FixtureFailure(description: "The temporary fixture parent was not a directory.")
            }
            openedTemporaryDirectory = open(temporaryDirectory.path,
                                            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard openedTemporaryDirectory >= 0 else {
                throw FixtureFailure(description: "Could not pin the private temporary fixture parent.")
            }
            var pinnedTemporary = stat()
            guard fstat(openedTemporaryDirectory, &pinnedTemporary) == 0,
                  Self.identity(from: pinnedTemporary) == temporaryIdentity else {
                throw FixtureFailure(description: "The temporary fixture parent identity changed while opening it.")
            }
            openedRoot = openat(openedTemporaryDirectory, candidate.lastPathComponent,
                                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard openedRoot >= 0 else {
                throw FixtureFailure(description: "Could not pin the private fixture root.")
            }
            var pinnedRoot = stat()
            guard fstat(openedRoot, &pinnedRoot) == 0,
                  Self.identity(from: pinnedRoot) == identity else {
                throw FixtureFailure(description: "The private fixture root identity changed while opening it.")
            }
            guard try Self.createExclusiveFile(relativeTo: openedRoot,
                                               name: ".maccontrol-dialog-fixture-owner",
                                               contents: marker) else {
                throw FixtureFailure(description: "The private fixture ownership marker unexpectedly existed.")
            }
            let (capturedMarkerIdentity, markerMode) = try Self.identity(relativeTo: openedRoot, name: markerName)
            markerIdentity = capturedMarkerIdentity
            guard capturedMarkerIdentity.owner == getuid(), markerMode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  markerMode & 0o077 == 0 else {
                throw FixtureFailure(description: "The private fixture ownership marker was not a private regular file.")
            }
            self.temporaryDirectory = temporaryDirectory
            self.temporaryDirectoryIdentity = temporaryIdentity
            self.root = candidate
            self.rootIdentity = identity
            self.markerData = marker
            self.createdNames = [markerName]
            self.fileIdentities = [markerName: capturedMarkerIdentity]
            self.temporaryDirectoryDescriptor = openedTemporaryDirectory
            self.rootDescriptor = openedRoot
            openedTemporaryDirectory = -1
            openedRoot = -1
        } catch {
            do {
                try Self.removeFreshRootAfterSetupFailure(candidate,
                                                          expectedRootIdentity: candidateIdentity,
                                                          expectedMarkerIdentity: markerIdentity,
                                                          temporaryDirectoryDescriptor: openedTemporaryDirectory,
                                                          rootDescriptor: openedRoot)
            } catch {
                if openedRoot >= 0 { _ = Darwin.close(openedRoot) }
                if openedTemporaryDirectory >= 0 { _ = Darwin.close(openedTemporaryDirectory) }
                throw FixtureFailure(description: "Fixture setup failed and its exact private root could not be safely cleaned up.")
            }
            if openedRoot >= 0 { _ = Darwin.close(openedRoot) }
            if openedTemporaryDirectory >= 0 { _ = Darwin.close(openedTemporaryDirectory) }
            throw error
        }
    }

    deinit {
        if let rootDescriptor { _ = Darwin.close(rootDescriptor) }
        if let temporaryDirectoryDescriptor { _ = Darwin.close(temporaryDirectoryDescriptor) }
    }

    func createFixtureFile(named name: String, contents: Data) throws -> URL {
        try validateRoot()
        let target = try childURL(named: name)
        guard try Self.createExclusiveFile(relativeTo: try requireRootDescriptor(), name: name,
                                           contents: contents) else {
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
        return try readRegularFile(named: expectedName, expectedIdentity: fileIdentities[expectedName]!)
    }

    /// Creates only a new file. O_EXCL prevents replacement even if a collision appears after preflight.
    func createNewFileIfAbsent(named name: String, contents: Data) throws -> Bool {
        try validateRoot()
        let target = try childURL(named: name)
        let created = try Self.createExclusiveFile(relativeTo: try requireRootDescriptor(),
                                                   name: name, contents: contents)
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
            guard let expectedIdentity = fileIdentities[name] else {
                throw FixtureFailure(description: "The private fixture file identity is missing.")
            }
            result[name] = try readRegularFile(named: name, expectedIdentity: expectedIdentity)
        }
        try validateRoot()
        return result
    }

    func cleanup() throws {
        let before = try snapshot()
        guard before[markerName] == markerData else {
            throw FixtureFailure(description: "Fixture cleanup refused because the ownership marker changed.")
        }

        let rootDescriptor = try requireRootDescriptor()
        let temporaryDirectoryDescriptor = try requireTemporaryDirectoryDescriptor()
        var verifiedEntries: [(name: String, identity: FileIdentity)] = []
        for name in createdNames.sorted() {
            guard let expectedIdentity = fileIdentities[name] else {
                throw FixtureFailure(description: "Fixture cleanup refused because a known file identity is missing.")
            }
            let (identity, mode) = try Self.identity(relativeTo: rootDescriptor, name: name)
            guard identity == expectedIdentity, identity.owner == getuid(),
                  mode & mode_t(S_IFMT) == mode_t(S_IFREG), mode & 0o077 == 0 else {
                throw FixtureFailure(description: "Fixture cleanup refused because a known file changed identity or type.")
            }
            verifiedEntries.append((name, identity))
        }

        try validateRoot()
        for entry in verifiedEntries {
            let (currentIdentity, currentMode) = try Self.identity(relativeTo: rootDescriptor, name: entry.name)
            guard currentIdentity == entry.identity, currentMode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  currentMode & 0o077 == 0 else {
                throw FixtureFailure(description: "Fixture cleanup refused because a file changed after preflight.")
            }
            guard unlinkat(rootDescriptor, entry.name, 0) == 0 else {
                throw FixtureFailure(description: "Fixture cleanup could not unlink one verified fixture file.")
            }
            var removedEntry = stat()
            guard fstatat(rootDescriptor, entry.name, &removedEntry, AT_SYMLINK_NOFOLLOW) == -1,
                  errno == ENOENT else {
                throw FixtureFailure(description: "Fixture cleanup could not confirm removal of a verified fixture file.")
            }
        }

        let (rootEntryIdentity, rootEntryMode) = try Self.identity(relativeTo: temporaryDirectoryDescriptor,
                                                                  name: root.lastPathComponent)
        guard rootEntryIdentity == rootIdentity, rootEntryMode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw FixtureFailure(description: "Fixture cleanup refused because the root path no longer names its pinned directory.")
        }
        guard unlinkat(temporaryDirectoryDescriptor, root.lastPathComponent, AT_REMOVEDIR) == 0 else {
            throw FixtureFailure(description: "Fixture cleanup could not remove the empty private root; unexpected contents were left untouched.")
        }
        var removedRoot = stat()
        guard fstatat(temporaryDirectoryDescriptor, root.lastPathComponent, &removedRoot, AT_SYMLINK_NOFOLLOW) == -1,
              errno == ENOENT else {
            throw FixtureFailure(description: "The private fixture root was not confirmed removed.")
        }
        self.rootDescriptor = nil
        self.temporaryDirectoryDescriptor = nil
        _ = Darwin.close(rootDescriptor)
        _ = Darwin.close(temporaryDirectoryDescriptor)
    }

    /// Injects one unregistered file, verifies cleanup refuses it without mutation, then removes only that exact test entry.
    func verifyCleanupRefusesAndPreservesUnexpectedChild() throws {
        let before = try snapshot()
        let name = "unexpected-cleanup-child-\(UUID().uuidString).bin"
        let contents = Data("unexpected-entry-must-remain".utf8)
        let rootDescriptor = try requireRootDescriptor()
        guard try Self.createExclusiveFile(relativeTo: rootDescriptor, name: name, contents: contents) else {
            throw FixtureFailure(description: "The unique unexpected-child fixture entry already existed.")
        }
        let (injectedIdentity, injectedMode) = try Self.identity(relativeTo: rootDescriptor, name: name)
        guard injectedIdentity.owner == getuid(), injectedMode & mode_t(S_IFMT) == mode_t(S_IFREG),
              injectedMode & 0o077 == 0 else {
            throw FixtureFailure(description: "The injected child was not a private regular fixture file.")
        }

        var cleanupRefused = false
        do { try cleanup() }
        catch let failure as FixtureFailure where failure.description.contains("unexpected entry") {
            cleanupRefused = true
        }
        guard cleanupRefused else {
            throw FixtureFailure(description: "Cleanup accepted an unexpected fixture child.")
        }

        let (stillPresentIdentity, stillPresentMode) = try Self.identity(relativeTo: rootDescriptor, name: name)
        guard stillPresentIdentity == injectedIdentity,
              stillPresentMode & mode_t(S_IFMT) == mode_t(S_IFREG),
              try readRegularFile(named: name, expectedIdentity: injectedIdentity) == contents else {
            throw FixtureFailure(description: "Cleanup changed or followed the unexpected fixture child.")
        }
        guard try snapshotWithoutUnexpectedChild(name: name) == before else {
            throw FixtureFailure(description: "Known fixture entries changed after cleanup refused an unexpected child.")
        }
        let (childBeforeUnlink, childModeBeforeUnlink) = try Self.identity(relativeTo: rootDescriptor, name: name)
        guard childBeforeUnlink == injectedIdentity,
              childModeBeforeUnlink & mode_t(S_IFMT) == mode_t(S_IFREG),
              childModeBeforeUnlink & 0o077 == 0 else {
            throw FixtureFailure(description: "The test refused to unlink an unexpected child whose identity changed.")
        }
        guard unlinkat(rootDescriptor, name, 0) == 0 else {
            throw FixtureFailure(description: "The test could not remove its verified injected child.")
        }
        var info = stat()
        guard fstatat(rootDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else {
            throw FixtureFailure(description: "The verified injected child was not confirmed removed.")
        }
        guard try snapshot() == before else {
            throw FixtureFailure(description: "Removing the injected child changed known fixture contents.")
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

    private func snapshotWithoutUnexpectedChild(name: String) throws -> [String: Data] {
        try validateRoot()
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        guard Set(names) == createdNames.union([name]) else {
            throw FixtureFailure(description: "Fixture contents changed beyond the injected unexpected child.")
        }
        var result: [String: Data] = [:]
        for knownName in createdNames {
            guard let identity = fileIdentities[knownName] else {
                throw FixtureFailure(description: "A known fixture identity disappeared during cleanup testing.")
            }
            result[knownName] = try readRegularFile(named: knownName, expectedIdentity: identity)
        }
        try validateRoot()
        return result
    }

    private func validateRoot() throws {
        let rootDescriptor = try requireRootDescriptor()
        let temporaryDirectoryDescriptor = try requireTemporaryDirectoryDescriptor()
        var pinnedRoot = stat()
        var pinnedTemporary = stat()
        guard fstat(rootDescriptor, &pinnedRoot) == 0,
              fstat(temporaryDirectoryDescriptor, &pinnedTemporary) == 0,
              Self.identity(from: pinnedRoot) == rootIdentity,
              Self.identity(from: pinnedTemporary) == temporaryDirectoryIdentity,
              pinnedRoot.st_uid == getuid(), pinnedRoot.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              pinnedRoot.st_mode & 0o777 == 0o700,
              pinnedTemporary.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw FixtureFailure(description: "Fixture access refused because the private root identity or permissions changed.")
        }
        let (pathRootIdentity, pathRootMode) = try Self.identity(at: root)
        let (pathTemporaryIdentity, pathTemporaryMode) = try Self.identity(at: temporaryDirectory)
        let (entryIdentity, entryMode) = try Self.identity(relativeTo: temporaryDirectoryDescriptor,
                                                            name: root.lastPathComponent)
        guard pathRootIdentity == rootIdentity, entryIdentity == rootIdentity,
              pathTemporaryIdentity == temporaryDirectoryIdentity,
              pathTemporaryMode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              pathRootMode & mode_t(S_IFMT) == mode_t(S_IFDIR), entryMode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw FixtureFailure(description: "Fixture access refused because the root path no longer names its pinned directory.")
        }
    }

    private func validateRegularFile(_ file: URL) throws {
        guard let expectedIdentity = fileIdentities[file.lastPathComponent] else {
            throw FixtureFailure(description: "A fixture file identity is missing.")
        }
        let (identity, mode) = try Self.identity(relativeTo: try requireRootDescriptor(),
                                                  name: file.lastPathComponent)
        guard identity == expectedIdentity, identity.owner == getuid(),
              mode & mode_t(S_IFMT) == mode_t(S_IFREG), mode & 0o077 == 0,
              file.deletingLastPathComponent().standardizedFileURL == root else {
            throw FixtureFailure(description: "Fixture access refused because an entry was not an owned regular file under the private root.")
        }
    }

    private func recordNewRegularFile(_ file: URL) throws -> FileIdentity {
        let (identity, mode) = try Self.identity(relativeTo: try requireRootDescriptor(),
                                                  name: file.lastPathComponent)
        guard identity.owner == getuid(), mode & mode_t(S_IFMT) == mode_t(S_IFREG), mode & 0o077 == 0,
              file.deletingLastPathComponent().standardizedFileURL == root else {
            throw FixtureFailure(description: "The new fixture file did not remain a private regular file under its root.")
        }
        return identity
    }

    private func readRegularFile(named name: String, expectedIdentity: FileIdentity) throws -> Data {
        let descriptor = openat(try requireRootDescriptor(), name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw FixtureFailure(description: "Could not open a verified fixture file without following links.")
        }
        defer { _ = Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              Self.identity(from: info) == expectedIdentity,
              info.st_uid == getuid(), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_mode & 0o077 == 0 else {
            throw FixtureFailure(description: "Fixture read refused because the opened file identity changed.")
        }

        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count < 0, errno == EINTR { continue }
            guard count >= 0, result.count + count <= 64 * 1024 else {
                throw FixtureFailure(description: "A fixture file exceeded the bounded read limit or could not be read.")
            }
            if count == 0 { return result }
            result.append(contentsOf: buffer.prefix(count))
        }
    }

    private func requireRootDescriptor() throws -> Int32 {
        guard let rootDescriptor else {
            throw FixtureFailure(description: "The private fixture root descriptor is no longer available.")
        }
        return rootDescriptor
    }

    private func requireTemporaryDirectoryDescriptor() throws -> Int32 {
        guard let temporaryDirectoryDescriptor else {
            throw FixtureFailure(description: "The temporary fixture parent descriptor is no longer available.")
        }
        return temporaryDirectoryDescriptor
    }

    private static func identity(at url: URL) throws -> (FileIdentity, mode_t) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw FixtureFailure(description: "Could not verify a private fixture filesystem identity.")
        }
        return (identity(from: info), info.st_mode)
    }

    private static func identity(relativeTo directoryDescriptor: Int32,
                                 name: String) throws -> (FileIdentity, mode_t) {
        var info = stat()
        guard fstatat(directoryDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw FixtureFailure(description: "Could not verify an entry through its pinned fixture directory.")
        }
        return (identity(from: info), info.st_mode)
    }

    private static func identity(from info: stat) -> FileIdentity {
        FileIdentity(device: info.st_dev, inode: info.st_ino, owner: info.st_uid)
    }

    private static func createExclusiveFile(relativeTo directoryDescriptor: Int32,
                                            name: String,
                                            contents: Data) throws -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else {
            throw FixtureFailure(description: "The fixture writer rejected a non-basename path component.")
        }
        let descriptor = openat(directoryDescriptor, name,
                                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            if errno == EEXIST { return false }
            throw FixtureFailure(description: "Could not create an exclusive file inside the private fixture root.")
        }

        var descriptorOpen = true
        var completed = false
        defer {
            if descriptorOpen { _ = Darwin.close(descriptor) }
            if !completed { _ = unlinkat(directoryDescriptor, name, 0) }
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

    private static func removeFreshRootAfterSetupFailure(_ candidate: URL,
                                                         expectedRootIdentity: FileIdentity?,
                                                         expectedMarkerIdentity: FileIdentity?,
                                                         temporaryDirectoryDescriptor: Int32,
                                                         rootDescriptor: Int32) throws {
        guard let expectedRootIdentity,
              let (pathIdentity, pathMode) = try? identity(at: candidate),
              pathIdentity == expectedRootIdentity, pathIdentity.owner == getuid(),
              pathMode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw FixtureFailure(description: "Fixture setup cleanup refused because the new root identity could not be verified.")
        }

        if rootDescriptor >= 0, let expectedMarkerIdentity,
           let (markerIdentity, markerMode) = try? identity(relativeTo: rootDescriptor,
                                                            name: ".maccontrol-dialog-fixture-owner"),
           markerIdentity == expectedMarkerIdentity,
           markerMode & mode_t(S_IFMT) == mode_t(S_IFREG), markerMode & 0o077 == 0 {
            guard unlinkat(rootDescriptor, ".maccontrol-dialog-fixture-owner", 0) == 0 else {
                throw FixtureFailure(description: "Fixture setup cleanup could not unlink its verified ownership marker.")
            }
        }

        if temporaryDirectoryDescriptor >= 0 {
            let (entryIdentity, entryMode) = try identity(relativeTo: temporaryDirectoryDescriptor,
                                                          name: candidate.lastPathComponent)
            guard entryIdentity == expectedRootIdentity, entryMode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  unlinkat(temporaryDirectoryDescriptor, candidate.lastPathComponent, AT_REMOVEDIR) == 0 else {
                throw FixtureFailure(description: "Fixture setup cleanup refused recursive removal of a changed or nonempty root.")
            }
        } else {
            guard rmdir(candidate.path) == 0 else {
                throw FixtureFailure(description: "Fixture setup cleanup refused recursive removal of a nonempty root.")
            }
        }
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
                try root.verifyCleanupRefusesAndPreservesUnexpectedChild()
                try root.cleanup()
            } catch {
                do { try root.cleanup() }
                catch { throw FixtureFailure(description: "Dialog receiver checks failed and private fixture cleanup was not verified.") }
                throw error
            }
            print("DialogFileReceiverIntegration passed: exact fixture selection, ambiguous-selection rejection, cancel with zero writes, overwrite refusal with unchanged sentinel bytes, and refusal/preservation of an unexpected cleanup child. No native panel, GUI, MCP server, or user file was used.")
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
