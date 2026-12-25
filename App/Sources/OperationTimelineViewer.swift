import AppKit
import Compression
import CoreFoundation
import Darwin
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct OperationTimelineViewerEvent: Identifiable {
    let sequence: Int
    let operationPath: String
    let callKind: String
    let stepKind: String
    let durationMilliseconds: Int
    let state: String
    let action: String?
    let failureKind: String?
    let resultClassification: String?
    let toolReportedDelivery: String?

    var id: Int { sequence }
}

struct OperationTimelineViewerFrame: Identifiable {
    let eventSequence: Int
    let width: Int
    let height: Int
    let maskRectangles: [OperationTimelineViewerMaskRectangle]
    let image: NSImage

    var id: Int { eventSequence }
}

struct OperationTimelineViewerMaskRectangle {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

struct OperationTimelineViewerDocument {
    let events: [OperationTimelineViewerEvent]
    let frames: [OperationTimelineViewerFrame]
}

enum OperationTimelineViewerImportError: Error {
    case invalidExport
}

enum OperationTimelineViewerParser {
    private static let schema = "maccontrol.operation-timeline"
    private static let maxJSONBytes = OperationTimelineViewerFileReader.maxBytes
    private static let maxEvents = 256
    private static let maxDurationMilliseconds = 86_400_000
    private static let maxFrameDimension = 4_096
    private static let maxFramePixels = 4_000_000
    private static let maxFrames = 16
    private static let maxMaskRectangles = 64
    private static let maxFramePNGBytes = 2 * 1_024 * 1_024
    private static let maxTotalFrameBytes = 4 * 1_024 * 1_024

    private static let browserActions: Set<String> = [
        "click", "fill_text", "check", "uncheck", "select_option", "scroll_into_view", "navigate",
    ]
    private static let computerActions: Set<String> = [
        "screenshot", "zoom", "wait_region", "click", "double_click", "triple_click", "right_click",
        "middle_click", "drag", "move", "scroll", "type", "key",
    ]
    private static let nativeOperationKinds: [String: (callKind: String, stepKind: String)] = [
        "mac_find": ("snapshot", "locate"),
        "mac_ui_tree": ("snapshot", "readback"),
        "mac_menu_resolve": ("snapshot", "locate"),
        "mac_screenshot": ("snapshot", "readback"),
        "mac_screenshot_markup": ("snapshot", "readback"),
        "mac_ax_action": ("action", "action"),
        "mac_ax_select_text": ("action", "action"),
        "mac_mouse": ("action", "action"),
        "mac_scroll": ("action", "action"),
        "mac_type_text": ("action", "action"),
        "mac_key": ("action", "action"),
    ]

    static func parse(_ data: Data) throws -> OperationTimelineViewerDocument {
        do {
            guard data.count <= maxJSONBytes else { throw OperationTimelineViewerImportError.invalidExport }

            var duplicateKeyScanner = DuplicateKeyScanner(bytes: Array(data))
            try duplicateKeyScanner.validate()

            guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            return try parseEnvelope(envelope)
        } catch {
            throw OperationTimelineViewerImportError.invalidExport
        }
    }

    private static func parseEnvelope(_ envelope: [String: Any]) throws -> OperationTimelineViewerDocument {
        let version = integer(envelope["version"])
        guard let version, (1...4).contains(version), envelope["schema"] as? String == schema else {
            throw OperationTimelineViewerImportError.invalidExport
        }

        let baseEnvelopeKeys: Set<String> = ["schema", "version", "events"]
        let envelopeKeys = Set(envelope.keys)
        let allowsLegacyCount = version >= 2
        let legacyKey = "legacy_v1_event_count"
        let expectedKeys: Set<String>
        if version == 4 {
            expectedKeys = ["schema", "version", "events", "frames"]
        } else {
            expectedKeys = baseEnvelopeKeys
        }
        guard envelopeKeys == expectedKeys
                || (allowsLegacyCount && envelopeKeys == expectedKeys.union([legacyKey])) else {
            throw OperationTimelineViewerImportError.invalidExport
        }

        guard let rawEvents = envelope["events"] as? [Any], rawEvents.count <= maxEvents else {
            throw OperationTimelineViewerImportError.invalidExport
        }
        let legacyCount: Int
        if envelopeKeys.contains(legacyKey) {
            guard let value = integer(envelope[legacyKey]), value >= 1, value <= rawEvents.count else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            legacyCount = value
        } else {
            legacyCount = version == 1 ? rawEvents.count : 0
        }

        var events: [OperationTimelineViewerEvent] = []
        events.reserveCapacity(rawEvents.count)
        for (offset, rawEvent) in rawEvents.enumerated() {
            guard let object = rawEvent as? [String: Any] else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            events.append(try parseEvent(object, expectedSequence: offset + 1,
                                         version: version, isLegacyV1: offset + 1 <= legacyCount))
        }

        let frames: [OperationTimelineViewerFrame]
        if version == 4 {
            guard let rawFrames = envelope["frames"] as? [Any], rawFrames.count <= maxFrames else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            frames = try parseFrames(rawFrames, eventCount: events.count)
        } else {
            frames = []
        }
        return OperationTimelineViewerDocument(events: events, frames: frames)
    }

    private static func parseEvent(_ object: [String: Any],
                                   expectedSequence: Int,
                                   version: Int,
                                   isLegacyV1: Bool) throws -> OperationTimelineViewerEvent {
        let required: Set<String> = ["sequence", "operation_path", "call_kind", "step_kind", "duration_ms", "state"]
        var optional: Set<String> = []
        if version >= 1 { optional.insert("action") }
        if version >= 2 { optional.insert("failure_kind") }
        if version >= 3 { optional.formUnion(["result_classification", "tool_reported_delivery"]) }
        let keys = Set(object.keys)
        guard required.isSubset(of: keys), keys.isSubset(of: required.union(optional)) else {
            throw OperationTimelineViewerImportError.invalidExport
        }

        guard let sequence = integer(object["sequence"]), sequence == expectedSequence,
              let operationPath = object["operation_path"] as? String,
              ["browser_dom", "computer_use_visual", "native_mcp"].contains(operationPath),
              let callKind = object["call_kind"] as? String,
              ["snapshot", "action"].contains(callKind),
              let stepKind = object["step_kind"] as? String,
              ["locate", "action", "wait_visible_text", "readback", "navigate", "wait_for_locator",
               "wait_for_file_selected", "wait_for_snapshot_change"].contains(stepKind),
              let duration = integer(object["duration_ms"]), (0...maxDurationMilliseconds).contains(duration),
              let state = object["state"] as? String,
              ["transport_returned", "transport_raised"].contains(state) else {
            throw OperationTimelineViewerImportError.invalidExport
        }

        let action = try optionalString("action", in: object)
        let failureKind = try optionalString("failure_kind", in: object)
        let resultClassification = try optionalString("result_classification", in: object)
        let toolReportedDelivery = try optionalString("tool_reported_delivery", in: object)
        let failureKinds: Set<String> = ["timeout", "transport_error", "interrupted"]
        let resultClassifications: Set<String> = ["tool_reported_error", "tool_reported_delivery", "no_delivery_evidence"]
        let deliveries: Set<String> = ["delivered_true", "delivered_false", "delivered_unknown"]

        if let failureKind {
            guard failureKinds.contains(failureKind), state == "transport_raised" else {
                throw OperationTimelineViewerImportError.invalidExport
            }
        } else if version >= 2 && !isLegacyV1 && state == "transport_raised" {
            throw OperationTimelineViewerImportError.invalidExport
        }
        if let resultClassification {
            guard version >= 3, resultClassifications.contains(resultClassification),
                  ["computer_use_visual", "native_mcp"].contains(operationPath), state == "transport_returned" else {
                throw OperationTimelineViewerImportError.invalidExport
            }
        }
        if let toolReportedDelivery {
            guard version >= 3, deliveries.contains(toolReportedDelivery),
                  ["tool_reported_error", "tool_reported_delivery"].contains(resultClassification) else {
                throw OperationTimelineViewerImportError.invalidExport
            }
        }
        if resultClassification == "tool_reported_delivery" && toolReportedDelivery == nil {
            throw OperationTimelineViewerImportError.invalidExport
        }
        if resultClassification == "no_delivery_evidence" && toolReportedDelivery != nil {
            throw OperationTimelineViewerImportError.invalidExport
        }
        if isLegacyV1 && !keys.isDisjoint(with: ["failure_kind", "result_classification", "tool_reported_delivery"]) {
            throw OperationTimelineViewerImportError.invalidExport
        }

        if operationPath == "browser_dom" {
            if callKind == "action" && !["action", "navigate"].contains(stepKind) {
                throw OperationTimelineViewerImportError.invalidExport
            }
            if stepKind == "navigate" {
                guard callKind == "action", action == "navigate" else {
                    throw OperationTimelineViewerImportError.invalidExport
                }
            } else if stepKind == "action" {
                guard let action, browserActions.subtracting(["navigate"]).contains(action) else {
                    throw OperationTimelineViewerImportError.invalidExport
                }
            } else if action != nil {
                throw OperationTimelineViewerImportError.invalidExport
            }
        } else if operationPath == "computer_use_visual" {
            guard callKind == "action", stepKind == "action", let action, computerActions.contains(action) else {
                throw OperationTimelineViewerImportError.invalidExport
            }
        } else {
            guard let action, let expected = nativeOperationKinds[action],
                  expected.callKind == callKind, expected.stepKind == stepKind else {
                throw OperationTimelineViewerImportError.invalidExport
            }
        }

        return OperationTimelineViewerEvent(sequence: sequence, operationPath: operationPath,
                                            callKind: callKind, stepKind: stepKind,
                                            durationMilliseconds: duration, state: state,
                                            action: action, failureKind: failureKind,
                                            resultClassification: resultClassification,
                                            toolReportedDelivery: toolReportedDelivery)
    }

    private static func parseFrames(_ rawFrames: [Any], eventCount: Int) throws -> [OperationTimelineViewerFrame] {
        var frames: [OperationTimelineViewerFrame] = []
        frames.reserveCapacity(rawFrames.count)
        var previousSequence = 0
        var aggregateBytes = 0

        for rawFrame in rawFrames {
            guard let object = rawFrame as? [String: Any],
                  Set(object.keys) == Set(["event_sequence", "width", "height", "mask_rectangles", "png_base64"]),
                  let sequence = integer(object["event_sequence"]), sequence > previousSequence,
                  sequence <= eventCount,
                  let width = integer(object["width"]),
                  let height = integer(object["height"]), validDimensions(width, height),
                  let rawMasks = object["mask_rectangles"] as? [Any],
                  (1...maxMaskRectangles).contains(rawMasks.count),
                  let encodedPNG = object["png_base64"] as? String,
                  encodedPNG.utf8.count <= 4 * ((maxFramePNGBytes + 2) / 3),
                  let pngData = Data(base64Encoded: encodedPNG, options: []),
                  pngData.count >= 1, pngData.count <= maxFramePNGBytes,
                  pngData.base64EncodedString() == encodedPNG else {
                throw OperationTimelineViewerImportError.invalidExport
            }

            var masks: [OperationTimelineViewerMaskRectangle] = []
            masks.reserveCapacity(rawMasks.count)
            for rawMask in rawMasks {
                guard let values = rawMask as? [Any], values.count == 4,
                      let x = integer(values[0]), let y = integer(values[1]),
                      let maskWidth = integer(values[2]), let maskHeight = integer(values[3]),
                      x >= 0, y >= 0, maskWidth >= 1, maskHeight >= 1,
                      x <= width - maskWidth, y <= height - maskHeight else {
                    throw OperationTimelineViewerImportError.invalidExport
                }
                masks.append(OperationTimelineViewerMaskRectangle(x: x, y: y, width: maskWidth, height: maskHeight))
            }

            aggregateBytes += pngData.count
            guard aggregateBytes <= maxTotalFrameBytes else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            let image = try validatePNG(pngData, width: width, height: height, masks: masks)
            frames.append(OperationTimelineViewerFrame(eventSequence: sequence, width: width, height: height,
                                                       maskRectangles: masks, image: image))
            previousSequence = sequence
        }
        return frames
    }

    private static func validDimensions(_ width: Int, _ height: Int) -> Bool {
        width >= 1 && width <= maxFrameDimension && height >= 1 && height <= maxFrameDimension
            && width <= maxFramePixels / height
    }

    private static func optionalString(_ key: String, in object: [String: Any]) throws -> String? {
        guard let value = object[key] else { return nil }
        guard let string = value as? String else { throw OperationTimelineViewerImportError.invalidExport }
        return string
    }

    private static func integer(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let type = String(cString: number.objCType)
        guard type != "f", type != "d" else { return nil }
        return Int(number.stringValue)
    }

    private static func validatePNG(_ data: Data,
                                    width: Int,
                                    height: Int,
                                    masks: [OperationTimelineViewerMaskRectangle]) throws -> NSImage {
        let bytes = [UInt8](data)
        let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        guard bytes.count >= 45, Array(bytes.prefix(signature.count)) == signature else {
            throw OperationTimelineViewerImportError.invalidExport
        }

        var chunks: [(kind: String, data: ArraySlice<UInt8>)] = []
        var cursor = signature.count
        let expectedKinds = ["IHDR", "IDAT", "IEND"]
        while cursor < bytes.count {
            guard chunks.count < expectedKinds.count, bytes.count - cursor >= 12 else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            let length = Int(readUInt32(bytes, at: cursor))
            guard length <= bytes.count - cursor - 12 else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            let kindBytes = Array(bytes[(cursor + 4)..<(cursor + 8)])
            guard let kind = String(bytes: kindBytes, encoding: .ascii), kind == expectedKinds[chunks.count] else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            let dataStart = cursor + 8
            let dataEnd = dataStart + length
            let expectedCRC = readUInt32(bytes, at: dataEnd)
            guard crc32(type: kindBytes, data: bytes[dataStart..<dataEnd]) == expectedCRC else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            if kind == "IHDR" && length != 13 { throw OperationTimelineViewerImportError.invalidExport }
            if kind == "IEND" && length != 0 { throw OperationTimelineViewerImportError.invalidExport }
            chunks.append((kind, bytes[dataStart..<dataEnd]))
            cursor = dataEnd + 4
        }
        guard cursor == bytes.count, chunks.count == expectedKinds.count,
              chunks[0].data.count == 13, chunks[2].data.isEmpty else {
            throw OperationTimelineViewerImportError.invalidExport
        }

        let header = Array(chunks[0].data)
        let pngWidth = Int(readUInt32(header, at: 0))
        let pngHeight = Int(readUInt32(header, at: 4))
        guard pngWidth == width, pngHeight == height,
              header[8] == 8, header[9] == 6,
              header[10] == 0, header[11] == 0, header[12] == 0 else {
            throw OperationTimelineViewerImportError.invalidExport
        }

        let rowBytes = width * 4 + 1
        let expectedDecodedBytes = height * rowBytes
        let scanlines = try inflateZlib(Array(chunks[1].data), expectedBytes: expectedDecodedBytes)
        for row in 0..<height {
            guard scanlines[row * rowBytes] == 0 else { throw OperationTimelineViewerImportError.invalidExport }
        }
        for mask in masks {
            for y in mask.y..<(mask.y + mask.height) {
                for x in mask.x..<(mask.x + mask.width) {
                    let pixel = y * rowBytes + 1 + x * 4
                    guard scanlines[pixel] == 0, scanlines[pixel + 1] == 0,
                          scanlines[pixel + 2] == 0, scanlines[pixel + 3] == 255 else {
                        throw OperationTimelineViewerImportError.invalidExport
                    }
                }
            }
        }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == width, image.height == height else {
            throw OperationTimelineViewerImportError.invalidExport
        }
        return NSImage(cgImage: image, size: NSSize(width: width, height: height))
    }

    private static func inflateZlib(_ compressed: [UInt8], expectedBytes: Int) throws -> [UInt8] {
        guard compressed.count >= 6 else { throw OperationTimelineViewerImportError.invalidExport }
        let compressionMethodAndWindow = compressed[0]
        let flags = compressed[1]
        let headerValue = (UInt16(compressionMethodAndWindow) << 8) | UInt16(flags)
        guard compressionMethodAndWindow & 0x0f == 8,
              compressionMethodAndWindow >> 4 <= 7,
              headerValue % 31 == 0,
              flags & 0x20 == 0 else {
            throw OperationTimelineViewerImportError.invalidExport
        }
        let expectedAdler32 = readUInt32(compressed, at: compressed.count - 4)
        let rawDeflate = Array(compressed[2..<(compressed.count - 4)])
        guard !rawDeflate.isEmpty else { throw OperationTimelineViewerImportError.invalidExport }

        let outputCapacity = expectedBytes + 1
        var output = [UInt8](repeating: 0, count: outputCapacity)
        var finalStatus = COMPRESSION_STATUS_ERROR
        var remainingSourceBytes = rawDeflate.count
        var producedBytes = 0
        let initialized = rawDeflate.withUnsafeBufferPointer { sourceBuffer in
            output.withUnsafeMutableBufferPointer { destinationBuffer in
                guard let source = sourceBuffer.baseAddress, let destination = destinationBuffer.baseAddress else {
                    return false
                }
                var stream = compression_stream(dst_ptr: destination, dst_size: destinationBuffer.count,
                                                src_ptr: source, src_size: sourceBuffer.count, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                    return false
                }
                defer { compression_stream_destroy(&stream) }
                stream.src_ptr = source
                stream.src_size = sourceBuffer.count
                stream.dst_ptr = destination
                stream.dst_size = destinationBuffer.count
                var current = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                while current == COMPRESSION_STATUS_OK && stream.dst_size > 0 {
                    let priorSourceSize = stream.src_size
                    let priorDestinationSize = stream.dst_size
                    current = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    if current == COMPRESSION_STATUS_OK,
                       priorSourceSize == stream.src_size, priorDestinationSize == stream.dst_size {
                        break
                    }
                }
                finalStatus = current
                remainingSourceBytes = stream.src_size
                producedBytes = destinationBuffer.count - stream.dst_size
                return true
            }
        }
        guard initialized, finalStatus == COMPRESSION_STATUS_END,
              remainingSourceBytes == 0, producedBytes == expectedBytes else {
            throw OperationTimelineViewerImportError.invalidExport
        }
        output.removeLast()
        guard adler32(output) == expectedAdler32 else { throw OperationTimelineViewerImportError.invalidExport }
        return output
    }

    private static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var first: UInt32 = 1
        var second: UInt32 = 0
        for byte in bytes {
            first = (first + UInt32(byte)) % 65_521
            second = (second + first) % 65_521
        }
        return (second << 16) | first
    }

    private static func readUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }

    private static func crc32(type: [UInt8], data: ArraySlice<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in type + data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xedb8_8320 : crc >> 1
            }
        }
        return crc ^ 0xffff_ffff
    }

    private struct DuplicateKeyScanner {
        let bytes: [UInt8]
        var index = 0
        let maximumDepth = 64

        mutating func validate() throws {
            skipWhitespace()
            try parseValue(depth: 0)
            skipWhitespace()
            guard index == bytes.count else { throw OperationTimelineViewerImportError.invalidExport }
        }

        private mutating func parseValue(depth: Int) throws {
            guard depth <= maximumDepth, index < bytes.count else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            switch bytes[index] {
            case 0x7b: try parseObject(depth: depth + 1)
            case 0x5b: try parseArray(depth: depth + 1)
            case 0x22: _ = try parseString()
            case 0x74: try consumeLiteral(Array("true".utf8))
            case 0x66: try consumeLiteral(Array("false".utf8))
            case 0x6e: try consumeLiteral(Array("null".utf8))
            default: try parseNumberToken()
            }
        }

        private mutating func parseObject(depth: Int) throws {
            index += 1
            skipWhitespace()
            var keys = Set<String>()
            if consumeIf(0x7d) { return }
            while true {
                guard index < bytes.count, bytes[index] == 0x22 else {
                    throw OperationTimelineViewerImportError.invalidExport
                }
                let key = try parseString()
                guard keys.insert(key).inserted else { throw OperationTimelineViewerImportError.invalidExport }
                skipWhitespace()
                guard consumeIf(0x3a) else { throw OperationTimelineViewerImportError.invalidExport }
                skipWhitespace()
                try parseValue(depth: depth)
                skipWhitespace()
                if consumeIf(0x7d) { return }
                guard consumeIf(0x2c) else { throw OperationTimelineViewerImportError.invalidExport }
                skipWhitespace()
            }
        }

        private mutating func parseArray(depth: Int) throws {
            index += 1
            skipWhitespace()
            if consumeIf(0x5d) { return }
            while true {
                try parseValue(depth: depth)
                skipWhitespace()
                if consumeIf(0x5d) { return }
                guard consumeIf(0x2c) else { throw OperationTimelineViewerImportError.invalidExport }
                skipWhitespace()
            }
        }

        private mutating func parseString() throws -> String {
            let start = index
            index += 1
            while index < bytes.count {
                if bytes[index] == 0x22 {
                    index += 1
                    let encoded = Data(bytes[start..<index])
                    return try JSONDecoder().decode(String.self, from: encoded)
                }
                if bytes[index] == 0x5c {
                    index += 2
                } else {
                    index += 1
                }
            }
            throw OperationTimelineViewerImportError.invalidExport
        }

        private mutating func parseNumberToken() throws {
            let start = index
            while index < bytes.count,
                  ![0x20, 0x09, 0x0a, 0x0d, 0x2c, 0x5d, 0x7d].contains(bytes[index]) {
                index += 1
            }
            guard index > start else { throw OperationTimelineViewerImportError.invalidExport }
        }

        private mutating func consumeLiteral(_ literal: [UInt8]) throws {
            guard index + literal.count <= bytes.count,
                  Array(bytes[index..<(index + literal.count)]) == literal else {
                throw OperationTimelineViewerImportError.invalidExport
            }
            index += literal.count
        }

        private mutating func consumeIf(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        private mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0a, 0x0d].contains(bytes[index]) { index += 1 }
        }
    }
}

@MainActor
final class OperationTimelineViewerModel: ObservableObject {
    static let shared = OperationTimelineViewerModel()

    @Published private(set) var document: OperationTimelineViewerDocument?
    @Published private(set) var hasImportError = false

    @discardableResult
    func load(_ data: Data) -> Bool {
        do {
            document = try OperationTimelineViewerParser.parse(data)
            hasImportError = false
            return true
        } catch {
            document = nil
            hasImportError = true
            return false
        }
    }

    func clear() {
        document = nil
        hasImportError = false
    }

    func chooseExport() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Open Operation Timeline Export")
        panel.message = String(localized: "Choose a local JSON export to view in memory.")
        panel.allowedContentTypes = [.json]
        panel.allowsOtherFileTypes = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            _ = load(try OperationTimelineViewerFileReader.readBoundedFile(url))
        } catch {
            document = nil
            hasImportError = true
        }
    }
}

enum OperationTimelineViewerFileReader {
    static let maxBytes = 6 * 1_024 * 1_024

    static func readBoundedFile(_ url: URL) throws -> Data {
        var descriptor: Int32 = -1
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard descriptor >= 0 else { throw OperationTimelineViewerImportError.invalidExport }
        defer { _ = Darwin.close(descriptor) }

        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size >= 0,
              info.st_size <= off_t(maxBytes) else {
            throw OperationTimelineViewerImportError.invalidExport
        }

        var result = Data()
        result.reserveCapacity(Int(info.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let remaining = maxBytes + 1 - result.count
            guard remaining > 0 else { throw OperationTimelineViewerImportError.invalidExport }
            let count = Darwin.read(descriptor, &buffer, min(buffer.count, remaining))
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw OperationTimelineViewerImportError.invalidExport
            }
            result.append(contentsOf: buffer.prefix(count))
            guard result.count <= maxBytes else {
                throw OperationTimelineViewerImportError.invalidExport
            }
        }
        return result
    }
}

@MainActor
struct OperationTimelineViewerView: View {
    @StateObject private var model = OperationTimelineViewerModel.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Operation Timeline")
                        .font(.title2.weight(.semibold))
                    Text("Tool-reported status does not verify an application effect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open Export…") { model.chooseExport() }
                    .keyboardShortcut("o", modifiers: [.command])
                Button("Clear Timeline") { model.clear() }
                    .disabled(model.document == nil && !model.hasImportError)
            }
            .padding()

            Divider()

            Group {
                if model.hasImportError {
                    ContentUnavailableView("Timeline Could Not Be Opened",
                                           systemImage: "exclamationmark.triangle",
                                           description: Text("This file is not a supported timeline export."))
                } else if let document = model.document {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if document.events.isEmpty {
                                Text("This timeline has no events.")
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            ForEach(document.events) { event in
                                eventCard(event, frames: document.frames.filter { $0.eventSequence == event.sequence })
                            }
                        }
                        .padding()
                    }
                } else {
                    ContentUnavailableView("No Timeline Loaded",
                                           systemImage: "list.bullet.rectangle",
                                           description: Text("Choose a local JSON export to view its timeline metadata and redacted frames."))
                }
            }
            // Without this, a short message leaves the header centered in the window.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 680, minHeight: 480)
    }

    @ViewBuilder
    private func eventCard(_ event: OperationTimelineViewerEvent,
                           frames: [OperationTimelineViewerFrame]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Event")
                    .font(.headline)
                Text(verbatim: "#\(event.sequence)")
                    .font(.headline.monospacedDigit())
                Spacer()
                Text(event.state)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
            }
            metadataRow("Operation path", event.operationPath)
            metadataRow("Call kind", event.callKind)
            metadataRow("Step kind", event.stepKind)
            if let action = event.action { metadataRow("Action", action) }
            metadataRow("Duration", "\(event.durationMilliseconds) ms")
            if let failureKind = event.failureKind { metadataRow("Failure kind", failureKind) }
            if let resultClassification = event.resultClassification {
                metadataRow("Tool-reported result", resultClassification)
            }
            if let delivery = event.toolReportedDelivery { metadataRow("Tool-reported delivery", delivery) }
            ForEach(frames) { frame in
                Image(nsImage: frame.image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 640, maxHeight: 480)
                    .accessibilityLabel(Text("Redacted frame"))
                    .overlay(alignment: .bottomLeading) {
                        Text("Redacted frame")
                            .font(.caption)
                            .padding(6)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .padding(8)
                    }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).stroke(.quaternary, lineWidth: 1)
        }
    }

    private func metadataRow(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(verbatim: value).textSelection(.enabled)
        }
        .font(.callout)
    }
}
