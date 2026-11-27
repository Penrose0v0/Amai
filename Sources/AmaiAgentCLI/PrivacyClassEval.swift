import AmaiBridge
import AmaiPrivacy
import AmaiCore
import AmaiInference
import AmaiPrivacyEval
import Foundation

/// `amai-agent privacy-class-eval --model <MLX 模型标签> [--text-model] [其余参数同 amai-store privacy-class-eval]`：
/// E11 的本机 MLX 配置。只用合成数据集，结果只有数量。**会占满本机 GPU，运行前须征得用户同意**（见 E11 README 的实验矩阵）。
///
/// - 缺省用 `MLXChatModel`（App 的加载路径，视觉语言模型工厂；Gemma 系列）。
/// - `--text-model`：用 `MLXTextChatModel`（纯文本模型工厂；Qwen2.5-Instruct 等）。
/// 放在 amai-agent 而不是 amai-store：amai-store 不链接 MLX。
@MainActor
func privacyClassEval(_ arguments: [String]) async {
    guard let tag = value("--model", in: arguments) else { fail("--model <MLX 模型标签> 是必需的") }
    guard LocalInferenceBackend.isInstalled(tag: tag) else { fail("本机没有模型 \(tag)") }
    var model: any ChatModel = arguments.contains("--text-model")
        ? MLXTextChatModel(modelTag: tag)
        : MLXChatModel(modelTag: tag, priority: .background)
    // --dump <文件>：每次调用的完整请求与原始输出（JSONL）。只有合成数据。
    if let path = value("--dump", in: arguments) {
        do { model = RecordingChatModel(model, sink: try .init(url: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))) } catch {
            fail("--dump 打不开：\(type(of: error))")
        }
    }
    var configuration = PrivacyClassifierEvaluation.Configuration()
    if let n = value("--windows-per-batch", in: arguments).flatMap(Int.init) { configuration.worker.windowsPerBatch = n }
    if let n = value("--blocks-per-batch", in: arguments).flatMap(Int.init) { configuration.worker.blocksPerBatch = n }
    if let n = value("--context-blocks", in: arguments).flatMap(Int.init) { configuration.worker.contextBlocksPerWindow = n }
    if let n = value("--max-attempts", in: arguments).flatMap(Int.init) { configuration.worker.maxAttempts = n }
    if let n = value("--windows", in: arguments).flatMap(Int.init) { configuration.windowLimit = n }
    do {
        try PrivacyClassifierEvaluation.applySplit(value("--split", in: arguments), testGoldPath: value("--test-gold", in: arguments), to: &configuration)
    } catch {
        fail("--test-gold 读不了：\(type(of: error))")
    }
    // --format refs|ordered|hier（缺省 refs）、--prompt p3|p4（只影响 refs；缺省 p4）。
    let format = value("--format", in: arguments).flatMap(PrivacyClassifierEvaluation.Format.init(rawValue:)) ?? .refs
    let classifier = PrivacyClassifierEvaluation.makeClassifier(
        model: model, format: format, prompt: value("--prompt", in: arguments) ?? PrivacyStandard.version,
        includeReasons: !arguments.contains("--no-reasons"), maxCharacters: value("--max-chars", in: arguments).flatMap(Int.init)
    )
    do {
        let report = try await PrivacyClassifierEvaluation.run(
            classifier: classifier, configuration: configuration
        )
        print(PrivacyClassifierEvaluation.render(report))
        if arguments.contains("--list-errors") { print(PrivacyClassifierEvaluation.renderErrors(report)) }
        if let path = value("--items", in: arguments) {
            try PrivacyClassifierEvaluation.itemsJSONL(report).write(to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
        if let path = value("--json", in: arguments) {
            try PrivacyClassifierEvaluation.json(report).write(to: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
    } catch {
        fail("评测失败：\(type(of: error))")
    }
}
