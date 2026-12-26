import CommonCrypto
import CryptoKit
import Foundation

/// 配对时双方证明自己知道验证码的计算（`src/proto/amai/v1/pairing.proto`、ADR-0027）。Hub 端是 `internal/auth/pairing_requests.go`，
/// 两边用同一份向量核对：`src/proto/conformance/pairing/proofs.json`。
///
/// 验证码不发给对方，证明里绑着这台设备看到的 Hub 证书指纹：第一次连接时还不知道该信任哪张证书，有中间人时两边的指纹不同，
/// 证明对不上。
package struct PairingProof: Sendable {
    package let deviceProof: Data
    private let key: SymmetricKey

    static let iterations: UInt32 = 200_000

    /// - Parameter hubFingerprint: 这台设备在连接上看到的 Hub 证书的 SHA-256（十六进制）。
    package init?(code: String, hubFingerprint: String, devicePublicKey: Data, requestId: String, deviceNonce: Data, hubNonce: Data) {
        guard let fingerprint = Self.bytes(hex: hubFingerprint), fingerprint.count == 32 else { return nil }
        let transcript = Self.transcript([Data("amai-pair-v1".utf8), fingerprint, devicePublicKey, Data(requestId.utf8), deviceNonce, hubNonce])
        guard let derived = Self.derive(code: Self.normalize(code), salt: transcript) else { return nil }
        key = SymmetricKey(data: derived)
        deviceProof = Data(HMAC<SHA256>.authenticationCode(for: Data("amai-pair-v1 device".utf8), using: key))
    }

    /// Hub 的证明：它知道验证码，并且登记的就是这个设备标识。比较时间与内容无关。
    package func verifies(hubProof: Data, deviceId: String) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(hubProof, authenticating: Data("amai-pair-v1 hub".utf8) + Data([0]) + Data(deviceId.utf8), using: key)
    }

    /// 验证码的规范形式：去掉空白与 "-"，大写，O 当作 0，I 与 L 当作 1。
    static func normalize(_ code: String) -> String {
        String(code.uppercased().compactMap { character in
            switch character {
            case "-": nil
            case "O": "0"
            case "I", "L": "1"
            default: character.isWhitespace ? nil : character
            }
        })
    }

    static func transcript(_ parts: [Data]) -> Data {
        var hash = SHA256()
        for part in parts {
            withUnsafeBytes(of: UInt32(part.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: part)
        }
        return Data(hash.finalize())
    }

    private static func derive(code: String, salt: Data) -> Data? {
        var out = Data(count: 32)
        let password = Array(code.utf8).map { CChar(bitPattern: $0) }
        let status = out.withUnsafeMutableBytes { output in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), password, password.count,
                    saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                    output.bindMemory(to: UInt8.self).baseAddress, 32
                )
            }
        }
        return status == kCCSuccess ? out : nil
    }

    static func bytes(hex: String) -> Data? {
        let digits = Array(hex.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var out = Data(capacity: digits.count / 2)
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[i...(i + 1)], as: UTF8.self), radix: 16) else { return nil }
            out.append(byte)
        }
        return out
    }
}
