import Foundation

/// 记忆生成的引擎。Hub 构造执行器；评测只把名字（`label`）交给被测系统。
///
/// `claudeCode`：用户本机安装并登录的 Claude Code（`claude -p`）。内容会发给 Anthropic：Benchmark 只在自己生成的合成数据上使用它。
public enum GenerationEngine: Sendable, Equatable, Codable {
    case claudeCode(model: String)

    public var label: String {
        switch self {
        case .claudeCode(let model): "claude-code:\(model)"
        }
    }

    public var sendsDataOffDevice: Bool { true }

    public enum EngineError: Error, CustomStringConvertible {
        case claudeNotFound

        public var description: String {
            switch self {
            case .claudeNotFound: "找不到 claude（Claude Code CLI）"
            }
        }
    }
}

/// 本机的 Claude Code：常见安装位置，然后是用户目录里的安装（含 nvm）。问答的 Judge 用它。
enum ClaudeLocator {
    static func locate() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var candidates = ["/usr/local/bin/claude", "/opt/homebrew/bin/claude"].map(URL.init(fileURLWithPath:))
        candidates += [home.appendingPathComponent(".local/bin/claude"), home.appendingPathComponent(".claude/local/claude")]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) { return found }
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: nvm.path)) ?? []
        return versions.sorted().reversed().map { nvm.appendingPathComponent("\($0)/bin/claude") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
