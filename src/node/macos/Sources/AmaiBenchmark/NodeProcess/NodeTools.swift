import AmaiCore
import AmaiPerception
import Foundation

/// 不经过采集，单独使用 Node 的封装、脱敏规则与识别器：按构造入库的批次，以及误脱敏与渲染样本的评测。
///
/// 第一次用到时才启动进程。一次只处理一个调用。
final class NodeTools: @unchecked Sendable {
    private let program: NodeProgram
    private var node: NodeProcess?

    init(_ program: NodeProgram) { self.program = program }

    func seal(_ batch: CaptureBatch) async throws -> SUTSealedBatch {
        guard let batch = NodeProtocol.Batch(batch) else { throw SUTError.unsupported("交给 Node 封装的批次里有画面、待补识别的窗口等按构造生成时不会有的内容") }
        let (message, body) = try await perform("seal", NodeProtocol.Seal(batch: batch))
        guard case .sealed(let sealed) = message else { throw NodeProcess.unexpected }
        return try SUTSealedBatch(sealed, body)
    }

    /// 规则的版本，与逐条脱敏之后的文字。
    func redact(_ texts: [String]) async throws -> (version: Int, texts: [String]) {
        guard case .redacted(let version, let redacted) = try await perform("redact", NodeProtocol.Redact(texts: texts)).message, redacted.count == texts.count else {
            throw NodeProcess.unexpected
        }
        return (version, redacted)
    }

    /// 识别出的文字，与解码连同识别的真实耗时。
    func recognize(jpeg: Data) async throws -> (text: String, milliseconds: Double) {
        guard case .recognized(let lines, let milliseconds) = try await perform("recognize", NodeProtocol.Nothing(), body: jpeg).message else { throw NodeProcess.unexpected }
        return (OCRResult(lines: lines.map(\.line)).text, milliseconds)
    }

    func close() async {
        await node?.close()
        node = nil
    }

    private func perform(_ command: String, _ payload: some Encodable, body: Data = Data()) async throws -> NodeProcess.Reply {
        let node = if let node { node } else { try await NodeProcess.launch(program) }
        self.node = node
        return try await node.perform(command, payload, body: body)
    }
}

/// 被评价的 Node 的脱敏规则。
final class RedactionRules: @unchecked Sendable {
    private let local = RuleTextRedactor()
    private let tools: NodeTools?
    private var failure: (any Error)?
    private(set) var version: Int

    init(_ node: NodeProgram?) {
        tools = node.map(NodeTools.init)
        version = local.version
    }

    /// 规则会不会改动这段文字。Node 没有答复之后一律当作没有改动，由 `close` 说明原因。
    func changes(_ text: String) async -> Bool {
        guard let tools else { return ((try? local.redact(text))?.count ?? 0) > 0 }
        guard failure == nil else { return false }
        do {
            let (version, redacted) = try await tools.redact([text])
            self.version = version
            return redacted[0] != text
        } catch {
            failure = error
            return false
        }
    }

    /// 返回途中的失败；有失败时之前的答复不能当作结果。
    func close() async -> (any Error)? {
        await tools?.close()
        return failure
    }
}

/// 被评价的 Node 的文字识别器。
final class SampleRecognizer: Sendable {
    private let local = VisionTextRecognizer()
    private let tools: NodeTools?

    init(_ node: NodeProgram?) { tools = node.map(NodeTools.init) }

    /// 识别失败当作没有认出任何文字；只有另一个进程里的 Node 没有答复时抛错。
    func recognize(jpeg: Data) async throws -> (text: String, milliseconds: Double) {
        if let tools { return try await tools.recognize(jpeg: jpeg) }
        let started = DispatchTime.now().uptimeNanoseconds
        let text = (try? await local.recognize(jpeg: jpeg).text) ?? ""
        return (text, Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
    }

    func close() async { await tools?.close() }
}
