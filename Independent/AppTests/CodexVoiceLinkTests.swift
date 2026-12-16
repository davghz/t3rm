import XCTest
@testable import t3rm

final class CodexVoiceLinkTests: XCTestCase {
    func testAcceptsOnlyAnExactVoiceSessionURL() {
        let nonce = "0123456789abcdef0123456789abcdef"
        let prefix = CodexVoiceLink.scheme + "://session/"
        let valid = prefix + nonce
        XCTAssertTrue(CodexVoiceLink.accepts(URL(string: valid)!))
        for candidate in [
            prefix + nonce.uppercased(), prefix + String(nonce.dropLast()), valid + "0",
            valid + "?next=other", valid + "#token", valid + "/", prefix + "%30" + nonce.dropFirst(),
            "other://session/" + nonce, CodexVoiceLink.scheme + "://user@session/" + nonce,
        ] {
            XCTAssertFalse(CodexVoiceLink.accepts(URL(string: candidate)!), candidate)
        }
    }
}
