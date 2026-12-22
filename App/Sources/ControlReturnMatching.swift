import CryptoKit
import Foundation

/// Time-based one-time codes, as authenticator apps show them (RFC 6238: SHA-1, six digits, 30 seconds).
enum OneTimeCode {
    static let stepSeconds: TimeInterval = 30

    static func step(at date: Date) -> Int64 { Int64((date.timeIntervalSince1970 / stepSeconds).rounded(.down)) }

    static func code(secret: Data, step: Int64) -> String {
        let counter = withUnsafeBytes(of: step.bigEndian) { Data($0) }
        let hash = Array(HMAC<Insecure.SHA1>.authenticationCode(for: counter, using: SymmetricKey(data: secret)))
        let offset = Int(hash[19] & 0x0f)
        let value = hash[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x7fff_ffff
        return String(format: "%06u", value % 1_000_000)
    }

    /// Only the code of this moment, because matching needs the phone's clock to be right too.
    static func isCurrent(_ text: String, secret: Data, at date: Date) -> Bool {
        let digits = text.filter { !$0.isWhitespace }
        return code(secret: secret, step: step(at: date)) == digits
    }

    /// What the QR code holds.
    static func link(secret: Data, account: String) -> String {
        var parts = URLComponents()
        parts.scheme = "otpauth"
        parts.host = "totp"
        parts.path = "/MacControl:\(account)"
        parts.queryItems = [URLQueryItem(name: "secret", value: base32(secret)), URLQueryItem(name: "issuer", value: "MacControl")]
        return parts.string ?? ""
    }

    static func base32(_ data: Data) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var text = "", buffer = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8 | Int(byte)) & 0xffff
            bits += 8
            while bits >= 5 {
                bits -= 5
                text.append(alphabet[buffer >> bits & 31])
            }
        }
        if bits > 0 { text.append(alphabet[buffer << (5 - bits) & 31]) }
        return text
    }
}

/// Lets the person prove that they hold their phone without typing a secret into the conversation: among ten numbers
/// they choose the one their authenticator app shows, twice. A program that guesses is right once in a hundred times,
/// and one wrong choice deletes the secret. Only MacControl.app knows which number is right.
struct ControlReturnMatching {
    static let rounds = 2
    static let optionCount = 10
    /// How often one attempt may show new numbers because none matched.
    static let maximumRefreshes = 4
    static let maximumAttempts = 5
    /// How long after its numbers appear a choice still counts.
    static let answerSeconds: TimeInterval = 130
    /// Enough of a code's time has to be left to find it on the phone.
    static let minimumRemainingSeconds: TimeInterval = 15

    enum Outcome: Equatable { case next, matched, wrong, expired }

    private struct Attempt {
        var request: ControlReturnRequest
        var round = 1
        var refreshes = 0
        var code = ""
        var options: [String] = []
        var showAt: Date
        var isShown = false
    }

    private var attempt: Attempt?
    /// Two sets of numbers for the same code would give it away, so each code is used once, whoever asks.
    private var lastStep: Int64
    private var attempts: (epoch: UUID, count: Int)?

    init(now: Date) { lastStep = OneTimeCode.step(at: now) }

    mutating func begin(_ request: ControlReturnRequest, secret: Data, now: Date,
                        isRunning: (ActivityProcess) -> Bool = { $0.isRunning }) -> ControlReturnProblem? {
        if let attempt, attempt.request.process != request.process, isRunning(attempt.request.process),
           now < attempt.showAt.addingTimeInterval(Self.answerSeconds) { return .busy }
        attempt = nil
        let count = attempts?.epoch == request.epoch ? attempts?.count ?? 0 : 0
        guard count < Self.maximumAttempts else { return .tooManyAttempts }
        attempts = (request.epoch, count + 1)
        attempt = Attempt(request: request, showAt: now)
        prepare(secret: secret, now: now)
        return nil
    }

    /// The numbers to show, once, when their time has come.
    mutating func due(now: Date) -> (request: ControlReturnRequest, challenge: ControlReturnChallenge)? {
        guard var current = attempt, !current.isShown, now >= current.showAt else { return nil }
        current.isShown = true
        attempt = current
        return (current.request, ControlReturnChallenge(round: current.round, options: current.options))
    }

    mutating func answer(_ request: ControlReturnRequest, choice: String?, secret: Data, now: Date) -> Outcome {
        guard var current = attempt, current.isShown, current.request.id == request.id, current.request.process == request.process,
              current.request.epoch == request.epoch, now >= current.showAt,
              now < current.showAt.addingTimeInterval(Self.answerSeconds) else {
            if attempt?.request.id == request.id { attempt = nil }
            return .expired
        }
        if let choice {
            guard choice == current.code else {
                attempt = nil
                return .wrong
            }
            guard current.round < Self.rounds else {
                attempt = nil
                return .matched
            }
            current.round += 1
        } else {
            guard current.refreshes < Self.maximumRefreshes else {
                attempt = nil
                return .expired
            }
            current.refreshes += 1
        }
        current.request = request
        attempt = current
        prepare(secret: secret, now: now)
        return .next
    }

    mutating func stop(_ request: ControlReturnRequest) {
        if attempt?.request.id == request.id, attempt?.request.process == request.process { attempt = nil }
    }

    private mutating func prepare(secret: Data, now: Date) {
        var step = OneTimeCode.step(at: now)
        if Double(step + 1) * OneTimeCode.stepSeconds - now.timeIntervalSince1970 < Self.minimumRemainingSeconds { step += 1 }
        step = max(step, lastStep + 1)
        lastStep = step
        let code = OneTimeCode.code(secret: secret, step: step)
        // The phone may show the code before or after; as a wrong option it would mislead the person.
        let neighbours = Set([step - 1, step + 1].map { OneTimeCode.code(secret: secret, step: $0) })
        var options: Set<String> = [code]
        while options.count < Self.optionCount {
            let other = String(format: "%06u", UInt32.random(in: 0..<1_000_000))
            if !neighbours.contains(other) { options.insert(other) }
        }
        attempt?.code = code
        attempt?.options = options.shuffled()
        attempt?.showAt = max(now, Date(timeIntervalSince1970: Double(step) * OneTimeCode.stepSeconds))
        attempt?.isShown = false
    }
}
