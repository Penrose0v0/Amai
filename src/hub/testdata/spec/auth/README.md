# 设备登录签名的跨语言向量

设备认证（`src/proto/amai/v1/session.proto`、`docs/host-client-architecture.md` §6.2）：每台设备一把 P-256 密钥；配对时登记公钥（X9.63 未压缩格式，65 字节）；登录时对 Host 发的 32 字节一次性 nonce 做 ECDSA / SHA-256 签名（DER 编码），Host 校验后签发短期令牌。

`p256-login.jsonl` 每行一个样例：

```json
{"name": "...", "public_key": "<base64，X9.63>", "nonce": "<base64，32 字节>", "signature": "<base64>", "valid": true}
```

- `valid: true`：由 **Swift CryptoKit**（`P256.Signing.PrivateKey().signature(for: nonce).derRepresentation`）生成，Host 必须接受。
- `valid: false`：别的密钥的签名、对另一个 nonce 的签名、原始（r‖s）编码而不是 DER，Host 必须拒绝。

生成方法见 `gen/main.swift`（只用系统框架）。ECDSA 的签名带随机数，重新生成会得到不同的字节；文件是某一次运行的固定样例，公钥就在样例里，不保存私钥。

Go Host 的测试（`src/hub/internal/auth` 的 `TestSwiftVectors_…`）让每个样例走完整的"配对 → 取挑战 → 登录"路径：公钥经存储层持久化后再读回，Host 发出的挑战正好是样例里的 nonce。
