import AmaiCore
import Foundation

/// 评测诊断用：把每次调用的完整请求（system、用户消息、输出上限）与模型的原始输出逐行写进 JSONL。
/// 只用于合成数据集（E11 的评测命令不读任何真实数据）；不改变请求与输出。
public struct RecordingChatModel: ChatModel {
    public let base: any ChatModel
    let sink: Sink

    public final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private let handle: FileHandle

        public init(url: URL) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try FileHandle(forWritingTo: url)
        }

        func write(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
            lock.withLock {
                handle.write(data)
                handle.write(Data("\n".utf8))
            }
        }
    }

    public init(_ base: any ChatModel, sink: Sink) {
        self.base = base
        self.sink = sink
    }

    public var identifier: String { base.identifier }
    public var sendsDataOffDevice: Bool { base.sendsDataOffDevice }
    public var supportsImages: Bool { base.supportsImages }
    public var supportsTools: Bool { base.supportsTools }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, Error> {
        let base = base, sink = sink
        return AsyncThrowingStream { continuation in
            let task = Task {
                var output = ""
                var record: [String: Any] = [
                    "system": request.system,
                    "user": request.messages.last { $0.role == .user }?.text ?? "",
                    "max_tokens": request.maxTokens,
                ]
                do {
                    for try await event in base.stream(request) {
                        if case .text(let delta) = event { output += delta }
                        if case .finished(let usage) = event {
                            record["input_tokens"] = usage.inputTokens
                            record["output_tokens"] = usage.outputTokens
                        }
                        continuation.yield(event)
                    }
                    record["output"] = output
                    sink.write(record)
                    continuation.finish()
                } catch {
                    record["output"] = output
                    record["error"] = String(describing: type(of: error))
                    sink.write(record)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
