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

        precondition(ClipboardRestorePolicy.shouldRestore(temporaryChangeCount: 7, currentChangeCount: 7))
        precondition(!ClipboardRestorePolicy.shouldRestore(temporaryChangeCount: 7, currentChangeCount: 8),
                     "a newer user clipboard change must be preserved")
        precondition(!ClipboardRestorePolicy.newerClipboardChangeObserved(temporaryChangeCount: 7, currentChangeCount: 7))
        precondition(ClipboardRestorePolicy.newerClipboardChangeObserved(temporaryChangeCount: 7, currentChangeCount: 8),
                     "a changed count is evidence that clipboard contents must not be overwritten")

        print("Clipboard file transfer tests passed")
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
