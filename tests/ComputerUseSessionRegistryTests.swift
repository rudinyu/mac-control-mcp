@main
enum ComputerUseSessionRegistryTests {
    private struct ProcessIdentity {
        let pid: Int32
        let startSeconds: Int64
        let startMicroseconds: Int64
    }

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    static func main() {
        registrationLookupConsumeAndIsolation()
        backgroundInputInvalidatesOnlyTheSameProcessIdentity()
        staleGenerationLookupRetiresOnlyTheRequestedToken()
        evictionAndByteBudget()
        expiry()
        statusSnapshot()
        print("ComputerUseSessionRegistryTests: all checks passed")
    }

    private static func registrationLookupConsumeAndIsolation() {
        var registry = ComputerUseSessionRegistry<String>(maximumCount: 3, lifetime: 10,
                                                          maximumEstimatedBytes: 100)
        check(registry.register("window-a", screenshotID: "token-a", estimatedBytes: 20, now: 0),
              "first session should register")
        check(registry.register("window-b", screenshotID: "token-b", estimatedBytes: 30, now: 1),
              "a second window session should register independently")
        check(registry.lookup("token-a", now: 2) == "window-a",
              "looking up a session must not consume it")
        check(registry.consume("token-a", now: 2) == "window-a",
              "consuming a session returns that exact value")
        check(registry.lookup("token-a", now: 2) == nil,
              "a consumed token must not be reusable")
        check(registry.lookup("token-b", now: 2) == "window-b",
              "consuming one window must preserve an independent session")
        check(registry.count == 1 && registry.estimatedBytes == 30,
              "removing one token must release only its retained image budget")
    }

    private static func backgroundInputInvalidatesOnlyTheSameProcessIdentity() {
        var registry = ComputerUseSessionRegistry<ProcessIdentity>(maximumCount: 5, lifetime: 100,
                                                                   maximumEstimatedBytes: 100)
        check(registry.register(ProcessIdentity(pid: 41, startSeconds: 100, startMicroseconds: 1),
                                screenshotID: "acting-window", estimatedBytes: 10, now: 0),
              "acting process session should register")
        check(registry.register(ProcessIdentity(pid: 41, startSeconds: 100, startMicroseconds: 1),
                                screenshotID: "same-process-window", estimatedBytes: 10, now: 1),
              "sibling window in the same process should register")
        check(registry.register(ProcessIdentity(pid: 41, startSeconds: 200, startMicroseconds: 1),
                                screenshotID: "reused-pid", estimatedBytes: 10, now: 2),
              "a reused PID with a different process start should register")
        check(registry.register(ProcessIdentity(pid: 52, startSeconds: 300, startMicroseconds: 1),
                                screenshotID: "unrelated-process", estimatedBytes: 10, now: 3),
              "an unrelated process session should register")

        let invalidated = registry.removeAll { session in
            session.pid == 41 && session.startSeconds == 100 && session.startMicroseconds == 1
        }
        check(invalidated == 2, "background input must invalidate the active process identity's sessions")
        check(registry.lookup("acting-window", now: 4) == nil
                  && registry.lookup("same-process-window", now: 4) == nil,
              "current and sibling-window tokens for the same process identity must be removed")
        check(registry.lookup("reused-pid", now: 4)?.startSeconds == 200,
              "a reused PID with a different process start must remain isolated")
        check(registry.lookup("unrelated-process", now: 4)?.pid == 52,
              "background input must preserve tokens for unrelated processes")
    }

    private static func staleGenerationLookupRetiresOnlyTheRequestedToken() {
        let first = TargetProcessIdentity(bundleIdentifier: "org.example.first", pid: 41,
                                         processStartSeconds: 100, processStartMicroseconds: 1)!
        let second = TargetProcessIdentity(bundleIdentifier: "org.example.second", pid: 52,
                                          processStartSeconds: 300, processStartMicroseconds: 1)!
        let epoch = TargetProcessGenerationValue(instanceID: "00000000-0000-0000-0000-000000000001", value: 1)
        let firstStamp = TargetProcessObservationStamp(globalEpoch: epoch, targets: [
            TargetProcessBoundGeneration(identity: first,
                                         generation: TargetProcessGenerationValue(instanceID: "00000000-0000-0000-0000-000000000002", value: 1))
        ])
        let secondStamp = TargetProcessObservationStamp(globalEpoch: epoch, targets: [
            TargetProcessBoundGeneration(identity: second,
                                         generation: TargetProcessGenerationValue(instanceID: "00000000-0000-0000-0000-000000000003", value: 1))
        ])
        var registry = ComputerUseSessionRegistry<String>()
        check(registry.register("first", screenshotID: "first-token", estimatedBytes: 1,
                                now: 0, generationStamp: firstStamp), "register generation-bound first token")
        check(registry.register("second", screenshotID: "second-token", estimatedBytes: 1,
                                now: 1, generationStamp: secondStamp), "register generation-bound second token")
        let staleRejected = registry.lookup("first-token", now: 2,
                                            isGenerationCurrent: { _ in false }) == nil
        let unrelatedKept = registry.lookup("second-token", now: 2,
                                            isGenerationCurrent: { $0.includes(second) }) == "second"
        check(staleRejected && unrelatedKept && registry.count == 1,
              "generation-aware lookup retires a stale screenshot token without clearing an unrelated process")
    }

    private static func evictionAndByteBudget() {
        var countBounded = ComputerUseSessionRegistry<String>(maximumCount: 2, lifetime: 100,
                                                             maximumEstimatedBytes: 100)
        check(countBounded.register("a", screenshotID: "a", estimatedBytes: 20, now: 0), "register a")
        check(countBounded.register("b", screenshotID: "b", estimatedBytes: 20, now: 1), "register b")
        check(countBounded.register("c", screenshotID: "c", estimatedBytes: 20, now: 2), "register c")
        check(countBounded.lookup("a", now: 2) == nil && countBounded.lookup("b", now: 2) == "b"
                  && countBounded.lookup("c", now: 2) == "c",
              "capacity eviction must remove the oldest registration")

        var byteBounded = ComputerUseSessionRegistry<String>(maximumCount: 4, lifetime: 100,
                                                             maximumEstimatedBytes: 50)
        check(byteBounded.register("a", screenshotID: "a", estimatedBytes: 30, now: 0), "register byte a")
        check(byteBounded.register("b", screenshotID: "b", estimatedBytes: 25, now: 1), "register byte b")
        check(byteBounded.lookup("a", now: 1) == nil && byteBounded.lookup("b", now: 1) == "b",
              "byte-budget eviction must remove the oldest entries until the new image fits")
        check(byteBounded.estimatedBytes == 25,
              "evicted image costs must no longer count toward the bounded budget")
        check(!byteBounded.register("oversized", screenshotID: "large", estimatedBytes: 51, now: 2),
              "a single image larger than the budget must not be retained")
        check(byteBounded.lookup("b", now: 2) == "b",
              "rejecting an oversized session must not evict a valid session")
    }

    private static func expiry() {
        var registry = ComputerUseSessionRegistry<String>(maximumCount: 3, lifetime: 5,
                                                          maximumEstimatedBytes: 100)
        check(registry.register("expires", screenshotID: "expires", estimatedBytes: 10, now: 10),
              "session should register")
        check(registry.lookup("expires", now: 14.999) == "expires",
              "session remains valid before expiry")
        check(registry.lookup("expires", now: 15) == nil,
              "session expires at its deadline")
        check(registry.count == 0 && registry.estimatedBytes == 0,
              "expiry must release its retained image budget")
    }

    private static func statusSnapshot() {
        var registry = ComputerUseSessionRegistry<String>(maximumCount: 3, lifetime: 5,
                                                          maximumEstimatedBytes: 100)
        check(registry.register("private-session-value", screenshotID: "private-token",
                                estimatedBytes: 40, now: 10), "status fixture should register")
        check(registry.register("another-private-value", screenshotID: "another-token",
                                estimatedBytes: 25, now: 11), "second status fixture should register")

        let live = registry.status(now: 14.999)
        check(live == ComputerUseSessionRegistryStatus(
            retainedObservations: 2,
            estimatedImageBytes: 65,
            maximumObservations: 3,
            maximumEstimatedImageBytes: 100,
            maximumAgeSeconds: 5
        ), "status should report only bounded counts, bytes, and configured limits")

        let json = live.json
        check(json["scope"] as? String == "responding_helper",
              "status scope should identify only the responding Helper")
        check(Set(json.keys) == Set([
            "scope", "retained_observations", "estimated_image_bytes",
            "maximum_observations", "maximum_estimated_image_bytes", "maximum_age_seconds"
        ]), "status must omit screenshot tokens, target generations, and cross-Helper counts")

        let afterExpiry = registry.status(now: 16)
        check(afterExpiry.retainedObservations == 0 && afterExpiry.estimatedImageBytes == 0,
              "status should prune expired sessions before reporting counts")
        check(registry.count == 0 && registry.estimatedBytes == 0,
              "status expiry pruning should release retained image accounting")
    }
}
