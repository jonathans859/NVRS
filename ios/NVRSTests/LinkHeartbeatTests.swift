import XCTest
@testable import NVRS

final class LinkHeartbeatTests: XCTestCase {
    /// A link whose add-on has answered its first ping, at time 0.
    private func answered() -> LinkHeartbeat {
        var heartbeat = LinkHeartbeat()
        heartbeat.pingSent(at: 0)
        heartbeat.received()
        heartbeat.pongReceived()
        return heartbeat
    }

    /// Checks every half second, as the transport does, and returns the first
    /// verdict other than `.fine` with its time.
    private func firstVerdict(
        _ heartbeat: inout LinkHeartbeat, from start: Double, to end: Double
    ) -> (LinkHeartbeat.Verdict, Double)? {
        for now in stride(from: start, through: end, by: LinkHeartbeat.tick) {
            let verdict = heartbeat.check(at: now)
            if verdict != .fine { return (verdict, now) }
        }
        return nil
    }

    func testAnOlderAddOnIsNeverDeclaredDead() {
        var heartbeat = LinkHeartbeat()
        heartbeat.pingSent(at: 0)
        heartbeat.received()
        heartbeat.messageReceived()
        XCTAssertFalse(heartbeat.owesConfirmation)
        XCTAssertNil(firstVerdict(&heartbeat, from: 0, to: 120))
    }

    func testAMessageIsConfirmedOnceAndAPongIsNot() {
        var heartbeat = answered()
        XCTAssertFalse(heartbeat.owesConfirmation)
        heartbeat.received()
        heartbeat.messageReceived()
        XCTAssertTrue(heartbeat.owesConfirmation)
        heartbeat.pingSent(at: 1)
        XCTAssertFalse(heartbeat.owesConfirmation)
        heartbeat.received()
        heartbeat.pongReceived()
        XCTAssertFalse(heartbeat.owesConfirmation)
    }

    func testAnUnansweredPingEndsTheLinkAfterThreeSeconds() throws {
        var heartbeat = answered()
        heartbeat.pingSent(at: 1)
        // A second one must not push the deadline back.
        heartbeat.pingSent(at: 2)
        let (verdict, at) = try XCTUnwrap(firstVerdict(&heartbeat, from: 1, to: 20))
        XCTAssertEqual(verdict, .dead)
        XCTAssertEqual(at, 4)
    }

    func testAnyDataCountsAsAnAnswer() {
        var heartbeat = answered()
        heartbeat.pingSent(at: 1)
        XCTAssertNil(firstVerdict(&heartbeat, from: 1, to: 3.5))
        heartbeat.received()
        XCTAssertNil(firstVerdict(&heartbeat, from: 4, to: 10))
    }

    func testAnIdleLinkIsPingedEveryTenSeconds() throws {
        var heartbeat = answered()
        let (verdict, at) = try XCTUnwrap(firstVerdict(&heartbeat, from: 0.5, to: 30))
        XCTAssertEqual(verdict, .ping)
        XCTAssertEqual(at, 10)
    }

    func testTimeSpentSuspendedIsNotHeldAgainstThePC() throws {
        var heartbeat = answered()
        heartbeat.pingSent(at: 1)
        XCTAssertEqual(heartbeat.check(at: 1.5), .fine)
        XCTAssertEqual(heartbeat.check(at: 60), .fine)
        let (verdict, at) = try XCTUnwrap(firstVerdict(&heartbeat, from: 60.5, to: 80))
        XCTAssertEqual(verdict, .dead)
        XCTAssertEqual(at, 63)
    }
}
