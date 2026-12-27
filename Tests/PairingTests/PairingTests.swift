import XCTest
@testable import MacLogic

final class PairingTests: XCTestCase {
    // RFC 4231, test case 2: a published HMAC-SHA256 answer, so a change to the
    // proof format (which would lock out paired iPads) fails here.
    func testProofMatchesPublishedAnswer() {
        XCTAssertEqual(Pairing.proof(key: "Jefe", nonce: "what do ya want for nothing?"),
                       "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
    }

    func testAcceptsProofMadeWithTheKey() {
        let key = Pairing.newKey(), nonce = Pairing.newNonce()
        XCTAssertTrue(Pairing.isValid(proof: Pairing.proof(key: key, nonce: nonce), key: key, nonce: nonce))
    }

    func testRejectsProofMadeWithAnotherKey() {
        let nonce = Pairing.newNonce()
        let proof = Pairing.proof(key: Pairing.newKey(), nonce: nonce)
        XCTAssertFalse(Pairing.isValid(proof: proof, key: Pairing.newKey(), nonce: nonce))
    }

    func testRejectsReplayedProof() {
        let key = Pairing.newKey()
        let old = Pairing.proof(key: key, nonce: Pairing.newNonce())
        XCTAssertFalse(Pairing.isValid(proof: old, key: key, nonce: Pairing.newNonce()))
    }

    func testRejectsMalformedProofs() {
        let key = Pairing.newKey(), nonce = Pairing.newNonce()
        let good = Pairing.proof(key: key, nonce: nonce)
        for bad in ["", String(good.dropLast()), good + "0", good.uppercased() + " "] {
            XCTAssertFalse(Pairing.isValid(proof: bad, key: key, nonce: nonce))
        }
    }

    func testKeysAndNoncesAreRandomAndLongEnough() {
        XCTAssertNotEqual(Pairing.newKey(), Pairing.newKey())
        XCTAssertNotEqual(Pairing.newNonce(), Pairing.newNonce())
        XCTAssertGreaterThanOrEqual(Pairing.newKey().count, 32)   // both apps reject shorter keys
        XCTAssertEqual(Pairing.newNonce().count, 32)
    }
}

final class LimiterTests: XCTestCase {
    private final class Clock { var now: TimeInterval = 1000 }

    func testFifthFailureBlocksForFiveMinutes() {
        let clock = Clock()
        var limiter = Limiter(clock: { clock.now })
        for _ in 1...4 { XCTAssertFalse(limiter.fail()) }
        XCTAssertFalse(limiter.isBlocked)
        XCTAssertTrue(limiter.fail())
        XCTAssertTrue(limiter.isBlocked)
        clock.now += 299
        XCTAssertTrue(limiter.isBlocked)
        clock.now += 2
        XCTAssertFalse(limiter.isBlocked)
    }

    func testOldFailuresDontCount() {
        let clock = Clock()
        var limiter = Limiter(clock: { clock.now })
        for _ in 1...4 { _ = limiter.fail() }
        clock.now += 61
        XCTAssertFalse(limiter.fail())
        XCTAssertFalse(limiter.isBlocked)
    }

    func testSuccessClearsFailures() {
        let clock = Clock()
        var limiter = Limiter(clock: { clock.now })
        for _ in 1...4 { _ = limiter.fail() }
        limiter.reset()
        XCTAssertFalse(limiter.fail())
        XCTAssertFalse(limiter.isBlocked)
    }
}
