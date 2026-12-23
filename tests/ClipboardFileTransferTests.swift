import AppKit
import Foundation

@main
struct ClipboardFileTransferTests {
    static func main() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("clipboard-file-transfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let pngData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX3sAAAAASUVORK5CYII=")!
        let pngURL = root.appendingPathComponent("sample.png")
        try pngData.write(to: pngURL)
        let png = try ClipboardFilePayload.load(path: pngURL.path)
        precondition(png.format == .png && png.byteCount == pngData.count)
        let pngItem = try png.makePasteboardItem()
        precondition(pngItem.data(forType: .png) == pngData)
        precondition(pngItem.data(forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) != nil)
        precondition(pngItem.data(forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) != nil)
        let linkURL = root.appendingPathComponent("linked.png")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: pngURL)
        try rejected(.invalidPath) { try ClipboardFilePayload.load(path: linkURL.path) }
        let linkedDirectoryTarget = root.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: linkedDirectoryTarget, withIntermediateDirectories: true)
        try pngData.write(to: linkedDirectoryTarget.appendingPathComponent("sample.png"))
        let linkedDirectory = root.appendingPathComponent("linked-directory", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedDirectory, withDestinationURL: linkedDirectoryTarget)
        let intermediateLinkPath = linkedDirectory.appendingPathComponent("sample.png").path
        try rejected(.invalidPath) {
            let descriptor = try ClipboardFilePayload.openFileDescriptor(path: intermediateLinkPath)
            _ = close(descriptor)
            return 0
        }

        let rtfData = Data("{\\rtf1\\ansi Hello {\\b bold}.}".utf8)
        let rtfURL = root.appendingPathComponent("sample.rtf")
        try rtfData.write(to: rtfURL)
        let rtf = try ClipboardFilePayload.load(path: rtfURL.path)
        precondition(rtf.format == .rtf && rtf.byteCount == rtfData.count)
        let rtfItem = try rtf.makePasteboardItem()
        precondition(rtfItem.data(forType: NSPasteboard.PasteboardType("public.rtf")) == rtfData)

        var simulatedChangeCount = 7
        var selectedFormats: [ClipboardFilePayload.Format] = []
        let clipboardPNG = try ClipboardFilePayload.readClipboard(
            formatName: "png", itemCount: 1, initialChangeCount: simulatedChangeCount,
            currentChangeCount: { simulatedChangeCount },
            selectedData: { format in
                selectedFormats.append(format)
                return format == .png ? pngData : rtfData
            })
        precondition(clipboardPNG.format == .png && clipboardPNG.data == pngData)
        precondition(clipboardPNG.sourceChangeCount == 7)
        precondition(selectedFormats == [.png], "only the selected type may be read for the source payload")
        selectedFormats.removeAll()
        let clipboardRTF = try ClipboardFilePayload.readClipboard(
            formatName: "rtf", itemCount: 1, initialChangeCount: simulatedChangeCount,
            currentChangeCount: { simulatedChangeCount },
            selectedData: { format in
                selectedFormats.append(format)
                return format == .rtf ? rtfData : pngData
            })
        precondition(clipboardRTF.format == .rtf && clipboardRTF.data == rtfData)
        precondition(selectedFormats == [.rtf], "RTF selection must not read another source type")
        try rejected(.invalidClipboardFormat) {
            try ClipboardFilePayload.readClipboard(formatName: "PNG", itemCount: 1,
                                                    initialChangeCount: simulatedChangeCount,
                                                    currentChangeCount: { simulatedChangeCount },
                                                    selectedData: { _ in
                                                        preconditionFailure("invalid formats must not read the source")
                                                    })
        }

        try rejected(.missingClipboardFormat) {
            try ClipboardFilePayload.readClipboard(formatName: "rtf", itemCount: 0,
                                                    initialChangeCount: simulatedChangeCount,
                                                    currentChangeCount: { simulatedChangeCount },
                                                    selectedData: { _ in
                                                        preconditionFailure("empty source must not request a type")
                                                    })
        }

        try rejected(.ambiguousClipboardItems) {
            try ClipboardFilePayload.readClipboard(formatName: "png", itemCount: 2,
                                                    initialChangeCount: simulatedChangeCount,
                                                    currentChangeCount: { simulatedChangeCount },
                                                    selectedData: { _ in
                                                        preconditionFailure("ambiguous sources must not request a type")
                                                    })
        }

        try rejected(.invalidContent) {
            try ClipboardFilePayload.readClipboard(formatName: "png", itemCount: 1,
                                                    initialChangeCount: simulatedChangeCount,
                                                    currentChangeCount: { simulatedChangeCount },
                                                    selectedData: { _ in Data("not a png".utf8) })
        }

        try rejected(.tooLarge) {
            try ClipboardFilePayload.readClipboard(formatName: "rtf", itemCount: 1,
                                                    initialChangeCount: simulatedChangeCount,
                                                    currentChangeCount: { simulatedChangeCount },
                                                    selectedData: { _ in Data(repeating: 0, count: ClipboardFilePayload.maximumRTFBytes + 1) })
        }

        var clipboardReadStarted = false
        try rejected(.changedDuringRead) {
            try ClipboardFilePayload.readClipboard(
                formatName: "png", itemCount: 1, initialChangeCount: simulatedChangeCount,
                currentChangeCount: { simulatedChangeCount + 1 },
                selectedData: { _ in
                    clipboardReadStarted = true
                    return pngData
                })
        }
        precondition(!clipboardReadStarted, "a source changed before payload read must be rejected first")
        simulatedChangeCount = 7
        var postValidationCountChecks = 0
        try rejected(.changedDuringRead) {
            try ClipboardFilePayload.readClipboard(
                formatName: "png", itemCount: 1, initialChangeCount: simulatedChangeCount,
                currentChangeCount: {
                    postValidationCountChecks += 1
                    return postValidationCountChecks < 3 ? simulatedChangeCount : simulatedChangeCount + 1
                },
                selectedData: { _ in pngData })
        }
        precondition(ClipboardSourceReadPolicy.sourceStillCurrent(sourceChangeCount: 7, currentChangeCount: 7),
                     "the source clipboard must still match before preservation begins")
        precondition(!ClipboardSourceReadPolicy.sourceStillCurrent(sourceChangeCount: 7, currentChangeCount: 8),
                     "a newer source clipboard must not be overwritten or pasted")
        precondition(ClipboardSourceReadPolicy.sourceStillCurrent(sourceChangeCount: nil, currentChangeCount: 8),
                     "file payloads do not pin an earlier clipboard change count")

        try rejected(.invalidPath) { try ClipboardFilePayload.load(path: "relative.png") }
        let mismatchURL = root.appendingPathComponent("mismatch.rtf")
        try pngData.write(to: mismatchURL)
        try rejected(.invalidContent) { try ClipboardFilePayload.load(path: mismatchURL.path) }
        let unsupportedURL = root.appendingPathComponent("sample.txt")
        try Data("not supported".utf8).write(to: unsupportedURL)
        try rejected(.unsupportedType) { try ClipboardFilePayload.load(path: unsupportedURL.path) }
        let malformedRTFURL = root.appendingPathComponent("malformed.rtf")
        try Data("plain text".utf8).write(to: malformedRTFURL)
        try rejected(.invalidContent) { try ClipboardFilePayload.load(path: malformedRTFURL.path) }
        let oversizedRTFURL = root.appendingPathComponent("large.rtf")
        try Data(repeating: 0, count: ClipboardFilePayload.maximumRTFBytes + 1).write(to: oversizedRTFURL)
        try rejected(.tooLarge) { try ClipboardFilePayload.load(path: oversizedRTFURL.path) }

        typealias Field = PasteReadback.State
        let empty = Field(value: "", selectionLocation: 0, selectionLength: 0, isPartial: false)
        let pasted = Field(value: "x", selectionLocation: 1, selectionLength: 0, isPartial: false)
        let imageOnly = Field(value: "", selectionLocation: 1, selectionLength: 0, isPartial: false)
        let noSelection = Field(value: "", selectionLocation: nil, selectionLength: nil, isPartial: false)
        let noText = Field(value: nil, selectionLocation: 0, selectionLength: 0, isPartial: false)
        let partial = Field(value: "", selectionLocation: 0, selectionLength: 0, isPartial: true)
        precondition(PasteReadback.compare(before: empty, after: empty) == .unchanged)
        precondition(PasteReadback.compare(before: empty, after: pasted) == .changed)
        precondition(PasteReadback.compare(before: empty, after: imageOnly) == .changed,
                     "an image may show only as a moved insertion point")
        for unreadable in [nil, noSelection, noText, partial] {
            precondition(PasteReadback.compare(before: unreadable, after: unreadable) == .unknown,
                         "a field that cannot be fully compared must not count as unchanged")
        }
        precondition(ClipboardRestorePolicy.shouldRestore(temporaryChangeCount: 7, currentChangeCount: 7))
        precondition(!ClipboardRestorePolicy.shouldRestore(temporaryChangeCount: 7, currentChangeCount: 8),
                     "a newer user clipboard change must be preserved")
        precondition(!ClipboardRestorePolicy.newerClipboardChangeObserved(temporaryChangeCount: 7, currentChangeCount: 7))
        precondition(ClipboardRestorePolicy.newerClipboardChangeObserved(temporaryChangeCount: 7, currentChangeCount: 8),
                     "a changed count is evidence that clipboard contents must not be overwritten")

        if ProcessInfo.processInfo.environment["MACCONTROL_RUN_PRIVATE_PASTEBOARD_RECEIVER_TESTS"] == "1" {
            try testNamedPasteboardReceiverAndRestore(png: png, pngData: pngData,
                                                      rtf: rtf, rtfData: rtfData)
            try testNamedPasteboardPreservesNewerUpdate(png: png, pngData: pngData)
        } else {
            print("Private named-pasteboard receiver integration skipped; NSPasteboard.general is never accessed by this test.")
        }

        if ProcessInfo.processInfo.environment["MACCONTROL_RUN_NAMED_PASTEBOARD_SOURCE_TESTS"] == "1" {
            try testNamedPasteboardSourceRead(pngData: pngData, rtfData: rtfData)
            print("Named-pasteboard source integration passed.")
        } else {
            print("Named-pasteboard source integration skipped; it uses only a UUID-unique synthetic pasteboard.")
        }

        print("Clipboard file transfer tests passed")
    }

    private static func testNamedPasteboardSourceRead(pngData: Data, rtfData: Data) throws {
        let pasteboard = uniqueNamedPasteboard()
        defer {
            pasteboard.clearContents()
            pasteboard.releaseGlobally()
        }

        let markerType = NSPasteboard.PasteboardType("com.rudinyu.mac-control-mcp.clipboard-tests.marker")
        let markerData = Data("synthetic-source-marker".utf8)
        let expectedData: [NSPasteboard.PasteboardType: Data] = [
            .png: pngData,
            NSPasteboard.PasteboardType("public.rtf"): rtfData,
            markerType: markerData,
        ]

        let sourceItem = NSPasteboardItem()
        for (type, data) in expectedData {
            precondition(sourceItem.setData(data, forType: type))
        }
        precondition(pasteboard.writeObjects([sourceItem]))

        let baseline = try captureNamedPasteboardSourceBaseline(
            pasteboard, expectedData: expectedData)
        let sourceChangeCount = baseline.changeCount
        try assertNamedPasteboardSourceUnchanged(
            pasteboard, baseline: baseline, expectedData: expectedData, stage: .initial)

        let png = try ClipboardFilePayload.readClipboard(formatName: "png", from: pasteboard)
        precondition(png.format == .png && png.data == pngData,
                     "the production source reader must return the exact synthetic PNG bytes")
        precondition(png.sourceChangeCount == sourceChangeCount,
                     "the PNG payload must bind to the source board change count")
        try assertNamedPasteboardSourceUnchanged(
            pasteboard, baseline: baseline, expectedData: expectedData, stage: .afterPNG)

        let rtf = try ClipboardFilePayload.readClipboard(formatName: "rtf", from: pasteboard)
        precondition(rtf.format == .rtf && rtf.data == rtfData,
                     "the production source reader must return the exact synthetic RTF bytes")
        precondition(rtf.sourceChangeCount == sourceChangeCount,
                     "the RTF payload must bind to the source board change count")
        try assertNamedPasteboardSourceUnchanged(
            pasteboard, baseline: baseline, expectedData: expectedData, stage: .afterRTF)
    }

    private struct NamedPasteboardSourceBaseline {
        let changeCount: Int
        let types: Set<NSPasteboard.PasteboardType>
        let dataByType: [NSPasteboard.PasteboardType: Data]
    }

    private enum NamedPasteboardSourceStage: String {
        case initial
        case afterPNG = "after-png"
        case afterRTF = "after-rtf"
    }

    private enum NamedPasteboardSourceInvariant: String {
        case changeCountBefore
        case itemsUnavailable
        case itemCount
        case requiredTypesMissing
        case baselineDataUnavailable
        case typesChanged
        case expectedDataChanged
        case baselineDataChanged
        case changeCountAfter
    }

    private static func captureNamedPasteboardSourceBaseline(
        _ pasteboard: NSPasteboard,
        expectedData: [NSPasteboard.PasteboardType: Data]) throws -> NamedPasteboardSourceBaseline {
        let changeCount = pasteboard.changeCount
        guard let items = pasteboard.pasteboardItems else {
            throw namedPasteboardSourceFailure(stage: .initial, invariant: .itemsUnavailable)
        }
        guard items.count == 1 else {
            throw namedPasteboardSourceFailure(stage: .initial, invariant: .itemCount)
        }

        let types = Set(items[0].types)
        guard Set(expectedData.keys).isSubset(of: types) else {
            throw namedPasteboardSourceFailure(stage: .initial, invariant: .requiredTypesMissing)
        }

        var dataByType: [NSPasteboard.PasteboardType: Data] = [:]
        for type in types {
            guard let data = items[0].data(forType: type) else {
                throw namedPasteboardSourceFailure(stage: .initial, invariant: .baselineDataUnavailable)
            }
            dataByType[type] = data
        }
        guard expectedData.allSatisfy({ type, data in dataByType[type] == data }) else {
            throw namedPasteboardSourceFailure(stage: .initial, invariant: .expectedDataChanged)
        }
        guard pasteboard.changeCount == changeCount else {
            throw namedPasteboardSourceFailure(stage: .initial, invariant: .changeCountAfter)
        }
        return NamedPasteboardSourceBaseline(changeCount: changeCount, types: types,
                                             dataByType: dataByType)
    }

    private static func assertNamedPasteboardSourceUnchanged(
        _ pasteboard: NSPasteboard,
        baseline: NamedPasteboardSourceBaseline,
        expectedData: [NSPasteboard.PasteboardType: Data],
        stage: NamedPasteboardSourceStage) throws {
        guard pasteboard.changeCount == baseline.changeCount else {
            throw namedPasteboardSourceFailure(stage: stage, invariant: .changeCountBefore)
        }
        guard let items = pasteboard.pasteboardItems else {
            throw namedPasteboardSourceFailure(stage: stage, invariant: .itemsUnavailable)
        }
        guard items.count == 1 else {
            throw namedPasteboardSourceFailure(stage: stage, invariant: .itemCount)
        }
        guard Set(items[0].types) == baseline.types else {
            throw namedPasteboardSourceFailure(stage: stage, invariant: .typesChanged)
        }
        guard expectedData.allSatisfy({ type, data in items[0].data(forType: type) == data }) else {
            throw namedPasteboardSourceFailure(stage: stage, invariant: .expectedDataChanged)
        }
        guard baseline.dataByType.allSatisfy({ type, data in items[0].data(forType: type) == data }) else {
            throw namedPasteboardSourceFailure(stage: stage, invariant: .baselineDataChanged)
        }
        guard pasteboard.changeCount == baseline.changeCount else {
            throw namedPasteboardSourceFailure(stage: stage, invariant: .changeCountAfter)
        }
    }

    private static func namedPasteboardSourceFailure(
        stage: NamedPasteboardSourceStage,
        invariant: NamedPasteboardSourceInvariant) -> NSError {
        NSError(domain: "ClipboardFileTransferTests", code: 4,
                userInfo: [NSLocalizedDescriptionKey:
                            "Named source board invariant failed: stage=\(stage.rawValue); check=\(invariant.rawValue)."])
    }

    private static func testNamedPasteboardReceiverAndRestore(png: ClipboardFilePayload,
                                                              pngData: Data,
                                                              rtf: ClipboardFilePayload,
                                                              rtfData: Data) throws {
        let pasteboard = uniqueNamedPasteboard()
        defer {
            pasteboard.clearContents()
            pasteboard.releaseGlobally()
        }

        let original = NSPasteboardItem()
        precondition(original.setString("synthetic-original-clipboard", forType: .string))
        precondition(pasteboard.writeObjects([original]))

        for (payload, type, expectedData) in [
            (png, NSPasteboard.PasteboardType.png, pngData),
            (rtf, NSPasteboard.PasteboardType("public.rtf"), rtfData),
        ] {
            let originalSnapshot = try ClipboardSnapshot.capture(from: pasteboard)
            let payloadItem = try payload.makePasteboardItem()
            let replacement = ClipboardStaging.replaceContents(of: pasteboard, with: payloadItem)
            precondition(replacement.placed && replacement.clearedChangeCount == pasteboard.changeCount,
                         "a filled clipboard must accept the payload")
            let stagedChangeCount = pasteboard.changeCount

            // This is the synthetic receiver: it reads the item from an isolated named board,
            // not NSPasteboard.general and not an application UI.
            guard let items = pasteboard.pasteboardItems, items.count == 1,
                  items[0].types.contains(type),
                  items[0].data(forType: type) == expectedData,
                  items[0].data(forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) != nil,
                  items[0].data(forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) != nil,
                  pasteboard.changeCount == stagedChangeCount else {
                throw NSError(domain: "ClipboardFileTransferTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "The synthetic receiver did not read the exact staged payload and privacy markers."])
            }

            precondition(ClipboardRestorePolicy.shouldRestore(
                temporaryChangeCount: stagedChangeCount,
                currentChangeCount: pasteboard.changeCount))
            precondition(originalSnapshot.restore(to: pasteboard))
            precondition(pasteboard.string(forType: .string) == "synthetic-original-clipboard",
                         "the original synthetic pasteboard contents must be restored after receiver readback")
        }
    }

    private static func testNamedPasteboardPreservesNewerUpdate(png: ClipboardFilePayload,
                                                                pngData: Data) throws {
        let pasteboard = uniqueNamedPasteboard()
        defer {
            pasteboard.clearContents()
            pasteboard.releaseGlobally()
        }

        let original = NSPasteboardItem()
        precondition(original.setString("synthetic-original-clipboard", forType: .string))
        precondition(pasteboard.writeObjects([original]))
        let originalSnapshot = try ClipboardSnapshot.capture(from: pasteboard)

        pasteboard.clearContents()
        let payloadItem = try png.makePasteboardItem()
        precondition(pasteboard.writeObjects([payloadItem]))
        let stagedChangeCount = pasteboard.changeCount
        guard let stagedItems = pasteboard.pasteboardItems, stagedItems.count == 1,
              stagedItems[0].data(forType: .png) == pngData,
              pasteboard.changeCount == stagedChangeCount else {
            throw NSError(domain: "ClipboardFileTransferTests", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "The synthetic receiver did not read the staged PNG before the newer-update check."])
        }

        let newerUpdate = NSPasteboardItem()
        precondition(newerUpdate.setString("synthetic-newer-clipboard-update", forType: .string))
        pasteboard.clearContents()
        precondition(pasteboard.writeObjects([newerUpdate]))
        guard !ClipboardRestorePolicy.shouldRestore(
            temporaryChangeCount: stagedChangeCount,
            currentChangeCount: pasteboard.changeCount),
              pasteboard.string(forType: .string) == "synthetic-newer-clipboard-update",
              originalSnapshot.changeCount != pasteboard.changeCount else {
            throw NSError(domain: "ClipboardFileTransferTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "The synthetic receiver update was not recognized as newer clipboard state."])
        }
        // Deliberately do not restore the snapshot: production must leave a newer update untouched.

        // A write that is refused because of a newer update must not be answered with a restore either.
        let replacement = ClipboardStaging.replaceContents(of: pasteboard, with: try png.makePasteboardItem())
        pasteboard.clearContents()
        precondition(pasteboard.setString("synthetic-newer-clipboard-update", forType: .string))
        precondition(!ClipboardRestorePolicy.shouldRestore(temporaryChangeCount: replacement.clearedChangeCount,
                                                           currentChangeCount: pasteboard.changeCount),
                     "a change after the clear must count as newer")
    }

    private static func uniqueNamedPasteboard() -> NSPasteboard {
        let name = NSPasteboard.Name("com.rudinyu.mac-control-mcp.clipboard-tests.\(UUID().uuidString)")
        let pasteboard = NSPasteboard(name: name)
        pasteboard.clearContents()
        return pasteboard
    }

    private static func rejected(_ expected: ClipboardFileTransferError,
                                 _ operation: () throws -> Any) throws {
        do {
            _ = try operation()
            preconditionFailure("Expected (expected)")
        } catch let error as ClipboardFileTransferError {
            precondition(String(describing: error) == String(describing: expected),
                         "Expected \(expected), got \(error)")
        }
    }
}
