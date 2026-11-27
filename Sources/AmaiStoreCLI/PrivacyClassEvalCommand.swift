import AmaiBridge
import AmaiPrivacy
import AmaiCloud
import AmaiCore
import AmaiPrivacyEval
import Foundation

/// `amai-store privacy-class-eval`：E11，L0–L3 分类器的评测。只用合成数据集（`PrivacyClassDataset`），不读任何数据库。
///
/// - `--classifier rules`：规则基线（对照）。
/// - `--classifier claude --model haiku|sonnet|opus`：经本机 Claude Code（`claude -p --json-schema`）。合成数据会发给 Anthropic。
/// - `--classifier apple`：Apple Foundation Models（本机）。**会占用神经引擎 / GPU，需征得用户同意后再跑。**
/// - 本机 MLX 模型在 `amai-agent privacy-class-eval` 里（amai-store 不链接 MLX）。
enum PrivacyClassEvalCommand {
    struct Arguments {
        var classifier = "rules"
        var model: String?
        var configuration = PrivacyClassifierEvaluation.Configuration()
        var classifierOptions = ChatModelPrivacyClassifier.Options()
        var jsonPath: String?
        var listErrors = false
        /// 每次调用的完整请求与原始输出（JSONL）。
        var dumpPath: String?
        /// 逐条的标准答案与预测（JSONL）。
        var itemsPath: String?
        /// Claude 不用 `--json-schema` 约束输出，只靠提示词（与本机模型相同的条件）。
        var noSchema = false
        var format = PrivacyClassifierEvaluation.Format.refs
        var prompt = PrivacyStandard.version
        var split: String?
        var testGoldPath: String?
    }

    static func run(_ arguments: Arguments) async throws {
        let classifier: any PrivacyClassifying
        switch arguments.classifier {
        case "rules":
            classifier = RuleBaselinePrivacyClassifier()
        case "claude":
            guard let executable = ClaudeCodeLocator.locate(configured: nil) else { fail("找不到 claude") }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("amai-e11-\(UUID().uuidString)", isDirectory: true)
            let client = ClaudeCodeClient(executable: executable, model: arguments.model ?? "haiku", workingDirectory: directory, timeout: 240)
            // AMAI_E11_DUMP：把原始输出与提示写到标准错误，只用于合成数据集的调试（评测命令只接受合成数据）。
            let dump: (@Sendable (String, String) -> Void)? = ProcessInfo.processInfo.environment["AMAI_E11_DUMP"] == nil ? nil : dumpResponse
            let schema = PrivacyClassificationPrompt.outputSchemaJSON(includeReasons: arguments.classifierOptions.includeReasons)
            let model = ClaudeCodeSchemaChatModel(client: client, schemaName: "privacy_levels", schemaJSON: arguments.noSchema || arguments.format != .refs ? nil : schema, onResponse: dump)
            classifier = make(recorded(model, arguments), arguments)
        case "apple":
            let availability = AppleFoundationChatModel.availability()
            guard availability == "available" else { fail("Apple Foundation Models 不可用：\(availability)") }
            classifier = make(recorded(AppleFoundationChatModel(), arguments), arguments)
        case "apple-status":
            print("Apple Foundation Models：\(AppleFoundationChatModel.availability())")
            return
        default:
            fail("--classifier 必须是 rules、claude、apple 或 apple-status（本机 MLX 模型用 amai-agent privacy-class-eval）")
        }
        var configuration = arguments.configuration
        try PrivacyClassifierEvaluation.applySplit(arguments.split, testGoldPath: arguments.testGoldPath, to: &configuration)
        let report = try await PrivacyClassifierEvaluation.run(classifier: classifier, configuration: configuration)
        print(PrivacyClassifierEvaluation.render(report))
        if arguments.listErrors { print(PrivacyClassifierEvaluation.renderErrors(report)) }
        if let path = arguments.itemsPath {
            try PrivacyClassifierEvaluation.itemsJSONL(report).write(to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
        if let path = arguments.jsonPath {
            try PrivacyClassifierEvaluation.json(report).write(to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
    }
}

private func make(_ model: any ChatModel, _ arguments: PrivacyClassEvalCommand.Arguments) -> any PrivacyClassifying {
    PrivacyClassifierEvaluation.makeClassifier(
        model: model, format: arguments.format, prompt: arguments.prompt,
        includeReasons: arguments.classifierOptions.includeReasons, maxCharacters: arguments.classifierOptions.maxCharactersPerBlock
    )
}

/// `--dump` 时包一层记录。
private func recorded(_ model: any ChatModel, _ arguments: PrivacyClassEvalCommand.Arguments) -> any ChatModel {
    guard let path = arguments.dumpPath else { return model }
    do { return RecordingChatModel(model, sink: try .init(url: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))) } catch {
        fail("--dump 打不开：\(type(of: error))")
    }
}

/// 合成数据集调试用：原始提示与输出写到标准错误。
@Sendable private func dumpResponse(_ prompt: String, _ output: String) {
    FileHandle.standardError.write(Data("--- prompt\n\(prompt)\n--- output\n\(output)\n".utf8))
}
