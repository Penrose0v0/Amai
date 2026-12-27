import AmaiHubClient
import AmaiModels
import AmaiProtocol
import Foundation
import SwiftProtobuf

/// 0.5.0 及之前内置助手的对话，记录在 Hub 上（契约的 `AssistantService`）。助手改由 Amai Agent 执行之后（ADR-0030）
/// 只读取与删除；新的对话在 Agent 那里。只看得到这台设备自己的那些。
public struct HubAssistantArchive: Sendable {
    public let client: HubClient

    public init(client: HubClient) {
        self.client = client
    }

    public func recentSessions(limit: Int = 50) async throws -> [SessionSummary] {
        var request = Amai_V1_ListAssistantSessionsRequest()
        request.limit = Int32(limit)
        let reply: Amai_V1_ListAssistantSessionsResponse = try await call("ListAssistantSessions", request)
        return reply.sessions.compactMap { session in
            UUID(uuidString: session.id).map { SessionSummary(id: $0, title: session.title, updatedAt: session.updateTime.date) }
        }
    }

    public func messages(in session: UUID) async throws -> [DisplayMessage] {
        var request = Amai_V1_GetAssistantTranscriptRequest()
        request.sessionID = session.uuidString
        let reply: Amai_V1_GetAssistantTranscriptResponse = try await call("GetAssistantTranscript", request)
        return reply.messages.compactMap { message in
            guard let id = UUID(uuidString: message.id), let role = DisplayMessage.Role(rawValue: message.role) else { return nil }
            return DisplayMessage(id: id, role: role, text: message.text, sources: message.sources.compactMap(Self.source), createdAt: message.createTime.date)
        }
    }

    /// 删除一段对话；nil 删除这台设备的全部。
    public func deleteSession(_ session: UUID?) async throws {
        var request = Amai_V1_DeleteAssistantSessionRequest()
        request.sessionID = session?.uuidString ?? ""
        let _: Amai_V1_DeleteAssistantSessionResponse = try await call("DeleteAssistantSession", request)
    }

    private func call<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(_ method: String, _ request: Request) async throws -> Reply {
        try await client.unary("amai.v1.AssistantService/" + method, request)
    }

    private static func source(_ s: Amai_V1_AssistantMemorySource) -> MemorySource? {
        guard let category = MemoryCategory(rawValue: s.category) else { return nil }
        return MemorySource(category: category, file: s.file, section: s.hasSection ? s.section : nil, date: s.hasDate ? s.date : nil)
    }
}
