import AmaiAgent
import AmaiAgentMCP
import AmaiCore
import AmaiInference
import Foundation

/// 被测的是哪一条管线（docs/benchmark.md「新旧管线对照」）。
///
/// - `legacy`：现有管线。采集 → 原始缓冲 → `ExtractionPipeline`（OCR + 本地视觉模型切分）→ Markdown 记忆 → `Consolidator`。
/// - `new`：重构后的管线。采集 → 原始缓冲 → `LegacySpoolFeeder`（OCR）→ `ObservationBridge`（脱敏、L4 检测、去重）
///   → 主数据库 → `MemoryGenerationTask`（记忆生成 Agent）→ `MemoryExporter` 导出的 Markdown。
///
/// 两条管线用同一批合成场景、同一套评分，指标 id 相同的才是同一个口径：`amai-bench compare` 按 id 对齐两次运行，
/// 并排给出两边的数字。只在一边有意义的指标（例如旧管线的类别路由、新管线的 Agent 运行指标）只在那一边出现。
public enum BenchmarkPipeline: String, Sendable, CaseIterable {
    case legacy
    case new
}

/// 新管线的记忆生成引擎（`AgentExecutor`）。
///
/// - `claudeCode`：用户本机安装并登录的 Claude Code（`claude -p`，经这次运行的内部 MCP 入口）。内容会发给 Anthropic：
///   Benchmark 只在自己生成的合成数据上使用它。
/// - `mlx`：进程内的本机 MLX 模型 + 原生循环（`NativeLoopExecutor`）。会占满 GPU，运行前要征得用户同意。
public enum GenerationEngine: Sendable, Equatable, Codable {
    case claudeCode(model: String)
    case mlx(tag: String)

    public var label: String {
        switch self {
        case .claudeCode(let model): "claude-code:\(model)"
        case .mlx(let tag): "mlx:\(tag)"
        }
    }

    public var sendsDataOffDevice: Bool {
        if case .claudeCode = self { return true }
        return false
    }

    /// 生成一个执行器。Claude Code 需要转接进程：`relay` 是 `[可执行文件, "mcp-relay"]`（amai-bench 自己提供这个子命令）。
    public func makeExecutor(relay: [String]) throws -> any AgentExecutor {
        switch self {
        case .claudeCode(let model):
            guard let claude = ClaudeLocator.locate() else { throw EngineError.claudeNotFound }
            return ClaudeCodeExecutor(executable: claude, model: model, relay: relay)
        case .mlx(let tag):
            guard LocalInferenceBackend.isInstalled(tag: tag) else { throw EngineError.modelNotInstalled(tag) }
            return NativeLoopExecutor(model: MLXChatModel(modelTag: tag, priority: .background))
        }
    }

    /// 运行结束后释放本机模型（Claude Code 没有要释放的）。
    public func unload() async {
        if case .mlx(let tag) = self {
            await MLXModelProvider(modelTag: tag).unload(reason: "benchmark generation finished")
        }
    }

    public enum EngineError: Error, CustomStringConvertible {
        case claudeNotFound
        case modelNotInstalled(String)

        public var description: String {
            switch self {
            case .claudeNotFound: "找不到 claude（Claude Code CLI）"
            case .modelNotInstalled(let tag): "本机没有模型 \(tag)"
            }
        }
    }
}

/// 与 `amai-agent` 相同的查找顺序：常见安装位置，然后是用户目录里的安装（含 nvm）。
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

/// amai-bench 的 `mcp-relay` 子命令：Claude Code 以 stdio 启动它，它连到这次运行的内部 MCP 入口。
public enum BenchmarkRelay {
    public static func run(socketPath: String, token: String) -> Int32 {
        InternalMCPRelay.run(socketPath: socketPath, token: token)
    }
}
