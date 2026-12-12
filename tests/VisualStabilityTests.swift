import Foundation

@main
struct VisualStabilityTests {
    private static var failures: [String] = []

    static func main() {
        testFingerprints()
        testStableConditionAndDiffEvidence()
        testIncompleteAndChangedScopeFailClosed()
        testExpiredSnapshotAndInvalidFingerprintFailClosed()
        testNoProgressCycleTimeoutAndObservationLimit()
        testRequireChangeWaitsForANewStableState()

        if failures.isEmpty {
            print("VisualStabilityTests: all checks passed")
        } else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
    }

    private static func testFingerprints() {
        let pixel = Data([1, 2, 3, 4])
        let first = VisualRegionFingerprint.rgba8Pixels(pixel, width: 1, height: 1)
        check("RGBA fingerprint is deterministic", first == VisualRegionFingerprint.rgba8Pixels(pixel, width: 1, height: 1))
        check("RGBA fingerprint changes with pixels",
              first != VisualRegionFingerprint.rgba8Pixels(Data([1, 2, 3, 5]), width: 1, height: 1))
        check("RGBA fingerprint rejects incorrect byte count",
              VisualRegionFingerprint.rgba8Pixels(pixel, width: 2, height: 1) == nil)
        let padded = Data((0..<24).map(UInt8.init))
        let compact = Data(Array(padded[0..<8]) + Array(padded[12..<20]))
        check("row padding is excluded from the pixel fingerprint",
              VisualRegionFingerprint.rgba8Pixels(padded, width: 2, height: 2, bytesPerRow: 12)
                == VisualRegionFingerprint.rgba8Pixels(compact, width: 2, height: 2))
        check("RGBA fingerprint rejects a stride shorter than pixel data",
              VisualRegionFingerprint.rgba8Pixels(padded, width: 2, height: 2, bytesPerRow: 7) == nil)
        check("RGBA fingerprint rejects arithmetic overflow",
              VisualRegionFingerprint.rgba8Pixels(Data(), width: Int.max, height: 2) == nil)
        check("RGBA fingerprint rejects data above the fixed bound",
              VisualRegionFingerprint.rgba8Pixels(Data(count: VisualRegionFingerprint.maximumPixelInputBytes + 1),
                                                  width: (VisualRegionFingerprint.maximumPixelInputBytes + 1) / 4,
                                                  height: 1) == nil)
        check("metadata fingerprint normalizes Unicode",
              VisualRegionFingerprint.metadataItems(["café"])
                == VisualRegionFingerprint.metadataItems(["cafe\u{301}"]))
        check("metadata fingerprint preserves item order",
              VisualRegionFingerprint.metadataItems(["one", "two"])
                != VisualRegionFingerprint.metadataItems(["two", "one"]))
        check("metadata fingerprint distinguishes item boundaries",
              VisualRegionFingerprint.metadataItems(["ab", "c"])
                != VisualRegionFingerprint.metadataItems(["a", "bc"]))
        check("metadata fingerprint rejects excessive item counts",
              VisualRegionFingerprint.metadataItems(
                Array(repeating: "", count: VisualRegionFingerprint.maximumMetadataItems + 1)) == nil)
        check("metadata fingerprint rejects an excessive item size",
              VisualRegionFingerprint.metadataItems(
                [String(repeating: "x", count: VisualRegionFingerprint.maximumMetadataItemBytes + 1)]) == nil)
    }

    private static func testStableConditionAndDiffEvidence() {
        var engine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 0)
        let baseline = observation(pixel: "a", metadata: ["old"], at: 0)
        let first = engine.observe(baseline, conditionSatisfied: false, nowNanoseconds: 0)
        check("first observation establishes a baseline", first.status == .waiting && first.diff == nil)

        let changed = observation(pixel: "a", metadata: ["new"], at: 10)
        let changeDecision = engine.observe(changed, conditionSatisfied: true, nowNanoseconds: 10)
        check("metadata-only change is reported with deterministic evidence",
              changeDecision.status == .waiting
                && changeDecision.diff?.pixelsChanged == false
                && changeDecision.diff?.metadataChanged == true
                && changeDecision.diff?.changed == true)

        let stable = engine.observe(observation(pixel: "a", metadata: ["new"], at: 30),
                                    conditionSatisfied: true, nowNanoseconds: 30)
        check("condition completes only after a stable second sample", stable.status == .stable)
        check("stable decision reports two samples in the current state", stable.stableObservationCount == 2)
        let terminal = engine.observe(observation(pixel: "b", metadata: ["later"], at: 40),
                                      conditionSatisfied: false, nowNanoseconds: 40)
        check("terminal success remains immutable", terminal == stable)

        var pixelEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 0)
        _ = pixelEngine.observe(observation(pixel: "a", metadata: ["same"], at: 0),
                                conditionSatisfied: false, nowNanoseconds: 0)
        let pixelChange = pixelEngine.observe(observation(pixel: "b", metadata: ["same"], at: 10),
                                              conditionSatisfied: false, nowNanoseconds: 10)
        check("pixel-only change is distinguished from metadata change",
              pixelChange.diff?.pixelsChanged == true && pixelChange.diff?.metadataChanged == false)

        let conditionPolicy = VisualRegionStabilityPolicy(stableForNanoseconds: 20,
                                                          noProgressAfterNanoseconds: 100,
                                                          timeoutAfterNanoseconds: 1_000,
                                                          maximumObservationAgeNanoseconds: 100,
                                                          minimumStableObservations: 2,
                                                          minimumNoProgressObservations: 3,
                                                          maximumObservations: 10)
        var conditionEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: conditionPolicy,
                                                          startedAtNanoseconds: 0)
        _ = conditionEngine.observe(observation(pixel: "a", metadata: ["same"], at: 0),
                                    conditionSatisfied: false, nowNanoseconds: 0)
        let newlySatisfied = conditionEngine.observe(observation(pixel: "a", metadata: ["same"], at: 40),
                                                    conditionSatisfied: true, nowNanoseconds: 40)
        check("newly satisfied condition must accumulate its own stable interval",
              newlySatisfied.status == .waiting)
        _ = conditionEngine.observe(observation(pixel: "a", metadata: ["same"], at: 50),
                                    conditionSatisfied: false, nowNanoseconds: 50)
        _ = conditionEngine.observe(observation(pixel: "a", metadata: ["same"], at: 60),
                                    conditionSatisfied: true, nowNanoseconds: 60)
        let continuouslyTrue = conditionEngine.observe(observation(pixel: "a", metadata: ["same"], at: 80),
                                                      conditionSatisfied: true, nowNanoseconds: 80)
        check("condition stability timer resets on a false sample", continuouslyTrue.status == .stable)

        let outsideAnimationBefore = Data([1, 2, 3, 4, 10, 10, 10, 10])
        let outsideAnimationAfter = Data([1, 2, 3, 4, 240, 240, 240, 240])
        let cropFingerprint: (Data) -> String = { frame in
            VisualRegionFingerprint.rgba8Pixels(Data(frame.prefix(4)), width: 1, height: 1)!
        }
        var cropEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 0)
        _ = cropEngine.observe(VisualRegionObservation(
            scope: scope(), pixelFingerprint: cropFingerprint(outsideAnimationBefore),
            metadataFingerprint: VisualRegionFingerprint.metadataItems(["same"])!,
            isComplete: true, capturedAtNanoseconds: 0), conditionSatisfied: true, nowNanoseconds: 0)
        let outsideAnimation = cropEngine.observe(VisualRegionObservation(
            scope: scope(), pixelFingerprint: cropFingerprint(outsideAnimationAfter),
            metadataFingerprint: VisualRegionFingerprint.metadataItems(["same"])!,
            isComplete: true, capturedAtNanoseconds: 20), conditionSatisfied: true, nowNanoseconds: 20)
        check("animation outside a supplied ROI crop does not block stability",
              outsideAnimation.status == .stable && outsideAnimation.diff?.changed == false)
    }

    private static func testIncompleteAndChangedScopeFailClosed() {
        var incompleteEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 0)
        let incomplete = incompleteEngine.observe(observation(pixel: "a", metadata: ["x"], at: 0, complete: false),
                                                  conditionSatisfied: true, nowNanoseconds: 0)
        check("incomplete observation is rejected before establishing a baseline",
              incomplete.stopReason == .incompleteObservation && incomplete.observationCount == 0)
        check("incomplete observation requests a fresh observation", incomplete.needsFreshObservation)

        var movedWindow = scope()
        movedWindow = VisualRegionScope(window: movedWindow.window,
                                        windowFrame: CGRect(x: 1, y: 0, width: 100, height: 80),
                                        regionFrame: CGRect(x: 10, y: 10, width: 50, height: 30))
        var changedScopeEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 0)
        let changed = changedScopeEngine.observe(observation(pixel: "a", metadata: ["x"], at: 0, scope: movedWindow),
                                                 conditionSatisfied: true, nowNanoseconds: 0)
        check("window geometry change invalidates the comparison scope", changed.stopReason == .scopeChanged)
        check("scope change requests a fresh observation without cross-scope diff", changed.needsFreshObservation && changed.diff == nil)

        var invalidScopeEngine = VisualRegionStabilityEngine(expectedScope: invalidScope(), policy: policy(), startedAtNanoseconds: 0)
        check("invalid requested geometry is rejected", invalidScopeEngine.observe(
            observation(pixel: "a", metadata: ["x"], at: 0, scope: invalidScope()),
            conditionSatisfied: true, nowNanoseconds: 0).stopReason == .invalidScope)
    }

    private static func testExpiredSnapshotAndInvalidFingerprintFailClosed() {
        var expiredEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 0)
        let expired = expiredEngine.observe(observation(pixel: "a", metadata: ["x"], at: 0),
                                            conditionSatisfied: true, nowNanoseconds: 101)
        check("expired snapshot is rejected", expired.stopReason == .snapshotExpired)
        check("expired snapshot requests a fresh observation", expired.needsFreshObservation)

        var invalidFingerprintEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 0)
        let invalidFingerprint = VisualRegionObservation(scope: scope(), pixelFingerprint: "raw pixels",
                                                         metadataFingerprint: VisualRegionFingerprint.metadataItems(["x"])!,
                                                         isComplete: true, capturedAtNanoseconds: 0)
        check("non-SHA fingerprint is rejected", invalidFingerprintEngine.observe(
            invalidFingerprint, conditionSatisfied: false, nowNanoseconds: 0).stopReason == .invalidFingerprint)

        var invalidTimeEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 5)
        check("observation from the future is rejected", invalidTimeEngine.observe(
            observation(pixel: "a", metadata: ["x"], at: 8),
            conditionSatisfied: false, nowNanoseconds: 7).stopReason == .invalidTime)
    }

    private static func testNoProgressCycleTimeoutAndObservationLimit() {
        var noProgressEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 0)
        _ = noProgressEngine.observe(observation(pixel: "a", metadata: ["loading"], at: 0),
                                     conditionSatisfied: false, nowNanoseconds: 0)
        _ = noProgressEngine.observe(observation(pixel: "a", metadata: ["loading"], at: 20),
                                     conditionSatisfied: false, nowNanoseconds: 20)
        let noProgress = noProgressEngine.observe(observation(pixel: "a", metadata: ["loading"], at: 30),
                                                  conditionSatisfied: false, nowNanoseconds: 30)
        check("unchanged unsatisfied region stops as no progress", noProgress.stopReason == .noProgress)

        var cycleEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: policy(), startedAtNanoseconds: 0)
        _ = cycleEngine.observe(observation(pixel: "a", metadata: ["row A"], at: 0),
                                conditionSatisfied: false, nowNanoseconds: 0)
        _ = cycleEngine.observe(observation(pixel: "b", metadata: ["row B"], at: 10),
                                conditionSatisfied: false, nowNanoseconds: 10)
        let cycle = cycleEngine.observe(observation(pixel: "a", metadata: ["row A"], at: 20),
                                        conditionSatisfied: false, nowNanoseconds: 20)
        check("A-B-A state cycle stops immediately", cycle.stopReason == .cycleDetected)
        check("cycle decision still reports the transition evidence", cycle.diff?.changed == true)

        var timeoutPolicy = policy()
        timeoutPolicy = VisualRegionStabilityPolicy(stableForNanoseconds: 10,
                                                    noProgressAfterNanoseconds: 90,
                                                    timeoutAfterNanoseconds: 100,
                                                    maximumObservationAgeNanoseconds: 100,
                                                    minimumStableObservations: 2,
                                                    minimumNoProgressObservations: 3,
                                                    maximumObservations: 4)
        var timeoutEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: timeoutPolicy, startedAtNanoseconds: 0)
        _ = timeoutEngine.observe(observation(pixel: "a", metadata: ["x"], at: 0),
                                  conditionSatisfied: false, nowNanoseconds: 0)
        let timeout = timeoutEngine.observe(observation(pixel: "a", metadata: ["x"], at: 100),
                                            conditionSatisfied: false, nowNanoseconds: 100)
        check("global wait deadline stops an unsatisfied condition", timeout.stopReason == .timedOut)

        let deadlinePolicy = VisualRegionStabilityPolicy(stableForNanoseconds: 20,
                                                         noProgressAfterNanoseconds: 40,
                                                         timeoutAfterNanoseconds: 50,
                                                         maximumObservationAgeNanoseconds: 50,
                                                         minimumStableObservations: 3,
                                                         minimumNoProgressObservations: 3,
                                                         maximumObservations: 4)
        var deadlineEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: deadlinePolicy,
                                                         startedAtNanoseconds: 0)
        _ = deadlineEngine.observe(observation(pixel: "a", metadata: ["ready"], at: 0),
                                   conditionSatisfied: true, nowNanoseconds: 0)
        _ = deadlineEngine.observe(observation(pixel: "a", metadata: ["ready"], at: 40),
                                   conditionSatisfied: true, nowNanoseconds: 40)
        let boundary = deadlineEngine.observe(observation(pixel: "a", metadata: ["ready"], at: 50),
                                              conditionSatisfied: true, nowNanoseconds: 50)
        check("hard timeout wins at the boundary over a late stable sample", boundary.stopReason == .timedOut)

        var limitPolicy = policy()
        limitPolicy = VisualRegionStabilityPolicy(stableForNanoseconds: 50,
                                                  noProgressAfterNanoseconds: 100,
                                                  timeoutAfterNanoseconds: 1_000,
                                                  maximumObservationAgeNanoseconds: 100,
                                                  minimumStableObservations: 2,
                                                  minimumNoProgressObservations: 3,
                                                  maximumObservations: 3)
        var limitEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: limitPolicy, startedAtNanoseconds: 0)
        _ = limitEngine.observe(observation(pixel: "a", metadata: ["x"], at: 0),
                                conditionSatisfied: false, nowNanoseconds: 0)
        _ = limitEngine.observe(observation(pixel: "a", metadata: ["x"], at: 10),
                                conditionSatisfied: false, nowNanoseconds: 10)
        let limit = limitEngine.observe(observation(pixel: "a", metadata: ["x"], at: 20),
                                        conditionSatisfied: false, nowNanoseconds: 20)
        check("observation count bound stops an otherwise unchanged wait", limit.stopReason == .observationLimit)

        var invalidPolicy = VisualRegionStabilityPolicy.default
        invalidPolicy = VisualRegionStabilityPolicy(stableForNanoseconds: 1,
                                                    noProgressAfterNanoseconds: 1,
                                                    timeoutAfterNanoseconds: 1,
                                                    maximumObservationAgeNanoseconds: 2,
                                                    minimumStableObservations: 2,
                                                    minimumNoProgressObservations: 2,
                                                    maximumObservations: 2)
        var policyEngine = VisualRegionStabilityEngine(expectedScope: scope(), policy: invalidPolicy, startedAtNanoseconds: 0)
        check("inconsistent bounds reject the policy", policyEngine.observe(
            observation(pixel: "a", metadata: ["x"], at: 0),
            conditionSatisfied: false, nowNanoseconds: 0).stopReason == .invalidPolicy)
    }

    private static func testRequireChangeWaitsForANewStableState() {
        let unchangedTimeoutNanoseconds: UInt64 = 5_000_000_000
        var unchangedEngine = requireChangeEngine(timeoutNanoseconds: unchangedTimeoutNanoseconds)
        let oldAtStart = unchangedEngine.observe(observation(pixel: "row A", metadata: ["same"], at: 0),
                                                 conditionSatisfied: true, nowNanoseconds: 0)
        let oldPastStableFor = unchangedEngine.observe(observation(pixel: "row A", metadata: ["same"], at: 100),
                                                       conditionSatisfied: true, nowNanoseconds: 100)
        let oldPastThreeSeconds = unchangedEngine.observe(
            observation(pixel: "row A", metadata: ["same"], at: 3_100_000_000),
            conditionSatisfied: true, nowNanoseconds: 3_100_000_000)
        check("require_change does not accept the original pixels after stable_for",
              oldAtStart.status == .waiting && oldPastStableFor.status == .waiting
                && oldPastThreeSeconds.status == .waiting)
        let unchangedTimeout = unchangedEngine.observe(
            observation(pixel: "row A", metadata: ["same"], at: unchangedTimeoutNanoseconds),
            conditionSatisfied: true, nowNanoseconds: unchangedTimeoutNanoseconds)
        check("unchanged require_change waits until the configured timeout",
              unchangedTimeout.stopReason == .timedOut)

        var changedEngine = requireChangeEngine()
        _ = changedEngine.observe(observation(pixel: "row A", metadata: ["same"], at: 0),
                                  conditionSatisfied: true, nowNanoseconds: 0)
        let firstNewValue = changedEngine.observe(observation(pixel: "row B", metadata: ["same"], at: 10),
                                                  conditionSatisfied: true, nowNanoseconds: 10)
        let notYetStable = changedEngine.observe(observation(pixel: "row B", metadata: ["same"], at: 29),
                                                 conditionSatisfied: true, nowNanoseconds: 29)
        let stableNewValue = changedEngine.observe(observation(pixel: "row B", metadata: ["same"], at: 30),
                                                   conditionSatisfied: true, nowNanoseconds: 30)
        check("first changed value starts a new stability interval",
              firstNewValue.status == .waiting && notYetStable.status == .waiting)
        check("new pixels complete only after stable_for", stableNewValue.status == .stable)
        check("stable result exposes no region fingerprints",
              !String(describing: stableNewValue).contains(observation(pixel: "row A", metadata: ["same"], at: 0).pixelFingerprint)
                && !String(describing: stableNewValue).contains(observation(pixel: "row B", metadata: ["same"], at: 10).pixelFingerprint))

        var alreadyChangedEngine = requireChangeEngine()
        let alreadyChangedFirst = alreadyChangedEngine.observe(
            observation(pixel: "row B", metadata: ["same"], at: 10),
            conditionSatisfied: true, nowNanoseconds: 10)
        let alreadyChangedStable = alreadyChangedEngine.observe(
            observation(pixel: "row B", metadata: ["same"], at: 30),
            conditionSatisfied: true, nowNanoseconds: 30)
        check("first post-baseline observation may already contain the new value",
              alreadyChangedFirst.status == .waiting && alreadyChangedStable.status == .stable)

        var cycleEngine = requireChangeEngine()
        _ = cycleEngine.observe(observation(pixel: "row A", metadata: ["same"], at: 0),
                                conditionSatisfied: true, nowNanoseconds: 0)
        _ = cycleEngine.observe(observation(pixel: "row B", metadata: ["same"], at: 10),
                                conditionSatisfied: true, nowNanoseconds: 10)
        let returnedToBaseline = cycleEngine.observe(observation(pixel: "row A", metadata: ["same"], at: 20),
                                                     conditionSatisfied: true, nowNanoseconds: 20)
        check("A-B-A never succeeds and reuses the existing cycle stop",
              returnedToBaseline.stopReason == .cycleDetected)

        var firstSampleCycleEngine = requireChangeEngine()
        _ = firstSampleCycleEngine.observe(observation(pixel: "row B", metadata: ["same"], at: 10),
                                           conditionSatisfied: true, nowNanoseconds: 10)
        let firstObservedReturn = firstSampleCycleEngine.observe(
            observation(pixel: "row A", metadata: ["same"], at: 20),
            conditionSatisfied: true, nowNanoseconds: 20)
        check("A-B-A is detected when the first new sample already contains B",
              firstObservedReturn.stopReason == .cycleDetected)
    }

    private static func requireChangeEngine(timeoutNanoseconds: UInt64 = 1_000) -> VisualRegionStabilityEngine {
        let baseline = observation(pixel: "row A", metadata: ["same"], at: 0)
        let selectedPolicy = VisualRegionStabilityPolicy(stableForNanoseconds: 20,
                                                         noProgressAfterNanoseconds: timeoutNanoseconds,
                                                         timeoutAfterNanoseconds: timeoutNanoseconds,
                                                         maximumObservationAgeNanoseconds: timeoutNanoseconds,
                                                         minimumStableObservations: 2,
                                                         minimumNoProgressObservations: 3,
                                                         maximumObservations: 10)
        return VisualRegionStabilityEngine(expectedScope: scope(), policy: selectedPolicy,
                                           startedAtNanoseconds: 0,
                                           requiresPixelChange: true,
                                           baselinePixelFingerprint: baseline.pixelFingerprint,
                                           baselineMetadataFingerprint: baseline.metadataFingerprint)
    }

    private static func scope() -> VisualRegionScope {
        VisualRegionScope(window: .init(pid: 123, processStartSeconds: 10,
                                        processStartMicroseconds: 20, windowID: 456),
                          windowFrame: CGRect(x: 0, y: 0, width: 100, height: 80),
                          regionFrame: CGRect(x: 10, y: 10, width: 50, height: 30))
    }

    private static func invalidScope() -> VisualRegionScope {
        VisualRegionScope(window: .init(pid: 123, processStartSeconds: 10,
                                        processStartMicroseconds: 20, windowID: 456),
                          windowFrame: CGRect(x: 0, y: 0, width: 100, height: 80),
                          regionFrame: CGRect(x: 90, y: 70, width: 50, height: 30))
    }

    private static func policy() -> VisualRegionStabilityPolicy {
        VisualRegionStabilityPolicy(stableForNanoseconds: 20,
                                    noProgressAfterNanoseconds: 30,
                                    timeoutAfterNanoseconds: 1_000,
                                    maximumObservationAgeNanoseconds: 100,
                                    minimumStableObservations: 2,
                                    minimumNoProgressObservations: 3,
                                    maximumObservations: 10)
    }

    private static func observation(pixel: String, metadata: [String], at time: UInt64,
                                    complete: Bool = true,
                                    scope: VisualRegionScope = scope()) -> VisualRegionObservation {
        VisualRegionObservation(scope: scope,
                                pixelFingerprint: VisualRegionFingerprint.metadataItems([pixel])!,
                                metadataFingerprint: VisualRegionFingerprint.metadataItems(metadata)!,
                                isComplete: complete, capturedAtNanoseconds: time)
    }

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if !condition() { failures.append(name) }
    }
}
