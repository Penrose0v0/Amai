import AmaiCore
import Foundation

/// 本地的 L4 检测（ADR-0015）：哪些内容绝不能发给云端模型。规则式，在内容入库之前同步完成。
///
/// 它只回答这一个问题。L0–L3 的语义分类（这段内容对下游 Agent 开放到什么程度）不在这里做——
/// 那需要理解内容，由记忆生成的模型在整理时给出并回写。
///
/// 判为 L4 的两类依据：
/// - **内容**：与凭据直接相关的行（密码、验证码、助记词、私钥、API key、token、CVV 等字样）。
///   形态固定的密钥本身在这之前已经被 `SecretRedactor` 永久替换掉了；这里拦的是规则认不出具体取值、但整行明显是凭据的情况
///   （"密码：hunter2"）。
/// - **所在的应用**：密码与密钥管理器里的全部内容。
///
/// 这是合理的本地保护，不是零漏检的保证：没有任何字样可依据的敏感内容（例如直接跟在命令行参数后面的密码）认不出来。
/// 关键词也会误伤（代码里的 `passwordField` 一类标识符）——误伤的代价是这一行不进任何模型，用户可以手动放开。
/// 准确率见 `amai-store privacy-eval`（E9）。
public struct RuleCloudProhibitionDetector: CloudProhibitionDetecting {
    public let version = "rules-3"

    /// 用户追加的"内容一律按 L4 处理"的应用（应用标识；以 `.` 结尾的是前缀）。
    public var additionalApps: [String]

    public init(additionalApps: [String] = []) {
        self.additionalApps = additionalApps
    }

    /// 内容只留在本机的应用：密码与密钥管理。各平台共用一张表，与 Hub（`src/hub/internal/textrules/l4.go`）相同，
    /// 用同一份向量核对（`src/proto/conformance/textrules/l4apps.json`）：macOS 是 bundle id，Windows 是可执行文件名或 AUMID。
    static let localOnlyApps = [
        "com.1password.", "com.agilebits.", "com.bitwarden.", "com.lastpass.", "com.dashlane.", "org.keepassxc.",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.apple.systempreferences.Passwords",
        "1Password.exe", "Agilebits.", "Bitwarden.exe", "8bitSolutionsLLC.", "LastPass.", "LastPass for Desktop.exe",
        "Dashlane.exe", "KeePassXC.exe", "KeePass.exe",
    ]

    /// 凭据相关的字样。英文词的边界不用 `\b`：下划线算单词字符，`OPENAI_API_KEY`、`db_password` 里的词会因此漏掉。
    static let credentialPattern: NSRegularExpression = {
        // 模式是常量，写错了应当在开发时就暴露。
        try! NSRegularExpression(
            pattern: #"密码|口令|验证码|校验码|动态码|助记词|私钥|パスワード|暗証番号|認証コード|秘密鍵|(?<![A-Za-z0-9])(?:pass(?:word|wd|phrase|code)|pwd|otp|2fa|one[- ]time (?:code|password)|verification code|security code|recovery (?:code|key|phrase)|seed phrase|private[_ ]key|secret[_ ]key|api[_ -]?key|access[_ -]?token|client[_ -]?secret|cvv|cvc)(?![A-Za-z0-9])"#,
            options: [.caseInsensitive]
        )
    }()

    public func isCloudProhibited(text: String, in context: PrivacyContext) -> Bool {
        if let bundleId = context.bundleId,
           Self.matches(bundleId, Self.localOnlyApps) || Self.matches(bundleId, additionalApps) {
            // 整屏的面上，前台是密码管理器时同样整屏按 L4 处理：应用依据可以用来收紧，这里宁可多挡。
            return true
        }
        return Self.credentialPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// 应用标识不区分大小写；清单里以 `.` 结尾的条目是前缀。
    static func matches(_ bundleId: String, _ list: [String]) -> Bool {
        let id = bundleId.lowercased()
        return list.contains { entry in
            let e = entry.lowercased()
            return e.hasSuffix(".") ? id.hasPrefix(e) : (id == e || id.hasPrefix(e + "."))
        }
    }
}
