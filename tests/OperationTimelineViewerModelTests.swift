import Foundation
import Darwin

@main
private struct OperationTimelineViewerModelTests {
    private static let validPNG = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEklEQVR4nGP4z8AARAxgCswAADXcBfub+uZnAAAAAElFTkSuQmCC"
    private static let unmaskedPNG = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFElEQVR4nGP4z8DwH4RBCEgw/AcAQs8G+rbxiUgAAAAASUVORK5CYII="

    @MainActor
    static func main() throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--import-export" {
            try testPythonExportFile(URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }

        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--read-boundary" {
            do {
                _ = try OperationTimelineViewerFileReader.readBoundedFile(
                    URL(fileURLWithPath: CommandLine.arguments[2])
                )
                Darwin.exit(0)
            } catch {
                Darwin.exit(1)
            }
        }

        do { try testVersionsOneThroughFour() } catch { throw TestFailure("Version compatibility failed: \(error)") }
        do { try testModelLoadAndClear() } catch { throw TestFailure("Model load/clear failed: \(error)") }
        do { try testBoundedFileReader() } catch { throw TestFailure("Bounded file reader failed: \(error)") }
        do { try testStrictEnvelopeAndEventShapes() } catch { throw TestFailure("Shape checks failed: \(error)") }
        do { try testBoundsAndFrameValidation() } catch { throw TestFailure("Bounds/frame checks failed: \(error)") }
        print("OperationTimelineViewerModelTests passed: v1-v4 import compatibility, bounded regular-file reads, symlink/directory/FIFO/oversize rejection, clear, exact shapes, duplicate keys, size/event/frame limits, and masked PNG validation.")
    }

    @MainActor
    private static func testPythonExportFile(_ url: URL) throws {
        let model = OperationTimelineViewerModel()
        let data: Data
        do {
            data = try OperationTimelineViewerFileReader.readBoundedFile(url)
        } catch {
            throw TestFailure("The bounded reader rejected the Python export fixture: \(error)")
        }
        guard model.load(data), !model.hasImportError,
              let document = model.document,
              document.events.count >= 2,
              document.frames.count == 1 else {
            throw TestFailure("The viewer model did not load the Python export and redacted frame.")
        }

        let first = document.events[0]
        let second = document.events[1]
        let frame = document.frames[0]
        guard first.sequence == 1, first.operationPath == "browser_dom",
              first.callKind == "snapshot", first.stepKind == "locate",
              second.sequence == 2, second.operationPath == "computer_use_visual",
              second.callKind == "action", second.stepKind == "action",
              second.durationMilliseconds == 17, second.action == "click",
              second.resultClassification == "no_delivery_evidence",
              frame.eventSequence == 2, frame.width == 2, frame.height == 2,
              frame.maskRectangles.count == 1,
              frame.maskRectangles[0].x == 1, frame.maskRectangles[0].y == 0,
              frame.maskRectangles[0].width == 1, frame.maskRectangles[0].height == 2 else {
            throw TestFailure("The Swift importer changed or mis-associated Python export metadata.")
        }
        print("OperationTimelineViewer Python export import passed: events=\(document.events.count) frames=1 masked_pixels=2.")
    }

    private static func testVersionsOneThroughFour() throws {
        let legacyRaisedEvent = event(sequence: 1, operationPath: "browser_dom", callKind: "snapshot",
                                      stepKind: "locate", state: "transport_raised")
        let v1: OperationTimelineViewerDocument
        do { v1 = try OperationTimelineViewerParser.parse(payload(version: 1, events: [legacyRaisedEvent])) }
        catch { throw TestFailure("v1 export failed: \(error)") }
        guard v1.events.count == 1, v1.events[0].failureKind == nil, v1.frames.isEmpty else {
            throw TestFailure("The v1 exporter shape did not load as a metadata-only document.")
        }

        let v2: OperationTimelineViewerDocument
        do { v2 = try OperationTimelineViewerParser.parse(payload(version: 2, events: [legacyRaisedEvent], legacyCount: 1)) }
        catch { throw TestFailure("v2 legacy prefix failed: \(error)") }
        guard v2.events[0].failureKind == nil, v2.frames.isEmpty else {
            throw TestFailure("The v2 legacy-v1 event prefix did not preserve its optional failure classification.")
        }
        let v2Raised = event(sequence: 1, operationPath: "browser_dom", callKind: "snapshot",
                             stepKind: "locate", state: "transport_raised", failureKind: "timeout")
        let v2Current: OperationTimelineViewerDocument
        do { v2Current = try OperationTimelineViewerParser.parse(payload(version: 2, events: [v2Raised])) }
        catch { throw TestFailure("v2 current event failed: \(error)") }
        guard v2Current.events[0].failureKind == "timeout" else {
            throw TestFailure("The v2 fixed failure classification was not retained.")
        }

        let v3Event = event(sequence: 1, operationPath: "computer_use_visual", callKind: "action",
                            stepKind: "action", state: "transport_returned", action: "click",
                            resultClassification: "no_delivery_evidence")
        let v3: OperationTimelineViewerDocument
        do { v3 = try OperationTimelineViewerParser.parse(payload(version: 3, events: [v3Event])) }
        catch { throw TestFailure("v3 event failed: \(error)") }
        guard v3.events[0].resultClassification == "no_delivery_evidence", v3.frames.isEmpty else {
            throw TestFailure("The v3 result classification did not load without introducing frames.")
        }

        let v4WithoutFrame: OperationTimelineViewerDocument
        do { v4WithoutFrame = try OperationTimelineViewerParser.parse(payload(version: 4, events: [validV4Event()], frames: [])) }
        catch { throw TestFailure("v4 event without frame failed: \(error)") }
        guard v4WithoutFrame.events.count == 1 else { throw TestFailure("The v4 event-only document was lost.") }
        let v4: OperationTimelineViewerDocument
        do { v4 = try OperationTimelineViewerParser.parse(payload(version: 4, events: [validV4Event()], frames: [validFrame()])) }
        catch { throw TestFailure("v4 frame failed: \(error)") }
        guard v4.events.count == 1, v4.frames.count == 1,
              v4.frames[0].eventSequence == 1, v4.frames[0].width == 2, v4.frames[0].height == 2,
              v4.frames[0].maskRectangles.count == 1 else {
            throw TestFailure("The valid v4 redacted frame did not load with its event metadata.")
        }
    }

    @MainActor
    private static func testModelLoadAndClear() throws {
        let model = OperationTimelineViewerModel()
        guard model.load(payload(version: 4, events: [validV4Event()], frames: [validFrame()])),
              model.document?.events.count == 1, model.document?.frames.count == 1,
              !model.hasImportError else {
            throw TestFailure("The viewer model did not expose a valid in-memory document.")
        }
        guard !model.load(Data("not a timeline".utf8)), model.document == nil, model.hasImportError else {
            throw TestFailure("An invalid import did not clear the prior document and set a generic failure state.")
        }
        model.clear()
        guard model.document == nil, !model.hasImportError else {
            throw TestFailure("Clear did not release the in-memory view state.")
        }
    }

    private static func testBoundedFileReader() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("operation-timeline-file-reader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        let validFile = directory.appendingPathComponent("valid.json")
        let validData = Data("synthetic timeline export".utf8)
        try validData.write(to: validFile)
        guard try OperationTimelineViewerFileReader.readBoundedFile(validFile) == validData else {
            throw TestFailure("The bounded reader changed regular-file bytes.")
        }

        let symbolicLink = directory.appendingPathComponent("linked.json")
        try FileManager.default.createSymbolicLink(at: symbolicLink, withDestinationURL: validFile)
        try expectInvalidFileRead(symbolicLink, "symbolic link")

        let nestedDirectory = directory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDirectory, withIntermediateDirectories: false)
        try expectInvalidFileRead(nestedDirectory, "directory")

        let fifo = directory.appendingPathComponent("timeline.fifo")
        let fifoCreated = fifo.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return Darwin.mkfifo(path, mode_t(0o600)) == 0
        }
        guard fifoCreated else { throw TestFailure("Could not create the isolated FIFO fixture.") }
        try expectFIFOReadFailsWithoutBlocking(fifo)

        let oversizedFile = directory.appendingPathComponent("oversized.json")
        try Data(repeating: 0, count: OperationTimelineViewerFileReader.maxBytes + 1).write(to: oversizedFile)
        try expectInvalidFileRead(oversizedFile, "oversized regular file")
    }

    private static func expectFIFOReadFailsWithoutBlocking(_ url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).absoluteURL
        process.arguments = ["--read-boundary", url.path]
        try process.run()

        let deadline = Date().addingTimeInterval(2)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            throw TestFailure("The bounded reader blocked on a FIFO.")
        }
        guard process.terminationStatus != 0 else {
            throw TestFailure("The bounded reader accepted a FIFO.")
        }
    }

    private static func expectInvalidFileRead(_ url: URL, _ description: String) throws {
        do {
            _ = try OperationTimelineViewerFileReader.readBoundedFile(url)
            throw TestFailure("The bounded reader accepted a \(description).")
        } catch OperationTimelineViewerImportError.invalidExport {
            return
        } catch let failure as TestFailure {
            throw failure
        } catch {
            throw TestFailure("The bounded reader exposed a non-generic failure for a \(description).")
        }
    }

    private static func testStrictEnvelopeAndEventShapes() throws {
        try expectInvalid(Data("{\"schema\":\"maccontrol.operation-timeline\",\"version\":4,\"version\":4,\"events\":[],\"frames\":[]}".utf8),
                          "duplicate envelope key")
        try expectInvalid(payload(version: 4, events: [], frames: [], extraEnvelope: ["path": "/private/source.json"]),
                          "unknown envelope field")
        try expectInvalid(payload(version: 5, events: []), "unknown version")
        try expectInvalid(Data("{\"schema\":\"maccontrol.operation-timeline\",\"version\":4,\"events\":[]}".utf8),
                          "missing v4 frames field")
        try expectInvalid(payload(version: 3, events: [], extraEnvelope: ["frames": []]), "v3 frame field")
        try expectInvalid(payload(version: 1, events: [], legacyCount: 1), "v1 legacy count field")

        var unknownEvent = validV4Event()
        unknownEvent["request_content"] = "private marker"
        try expectInvalid(payload(version: 4, events: [unknownEvent], frames: []), "unknown event field")
        try expectInvalid(payload(version: 4, events: [event(sequence: 2)], frames: []), "non-contiguous event sequence")
        try expectInvalid(payload(version: 2, events: [event(sequence: 1, state: "transport_raised")]),
                          "v2 raised event without a failure kind")
        try expectInvalid(payload(version: 4,
                                  events: [event(sequence: 1, operationPath: "native_mcp", callKind: "action",
                                                 stepKind: "action", action: "mac_find")], frames: []),
                          "native operation kind mismatch")

        let decimalSequence = "{\"schema\":\"maccontrol.operation-timeline\",\"version\":4,\"events\":[{\"sequence\":1.0,\"operation_path\":\"browser_dom\",\"call_kind\":\"snapshot\",\"step_kind\":\"locate\",\"duration_ms\":0,\"state\":\"transport_returned\"}],\"frames\":[]}"
        try expectInvalid(Data(decimalSequence.utf8), "floating-point integer field")
        let booleanSequence = "{\"schema\":\"maccontrol.operation-timeline\",\"version\":4,\"events\":[{\"sequence\":true,\"operation_path\":\"browser_dom\",\"call_kind\":\"snapshot\",\"step_kind\":\"locate\",\"duration_ms\":0,\"state\":\"transport_returned\"}],\"frames\":[]}"
        try expectInvalid(Data(booleanSequence.utf8), "boolean integer field")

        let tooManyEvents = (1...257).map { event(sequence: $0) }
        try expectInvalid(payload(version: 4, events: tooManyEvents, frames: []), "event count limit")
        try expectInvalid(Data(repeating: 0x20, count: 6 * 1_024 * 1_024 + 1), "JSON byte limit")
    }

    private static func testBoundsAndFrameValidation() throws {
        let goodEvent = validV4Event()
        var badFrame = validFrame()
        badFrame["extra"] = "unknown"
        try expectInvalid(payload(version: 4, events: [goodEvent], frames: [badFrame]), "unknown frame field")

        let outOfBoundsMask = frame(sequence: 1, masks: [[2, 0, 1, 1]])
        try expectInvalid(payload(version: 4, events: [goodEvent], frames: [outOfBoundsMask]), "out-of-bounds mask")
        let tooManyMasks = frame(sequence: 1, masks: Array(repeating: [0, 0, 1, 1], count: 65))
        try expectInvalid(payload(version: 4, events: [goodEvent], frames: [tooManyMasks]), "mask count limit")
        let badDimensions = frame(sequence: 1, width: 4_097, height: 1, masks: [[0, 0, 1, 1]])
        try expectInvalid(payload(version: 4, events: [goodEvent], frames: [badDimensions]), "frame dimension limit")
        let badMaskPixels = frame(sequence: 1, pngBase64: unmaskedPNG, masks: [[1, 0, 1, 2]])
        try expectInvalid(payload(version: 4, events: [goodEvent], frames: [badMaskPixels]), "unmasked claimed frame pixels")

        let oversizedBase64 = String(repeating: "A", count: 4 * ((2 * 1_024 * 1_024 + 2) / 3) + 4)
        let oversizedFrame = frame(sequence: 1, pngBase64: oversizedBase64)
        try expectInvalid(payload(version: 4, events: [goodEvent], frames: [oversizedFrame]), "per-frame PNG limit")

        let tooManyEvents = (1...17).map { validV4Event(sequence: $0) }
        let tooManyFrames = (1...17).map { validFrame(sequence: $0) }
        try expectInvalid(payload(version: 4, events: tooManyEvents, frames: tooManyFrames), "frame count limit")
        try expectInvalid(payload(version: 4, events: [goodEvent], frames: [validFrame(sequence: 2)]),
                          "frame does not identify an event")
        try expectInvalid(payload(version: 4,
                                  events: [validV4Event(sequence: 1), validV4Event(sequence: 2)],
                                  frames: [validFrame(sequence: 2), validFrame(sequence: 1)]),
                          "frame ordering")

        let aggregatePNG = Data(repeating: 0, count: 1_468_007).base64EncodedString()
        let aggregateFrames = (1...3).map { frame(sequence: $0, pngBase64: aggregatePNG) }
        let aggregateEvents = (1...3).map { validV4Event(sequence: $0) }
        try expectInvalid(payload(version: 4, events: aggregateEvents, frames: aggregateFrames), "aggregate PNG byte limit")
    }

    private static func validV4Event(sequence: Int = 1) -> [String: Any] {
        event(sequence: sequence, operationPath: "computer_use_visual", callKind: "action", stepKind: "action",
              state: "transport_returned", action: "click", resultClassification: "no_delivery_evidence")
    }

    private static func validFrame(sequence: Int = 1) -> [String: Any] {
        frame(sequence: sequence, pngBase64: validPNG, masks: [[1, 0, 1, 2]])
    }

    private static func event(sequence: Int = 1,
                              operationPath: String = "browser_dom",
                              callKind: String = "snapshot",
                              stepKind: String = "locate",
                              state: String = "transport_returned",
                              action: String? = nil,
                              failureKind: String? = nil,
                              resultClassification: String? = nil,
                              toolReportedDelivery: String? = nil) -> [String: Any] {
        var value: [String: Any] = [
            "sequence": sequence,
            "operation_path": operationPath,
            "call_kind": callKind,
            "step_kind": stepKind,
            "duration_ms": 12,
            "state": state,
        ]
        if let action { value["action"] = action }
        if let failureKind { value["failure_kind"] = failureKind }
        if let resultClassification { value["result_classification"] = resultClassification }
        if let toolReportedDelivery { value["tool_reported_delivery"] = toolReportedDelivery }
        return value
    }

    private static func frame(sequence: Int = 1,
                              width: Int = 2,
                              height: Int = 2,
                              pngBase64: String = validPNG,
                              masks: [[Int]] = [[1, 0, 1, 2]]) -> [String: Any] {
        [
            "event_sequence": sequence,
            "width": width,
            "height": height,
            "mask_rectangles": masks,
            "png_base64": pngBase64,
        ]
    }

    private static func payload(version: Int,
                                events: [[String: Any]],
                                frames: [[String: Any]]? = nil,
                                legacyCount: Int? = nil,
                                extraEnvelope: [String: Any] = [:]) -> Data {
        var value: [String: Any] = ["schema": "maccontrol.operation-timeline", "version": version, "events": events]
        if version == 4 { value["frames"] = frames ?? [] }
        if let legacyCount { value["legacy_v1_event_count"] = legacyCount }
        for (key, field) in extraEnvelope { value[key] = field }
        return try! JSONSerialization.data(withJSONObject: value)
    }

    private static func expectInvalid(_ data: Data, _ description: String) throws {
        do {
            _ = try OperationTimelineViewerParser.parse(data)
            throw TestFailure("The parser accepted \(description).")
        } catch OperationTimelineViewerImportError.invalidExport {
            return
        } catch let failure as TestFailure {
            throw failure
        } catch {
            throw TestFailure("The parser exposed a non-generic failure for \(description).")
        }
    }
}

private struct TestFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) { self.description = description }
}
