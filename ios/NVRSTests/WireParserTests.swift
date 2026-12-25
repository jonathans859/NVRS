import XCTest
@testable import NVRS

final class WireParserTests: XCTestCase {
    private func parse(_ json: String) -> ServerMessage? {
        WireParser.parse(Data(json.utf8))
    }

    func testSpeechEnvelopeKeepsItemsInOrder() throws {
        let message = parse("""
        {"seq": 7, "priority": "now", "ts": 1.5, "items": [
            {"type": "lang", "lang": "de_DE"},
            {"type": "text", "value": "Hallo"},
            {"type": "pitch", "offset": 30},
            {"type": "break", "ms": 120},
            {"type": "beep", "hz": 2000, "ms": 50, "left": 50, "right": 50},
            {"type": "somethingNew", "value": 1},
            {"type": "phoneme", "ipa": "x", "text": "Welt"}
        ]}
        """)
        guard case .speech(let envelope) = message else {
            return XCTFail("expected speech, got \(String(describing: message))")
        }
        XCTAssertEqual(envelope.seq, 7)
        XCTAssertEqual(envelope.priority, .now)
        XCTAssertEqual(envelope.items.count, 7)
        guard case .pitch(let offset, let multiplier) = envelope.items[2] else {
            return XCTFail("expected pitch")
        }
        XCTAssertEqual(offset, 30)
        XCTAssertNil(multiplier)
        guard case .pause(let ms) = envelope.items[3] else { return XCTFail("expected break") }
        XCTAssertEqual(ms, 120)
        guard case .unknown = envelope.items[5] else {
            return XCTFail("an unknown item type must be skipped, not fail the envelope")
        }
        XCTAssertEqual(envelope.plainText, "Hallo Welt")
    }

    func testPong() {
        guard case .pong = parse(#"{"type":"pong"}"#) else {
            return XCTFail("expected pong")
        }
    }

    func testMalformedLineIsRejected() {
        XCTAssertNil(parse("{not json"))
        XCTAssertNil(parse(#"{"seq": 1}"#), "an envelope without items is not speech")
    }

    func testUnknownControlTypeIsIgnored() {
        guard case .unknown = parse(#"{"type": "fromTheFuture"}"#) else {
            return XCTFail("unknown control messages must parse as .unknown")
        }
    }

    func testChallengePassesSchemeUp() {
        guard case .challenge(let nonce, let scheme) = parse(#"{"type": "challenge", "nonce": "ab", "scheme": "hmac-sha256"}"#) else {
            return XCTFail("expected challenge")
        }
        XCTAssertEqual(nonce, "ab")
        XCTAssertEqual(scheme, "hmac-sha256")

        // An unknown scheme still parses: refusing it is the transport's job.
        guard case .challenge(_, let other) = parse(#"{"type": "challenge", "nonce": "ab", "scheme": "pq-2030"}"#) else {
            return XCTFail("expected challenge")
        }
        XCTAssertEqual(other, "pq-2030")

        guard case .unknown = parse(#"{"type": "challenge"}"#) else {
            return XCTFail("a challenge without a nonce cannot be answered")
        }
    }

    func testHelloWithoutVersionsMeansProtocolOne() {
        guard case .hello(let peer, let peerMin, let server) = parse(#"{"type": "hello"}"#) else {
            return XCTFail("expected hello")
        }
        XCTAssertEqual(peer, 1)
        XCTAssertEqual(peerMin, 1)
        XCTAssertNil(server)
    }

    func testErrorCarriesTheAddOnsReason() {
        guard case .error(let code, let message) = parse(#"{"type": "error", "code": "protocol", "message": "Update the app."}"#) else {
            return XCTFail("expected error")
        }
        XCTAssertEqual(code, "protocol")
        XCTAssertEqual(message, "Update the app.")
    }

    func testBeepDefaults() {
        guard case .beep(let hz, let ms, let left, let right) = parse(#"{"type": "beep"}"#) else {
            return XCTFail("expected beep")
        }
        XCTAssertEqual(hz, 440)
        XCTAssertEqual(ms, 40)
        XCTAssertEqual(left, 50)
        XCTAssertEqual(right, 50)
    }
}
