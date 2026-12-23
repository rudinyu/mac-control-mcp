import AppKit
import Darwin
import Foundation
import ImageIO

enum ClipboardFileTransferError: Error, LocalizedError {
    case invalidPath
    case unsupportedType
    case invalidClipboardFormat
    case missingClipboardFormat
    case ambiguousClipboardItems
    case tooLarge
    case changedDuringRead
    case invalidContent
    case clipboardUnsafe
    case pasteboardWriteFailed

    var errorDescription: String? {
        switch self {
        case .invalidPath:
            return "file_path must name an absolute path to a regular local, non-symlink file."
        case .unsupportedType:
            return "Only .png and .rtf files are supported."
        case .invalidClipboardFormat:
            return "format must be exactly png or rtf."
        case .missingClipboardFormat:
            return "The current clipboard does not contain the selected format."
        case .ambiguousClipboardItems:
            return "The current clipboard must contain exactly one item for a safe paste."
        case .tooLarge:
            return "The selected payload exceeds the size limit for its format."
        case .changedDuringRead:
            return "The selected source changed while it was being read; no paste was attempted."
        case .invalidContent:
            return "The selected content is not a valid supported PNG or RTF payload."
        case .clipboardUnsafe:
            return "The existing clipboard could not be preserved safely; no paste was attempted."
        case .pasteboardWriteFailed:
            return "The selected payload could not be placed on the clipboard; no paste was attempted."
        }
    }
}

struct ClipboardFilePayload {
    enum Format: String {
        case png
        case rtf

        var pasteboardType: NSPasteboard.PasteboardType {
            switch self {
            case .png: NSPasteboard.PasteboardType("public.png")
            case .rtf: NSPasteboard.PasteboardType("public.rtf")
            }
        }

        var maximumBytes: Int {
            switch self {
            case .png: 16 * 1_024 * 1_024
            case .rtf: 4 * 1_024 * 1_024
            }
        }
    }

    static let maximumPNGBytes = Format.png.maximumBytes
    static let maximumRTFBytes = Format.rtf.maximumBytes
    static let maximumPNGPixelCount = 16_777_216
    static let maximumRTFCharacters = 1_000_000
    static let maximumPreservedClipboardBytes = 40_000_000

    let format: Format
    let data: Data
    let sourceChangeCount: Int?

    init(format: Format, data: Data, sourceChangeCount: Int? = nil) {
        self.format = format
        self.data = data
        self.sourceChangeCount = sourceChangeCount
    }

    var byteCount: Int { data.count }

    static func load(path: String) throws -> ClipboardFilePayload {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw ClipboardFileTransferError.invalidPath
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .volumeIsLocalKey, .fileSizeKey,
                .contentModificationDateKey
            ])
        } catch {
            throw ClipboardFileTransferError.invalidPath
        }
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              values.volumeIsLocal == true,
              let reportedSize = values.fileSize,
              reportedSize > 0 else {
            throw ClipboardFileTransferError.invalidPath
        }

        let format: Format
        switch url.pathExtension.lowercased() {
        case "png": format = .png
        case "rtf": format = .rtf
        default: throw ClipboardFileTransferError.unsupportedType
        }
        guard reportedSize <= format.maximumBytes else { throw ClipboardFileTransferError.tooLarge }

        // Open without following a final-component symlink, then verify and read the opened inode rather
        // than reopening the URL through FileHandle after the metadata checks above.
        let descriptor = try openFileDescriptor(path: path)
        defer { _ = close(descriptor) }

        var before = stat()
        guard fstat(descriptor, &before) == 0,
              mode_t(before.st_mode & S_IFMT) == S_IFREG,
              before.st_size > 0,
              before.st_size == reportedSize,
              before.st_size <= format.maximumBytes else {
            throw ClipboardFileTransferError.invalidPath
        }

        var data = Data()
        data.reserveCapacity(reportedSize)
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw ClipboardFileTransferError.changedDuringRead
            }
            guard data.count <= format.maximumBytes - count else {
                throw ClipboardFileTransferError.tooLarge
            }
            data.append(contentsOf: buffer.prefix(count))
        }

        var after = stat()
        guard fstat(descriptor, &after) == 0,
              after.st_dev == before.st_dev,
              after.st_ino == before.st_ino,
              after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
              data.count == reportedSize else {
            throw ClipboardFileTransferError.changedDuringRead
        }

        try validateContent(data, format: format)
        return ClipboardFilePayload(format: format, data: data)
    }

    static func readClipboard(formatName: String, from pasteboard: NSPasteboard) throws -> ClipboardFilePayload {
        let initialChangeCount = pasteboard.changeCount
        let items = pasteboard.pasteboardItems ?? []
        return try readClipboard(formatName: formatName,
                                 itemCount: items.count,
                                 initialChangeCount: initialChangeCount,
                                 currentChangeCount: { pasteboard.changeCount },
                                 selectedData: { format in
                                     items.first?.data(forType: format.pasteboardType)
                                 })
    }

    static func readClipboard(formatName: String,
                              itemCount: Int,
                              initialChangeCount: Int,
                              currentChangeCount: () -> Int,
                              selectedData: (Format) -> Data?) throws -> ClipboardFilePayload {
        guard let format = Format(rawValue: formatName) else {
            throw ClipboardFileTransferError.invalidClipboardFormat
        }

        guard itemCount == 1 else {
            if itemCount == 0 { throw ClipboardFileTransferError.missingClipboardFormat }
            throw ClipboardFileTransferError.ambiguousClipboardItems
        }
        guard currentChangeCount() == initialChangeCount else {
            throw ClipboardFileTransferError.changedDuringRead
        }

        // Read exactly one item and only the explicitly selected pasteboard type.
        let data = selectedData(format)
        guard currentChangeCount() == initialChangeCount else {
            throw ClipboardFileTransferError.changedDuringRead
        }
        guard let data else {
            throw ClipboardFileTransferError.missingClipboardFormat
        }
        guard data.count <= format.maximumBytes else {
            throw ClipboardFileTransferError.tooLarge
        }
        guard !data.isEmpty else { throw ClipboardFileTransferError.invalidContent }

        try validateContent(data, format: format)
        guard currentChangeCount() == initialChangeCount else {
            throw ClipboardFileTransferError.changedDuringRead
        }
        return ClipboardFilePayload(format: format, data: data, sourceChangeCount: initialChangeCount)
    }

    // Resolve every component from a pinned directory descriptor. Checking URL symlinks before `open(path)`
    // is insufficient: a parent directory could be replaced by a symlink between those operations.
    static func openFileDescriptor(path: String) throws -> Int32 {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw ClipboardFileTransferError.invalidPath
        }
        let rawComponents = path.split(separator: "/", omittingEmptySubsequences: false)
        guard rawComponents.first == "",
              rawComponents.count > 1,
              rawComponents.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ClipboardFileTransferError.invalidPath
        }
        let components = rawComponents.dropFirst().map(String.init)
        guard let fileName = components.last else { throw ClipboardFileTransferError.invalidPath }

        var directory = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw ClipboardFileTransferError.invalidPath }
        for component in components.dropLast() {
            let next = component.withCString {
                openat(directory, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            _ = close(directory)
            guard next >= 0 else { throw ClipboardFileTransferError.invalidPath }
            directory = next
        }

        let descriptor = fileName.withCString {
            openat(directory, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        _ = close(directory)
        guard descriptor >= 0 else { throw ClipboardFileTransferError.invalidPath }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              mode_t(metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_size > 0 else {
            _ = close(descriptor)
            throw ClipboardFileTransferError.invalidPath
        }
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            _ = close(descriptor)
            throw ClipboardFileTransferError.invalidPath
        }
        return descriptor
    }

    func makePasteboardItem() throws -> NSPasteboardItem {
        let item = NSPasteboardItem()
        let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        guard item.setData(data, forType: format.pasteboardType),
              item.setData(Data(), forType: transientType),
              item.setData(Data(), forType: concealedType) else {
            throw ClipboardFileTransferError.pasteboardWriteFailed
        }
        return item
    }

    private static func validatePNG(_ data: Data) throws {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.starts(with: signature),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let rawProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil),
              let properties = rawProperties as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0,
              width <= maximumPNGPixelCount / height,
              width <= 32_768, height <= 32_768,
              CGImageSourceCreateImageAtIndex(source, 0,
                                              [kCGImageSourceShouldCache: false] as CFDictionary) != nil else {
            throw ClipboardFileTransferError.invalidContent
        }
    }

    private static func validateRTF(_ data: Data) throws {
        guard data.starts(with: Data("{\\rtf".utf8)),
              data.last(where: { !$0.isASCIIWhitespace }) == 0x7D else {
            throw ClipboardFileTransferError.invalidContent
        }
        do {
            let richText = try NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
            )
            guard richText.length <= maximumRTFCharacters else {
                throw ClipboardFileTransferError.tooLarge
            }
        } catch let error as ClipboardFileTransferError {
            throw error
        } catch {
            throw ClipboardFileTransferError.invalidContent
        }
    }

    private static func validateContent(_ data: Data, format: Format) throws {
        switch format {
        case .png: try validatePNG(data)
        case .rtf: try validateRTF(data)
        }
    }
}

enum ClipboardSourceReadPolicy {
    static func sourceStillCurrent(sourceChangeCount: Int?, currentChangeCount: Int) -> Bool {
        sourceChangeCount == nil || sourceChangeCount == currentChangeCount
    }
}

struct ClipboardSnapshot {
    let items: [NSPasteboardItem]
    let changeCount: Int

    static func capture(from pasteboard: NSPasteboard) throws -> ClipboardSnapshot {
        let initialChangeCount = pasteboard.changeCount
        var copies: [NSPasteboardItem] = []
        var totalBytes = 0
        for original in pasteboard.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in original.types {
                guard let data = original.data(forType: type),
                      data.count <= ClipboardFilePayload.maximumPreservedClipboardBytes - totalBytes else {
                    throw ClipboardFileTransferError.clipboardUnsafe
                }
                totalBytes += data.count
                guard copy.setData(data, forType: type) else {
                    throw ClipboardFileTransferError.clipboardUnsafe
                }
            }
            copies.append(copy)
        }
        guard pasteboard.changeCount == initialChangeCount else {
            throw ClipboardFileTransferError.clipboardUnsafe
        }
        return ClipboardSnapshot(items: copies, changeCount: initialChangeCount)
    }

    @discardableResult
    func restore(to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return items.isEmpty || pasteboard.writeObjects(items)
    }
}

enum ClipboardStaging {
    struct Replacement {
        let placed: Bool
        /// The clipboard's change count after this process cleared it. Any other count means another app wrote to it.
        let clearedChangeCount: Int
    }

    /// macOS refuses writeObjects from a process that has not cleared the clipboard since another app wrote to it.
    static func replaceContents(of pasteboard: NSPasteboard, with item: NSPasteboardItem) -> Replacement {
        let clearedChangeCount = pasteboard.clearContents()
        return Replacement(placed: pasteboard.writeObjects([item]), clearedChangeCount: clearedChangeCount)
    }
}

/// Whether the field that should have received a paste shows it.
enum PasteReadback: Equatable {
    case changed
    case unchanged
    case unknown

    struct State: Equatable {
        let value: String?
        let selectionLocation: Int?
        let selectionLength: Int?
        /// The value is only the start of a longer text.
        let isPartial: Bool
    }

    /// An image can be left out of a field's text, so text alone never proves that nothing was pasted:
    /// a paste also moves the insertion point.
    static func compare(before: State?, after: State?) -> PasteReadback {
        guard let before, let after else { return .unknown }
        if let old = before.value, let new = after.value, old != new { return .changed }
        guard let oldLocation = before.selectionLocation, let oldLength = before.selectionLength,
              let newLocation = after.selectionLocation, let newLength = after.selectionLength else { return .unknown }
        if oldLocation != newLocation || oldLength != newLength { return .changed }
        guard before.value != nil, after.value != nil, !before.isPartial, !after.isPartial else { return .unknown }
        return .unchanged
    }
}

enum ClipboardRestorePolicy {
    static func newerClipboardChangeObserved(temporaryChangeCount: Int, currentChangeCount: Int) -> Bool {
        currentChangeCount != temporaryChangeCount
    }

    static func shouldRestore(temporaryChangeCount: Int, currentChangeCount: Int) -> Bool {
        !newerClipboardChangeObserved(temporaryChangeCount: temporaryChangeCount,
                                      currentChangeCount: currentChangeCount)
    }
}

private extension UInt8 {
    var isASCIIWhitespace: Bool {
        self == 0x20 || self == 0x09 || self == 0x0A || self == 0x0D
    }
}
