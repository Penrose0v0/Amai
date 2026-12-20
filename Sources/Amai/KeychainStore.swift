import Foundation
import Security

/// 本机钥匙串（通用密码）里旧版留下的 API Key 与 ChatGPT 令牌（ADR-0004 / ADR-0005）。
/// 现在由 Hub 保管这些机密；App 只在接管时读出一次交给 Hub（`AppModel.importKeychainSecretsIntoHost`），不再写入。
struct KeychainStore: Sendable {
    let servicePrefix: String

    /// 条目名：两家 API Key 按提供商的 rawValue，ChatGPT 的令牌记录与本机 ID 各一项。
    static let itemNames = ["anthropic", "openai", "chatgpt.credential", "chatgpt.host-id"]

    func data(_ name: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(servicePrefix).\(name)",
            kSecAttrAccount as String: name.hasPrefix("chatgpt") ? "credential" : "api-key",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }
}
