// 生成设备登录签名的跨语言向量：CryptoKit 的 P-256 密钥对 Host 的 nonce 签名（ECDSA / SHA-256，DER），
// Host（Go）用 ecdsa.VerifyASN1 校验。只用系统框架。
//
//   swiftc -O -o /tmp/amai-auth-vectors spec/auth/gen/main.swift && /tmp/amai-auth-vectors > spec/auth/p256-login.jsonl
//
// ECDSA 的签名带随机数，每次生成的结果不同；向量文件是某一次运行的固定样例，公钥也在向量里，所以不需要保存私钥。
import CryptoKit
import Foundation

func line(_ fields: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

func randomNonce() -> Data { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }

for index in 0..<6 {
    let key = P256.Signing.PrivateKey()
    let nonce = randomNonce()
    // CryptoKit 的 signature(for:) 对数据做 SHA-256 后签名：与 Host 的 "SHA-256(nonce) 上的 ECDSA" 是同一件事。
    let signature = try! key.signature(for: nonce)
    line([
        "name": "cryptokit-valid-\(index)",
        "public_key": key.publicKey.x963Representation.base64EncodedString(),
        "nonce": nonce.base64EncodedString(),
        "signature": signature.derRepresentation.base64EncodedString(),
        "valid": true,
    ])
}

// 反例：别的密钥的签名；对另一个 nonce 的签名；原始（r‖s）编码而不是 DER。
do {
    let key = P256.Signing.PrivateKey(), other = P256.Signing.PrivateKey()
    let nonce = randomNonce()
    line([
        "name": "signed-by-another-key",
        "public_key": key.publicKey.x963Representation.base64EncodedString(),
        "nonce": nonce.base64EncodedString(),
        "signature": try! other.signature(for: nonce).derRepresentation.base64EncodedString(),
        "valid": false,
    ])
    line([
        "name": "signature-over-another-nonce",
        "public_key": key.publicKey.x963Representation.base64EncodedString(),
        "nonce": nonce.base64EncodedString(),
        "signature": try! key.signature(for: randomNonce()).derRepresentation.base64EncodedString(),
        "valid": false,
    ])
    line([
        "name": "raw-encoding-instead-of-der",
        "public_key": key.publicKey.x963Representation.base64EncodedString(),
        "nonce": nonce.base64EncodedString(),
        "signature": try! key.signature(for: nonce).rawRepresentation.base64EncodedString(),
        "valid": false,
    ])
}
