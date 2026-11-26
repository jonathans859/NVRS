import XCTest
@testable import NVRS

/// The two ends must derive the same response from the same secret and
/// nonce, or every connection fails as a "wrong secret". The expected values
/// come from the add-on's own formula, as `tools/selftest_auth.py` computes
/// it: hmac.new(secret.encode("utf-8"), nonce.encode("ascii"), sha256).
final class AuthResponseTests: XCTestCase {
    func testMatchesTheAddOn() {
        XCTAssertEqual(
            TCPSpeechTransport.authResponse(secret: "selftest-secret", nonce: "0123456789abcdef"),
            "4a879ed03d1a4989e6d2d8f054ff156d1730657962bd686527362be83d8f6d7f"
        )
    }

    /// The key is the secret's UTF-8 bytes, so a non-ASCII secret must
    /// still agree with Python.
    func testNonASCIISecret() {
        XCTAssertEqual(
            TCPSpeechTransport.authResponse(secret: "pässwort", nonce: "ff00"),
            "3def6623119f842dc10cd87993f08454b89adfc86def2e8bf06e6da8f7da2cc4"
        )
    }

    func testFreshNonceGivesFreshResponse() {
        XCTAssertNotEqual(
            TCPSpeechTransport.authResponse(secret: "s", nonce: "aa"),
            TCPSpeechTransport.authResponse(secret: "s", nonce: "ab")
        )
    }
}
