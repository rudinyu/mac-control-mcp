import Foundation

/// Identifies one running application process without reading its windows or user activity.
struct FrontmostApplicationIdentity: Equatable {
    let bundleIdentifier: String
    let processIdentifier: Int32
    let processStartTime: TimeInterval?

    init?(
        bundleIdentifier: String?,
        processIdentifier: Int32,
        processStartTime: TimeInterval? = nil
    ) {
        guard let bundleIdentifier,
              !bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              processIdentifier > 0,
              processStartTime.map({ $0.isFinite && $0 >= 0 }) ?? true
        else { return nil }

        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.processStartTime = processStartTime
    }
}

enum FrontmostApplicationChange: Equatable {
    case unchanged
    case changed
    case unavailable

    var requiresPause: Bool {
        self != .unchanged
    }
}

/// Holds only the current baseline identity and fails closed when it cannot be verified.
struct FrontmostApplicationChangeDetector {
    private var baseline: FrontmostApplicationIdentity?

    /// Establishes a baseline for startup or an explicit Return Control action.
    mutating func start(identity: FrontmostApplicationIdentity?) -> Bool {
        guard let identity else {
            baseline = nil
            return false
        }
        baseline = identity
        return true
    }

    /// Reports a process identity change and advances the baseline for the next poll.
    mutating func observe(identity: FrontmostApplicationIdentity?) -> FrontmostApplicationChange {
        guard let baseline, let identity else {
            self.baseline = nil
            return .unavailable
        }
        guard identity == baseline else {
            self.baseline = identity
            return .changed
        }
        return .unchanged
    }
}

/// Delivers activation notifications through an injectable NotificationCenter and keeps
/// observer ownership bounded to the period in which local control is being monitored.
final class FrontmostApplicationActivationMonitor {
    typealias IdentityReader = (Notification) -> FrontmostApplicationIdentity?
    typealias ChangeHandler = (FrontmostApplicationChange) -> Void

    private let notificationCenter: NotificationCenter
    private let notificationName: Notification.Name
    private let deliveryQueue: OperationQueue?
    private let identityReader: IdentityReader
    private var detector = FrontmostApplicationChangeDetector()
    private var observer: NSObjectProtocol?
    private var changeHandler: ChangeHandler?

    var isMonitoring: Bool { observer != nil }

    init(
        notificationCenter: NotificationCenter,
        notificationName: Notification.Name,
        deliveryQueue: OperationQueue? = .main,
        identityReader: @escaping IdentityReader
    ) {
        self.notificationCenter = notificationCenter
        self.notificationName = notificationName
        self.deliveryQueue = deliveryQueue
        self.identityReader = identityReader
    }

    /// Starts or refreshes the baseline without ever installing duplicate observers.
    @discardableResult
    func start(
        baselineIdentity: FrontmostApplicationIdentity?,
        onChange: @escaping ChangeHandler
    ) -> Bool {
        guard let baselineIdentity,
              detector.start(identity: baselineIdentity) else {
            stop()
            return false
        }

        changeHandler = onChange
        guard observer == nil else { return true }

        observer = notificationCenter.addObserver(
            forName: notificationName,
            object: nil,
            queue: deliveryQueue
        ) { [weak self] notification in
            self?.receive(notification)
        }
        return observer != nil
    }

    func stop() {
        if let observer {
            notificationCenter.removeObserver(observer)
            self.observer = nil
        }
        changeHandler = nil
        _ = detector.start(identity: nil)
    }

    private func receive(_ notification: Notification) {
        let result = detector.observe(identity: identityReader(notification))
        changeHandler?(result)
    }

    deinit {
        if let observer { notificationCenter.removeObserver(observer) }
    }
}
