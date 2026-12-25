import Foundation

/// Notices a link that died without saying so, from both ends.
///
/// The app confirms every message from the PC with a ping, so the add-on
/// knows within seconds that a silent phone is gone and gives the PC its own
/// speech back. The add-on answers each ping with a pong, so the app knows
/// the same about the PC. With nothing going on, a ping every `idleInterval`
/// keeps both sides informed.
///
/// Add-ons before 0.5.0 ignore the ping. Until a first pong has come, silence
/// proves nothing and the app sends no further pings.
///
/// Pure state, no clock and no socket, so the rules can be tested. Times are
/// `systemUptime` seconds.
struct LinkHeartbeat {
    enum Verdict: Equatable {
        case fine, ping, dead
    }

    static let tick = 0.5
    static let idleInterval = 10.0
    /// Longer than the stalls of up to half a second that Wi-Fi and mobile
    /// links have as a matter of course.
    static let answerTimeout = 3.0

    private(set) var peerAnswers = false
    private var owes = false
    private var lastPing = 0.0
    private var unansweredSince: Double?
    private var lastCheck: Double?

    /// The PC sent something since our last ping, and waits to hear that it
    /// arrived.
    var owesConfirmation: Bool { peerAnswers && owes }

    /// Any bytes at all prove the link works.
    mutating func received() {
        unansweredSince = nil
    }

    mutating func pongReceived() {
        peerAnswers = true
    }

    /// Any complete message other than a pong.
    mutating func messageReceived() {
        owes = true
    }

    mutating func pingSent(at now: Double) {
        owes = false
        lastPing = now
        if unansweredSince == nil {
            unansweredSince = now
        }
    }

    mutating func check(at now: Double) -> Verdict {
        // The app was suspended or held up: the answer may be waiting to be
        // read, so its time starts over.
        if let lastCheck, now - lastCheck > Self.answerTimeout / 2, unansweredSince != nil {
            unansweredSince = now
        }
        lastCheck = now
        guard peerAnswers else { return .fine }
        if let unansweredSince {
            return now - unansweredSince >= Self.answerTimeout ? .dead : .fine
        }
        return now - lastPing >= Self.idleInterval ? .ping : .fine
    }
}
