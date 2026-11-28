import XCTest

final class DesktopNetworkExtensionRemovalAuthorizationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Audit round 2, finding 4: the immediate removal passage used to be one
    /// fixed, publicly known text. It is now generated for each request.
    func testPassageIsGeneratedPerRequestAndHasEightyWords() {
        let first = DesktopNetworkExtensionRemovalGate.makeChallenge(at: now)
        let second = DesktopNetworkExtensionRemovalGate.makeChallenge(at: now)
        XCTAssertEqual(first.requiredPassage.split(separator: " ").count, 80)
        XCTAssertNotEqual(first.requiredPassage, second.requiredPassage)
        XCTAssertTrue(DesktopNetworkExtensionRemovalGate.explanation.contains("stops filtering on this Mac"))
    }

    func testValidationNeedsThatRequestsPassageBeforeItExpires() {
        let challenge = DesktopNetworkExtensionRemovalGate.makeChallenge(at: now)
        let other = DesktopNetworkExtensionRemovalGate.makeChallenge(at: now)
        XCTAssertEqual(DesktopNetworkExtensionRemovalGate.validate(typedPassage: challenge.requiredPassage, challenge: challenge, at: now), .authorized)
        XCTAssertEqual(DesktopNetworkExtensionRemovalGate.validate(typedPassage: other.requiredPassage, challenge: challenge, at: now), .passageMismatch)
        XCTAssertEqual(DesktopNetworkExtensionRemovalGate.validate(typedPassage: "", challenge: challenge, at: now), .passageMismatch)
        XCTAssertEqual(DesktopNetworkExtensionRemovalGate.validate(typedPassage: challenge.requiredPassage, challenge: challenge,
                                                                    at: now.addingTimeInterval(31 * 60)), .expired)
    }
}
