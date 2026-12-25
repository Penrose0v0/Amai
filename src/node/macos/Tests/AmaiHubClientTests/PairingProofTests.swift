import Foundation
import Testing
@testable import AmaiHubClient

@Suite("Pairing proofs")
struct PairingProofTests {
    private struct Vector: Decodable {
        var code, hubFingerprint, devicePublicKey, requestID, deviceNonce, hubNonce, deviceID, transcript, deviceProof, hubProof: String
    }

    private static var vector: Vector {
        get throws {
            var root = URL(fileURLWithPath: #filePath)
            for _ in 0..<6 { root.deleteLastPathComponent() }
            return try JSONDecoder().decode(Vector.self, from: Data(contentsOf: root.appendingPathComponent("src/proto/conformance/pairing/proofs.json")))
        }
    }

    private func proof(_ v: Vector, code: String? = nil, fingerprint: String? = nil) throws -> PairingProof {
        func bytes(_ hex: String) throws -> Data { try #require(PairingProof.bytes(hex: hex)) }
        return try #require(try PairingProof(
            code: code ?? v.code, hubFingerprint: fingerprint ?? v.hubFingerprint, devicePublicKey: bytes(v.devicePublicKey),
            requestId: v.requestID, deviceNonce: bytes(v.deviceNonce), hubNonce: bytes(v.hubNonce)
        ))
    }

    /// 与 Hub（Go）用同一份向量。
    @Test func matchesTheSharedVector() throws {
        let v = try Self.vector
        let ours = try proof(v)
        #expect(ours.deviceProof == PairingProof.bytes(hex: v.deviceProof))
        let hub = try #require(PairingProof.bytes(hex: v.hubProof))
        #expect(ours.verifies(hubProof: hub, deviceId: v.deviceID))
        #expect(!ours.verifies(hubProof: hub, deviceId: v.deviceID + "x"))
        #expect(!ours.verifies(hubProof: Data(), deviceId: v.deviceID))
    }

    /// 中间人出示的是另一张证书：验证码对，证明也对不上。
    @Test func anotherCertificateChangesTheProof() throws {
        let v = try Self.vector
        let other = String(repeating: "ab", count: 32)
        #expect(try proof(v, fingerprint: other).deviceProof != PairingProof.bytes(hex: v.deviceProof))
        #expect(try proof(v, code: "K7QM-3XP1").deviceProof != PairingProof.bytes(hex: v.deviceProof))
    }

    @Test func acceptsAddressesAsPeopleTypeThem() {
        let accepted = [
            "192.168.1.5": "192.168.1.5:47800", " mac.local ": "mac.local:47800", "mac.local:9000": "mac.local:9000",
            "::1": "[::1]:47800", "[::1]": "[::1]:47800", "[fd00::2]:9000": "[fd00::2]:9000",
        ]
        for (typed, want) in accepted { #expect(RemotePairing.normalizedAddress(typed) == want, "\(typed)") }
        for typed in ["", "  ", "https://mac.local", "mac local", "mac.local:0", "mac.local:99999"] {
            #expect(RemotePairing.normalizedAddress(typed) == nil, "\(typed)")
        }
    }
}
