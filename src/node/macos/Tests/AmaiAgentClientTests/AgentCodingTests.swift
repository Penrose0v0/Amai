@testable import AmaiAgentClient
import Foundation
import Testing

@Suite("Agent 接口的消息")
struct AgentCodingTests {
    private func decode(_ json: String) throws -> AgentStreamMessage { try AgentJSON.decode(AgentStreamMessage.self, Data(json.utf8)) }

    @Test("连上时带着正在执行的各轮；不认识的事件不影响其他的")
    func hello() throws {
        guard case .hello(let hello) = try decode("""
        {"type":"hello","version":"0.2.0","machine":"Air","running":{"s1":[
          {"type":"started","session":"s1","text":"找一下"},
          {"type":"tool","session":"s1","tool":{"id":"a","name":"mcp__amai__search_memory","status":"pending"}},
          {"type":"tool_update","session":"s1","tool":{"id":"a","input":{"query":"猫","limit":5,"deep":true,"tags":["x",{"y":1.5}],"none":null}}},
          {"type":"tool_update","session":"s1","tool":{"id":"a","status":"in_progress"}},
          {"type":"something_new","session":"s1","payload":{}},
          {"type":"text","session":"s1","text":"好的"},
          {"type":"approval","session":"s1","approval":{"id":"q","title":"rm x","detail":"command: rm x","kind":"execute","grant":"running exactly: rm x","expires":"2026-12-27T10:00:00.123456789+09:00"}}
        ]}}
        """) else { Issue.record("not a hello"); return }
        #expect(hello.machine == "Air")
        let turn = AgentTurn(try #require(hello.running["s1"]))
        #expect(turn.prompt == "找一下" && turn.text == "好的" && turn.isRunning)
        #expect(turn.tools == [AgentTool(id: "a", name: "mcp__amai__search_memory", status: .running,
                                         input: ["query": "猫", "limit": "5", "deep": "true", "tags": "[x, {y: 1.5}]", "none": "null"])])
        let approval = try #require(turn.approvals.first)
        #expect(approval.title == "rm x" && approval.grant == "running exactly: rm x")
        #expect(approval.expires == ISO8601DateFormatter().date(from: "2026-12-27T01:00:00Z"))
    }

    @Test("回答过的询问消失；结束时带着回答、出处与错误")
    func done() throws {
        var turn = AgentTurn(prompt: "p")
        for json in [
            #"{"type":"approval","session":"s","approval":{"id":"1","title":"a","expires":"2026-12-27T10:00:00Z"}}"#,
            #"{"type":"approval","session":"s","approval":{"id":"2","title":"b","expires":"2026-12-27T10:00:00Z"}}"#,
            #"{"type":"approval","session":"s","approval":{"id":"1","title":"a","expires":"2026-12-27T10:00:00Z","answer":"deny"}}"#,
            #"{"type":"denied","session":"s","text":"a"}"#,
            #"{"type":"tool","session":"s","tool":{"id":"t","title":"ls","kind":"execute","status":"in_progress"}}"#,
        ] {
            guard case .event(let event) = try decode(json) else { Issue.record("not an event"); return }
            turn.apply(event.kind)
        }
        #expect(turn.approvals.map(\.id) == ["2"] && turn.denied == ["a"])
        guard case .event(let end) = try decode("""
        {"type":"done","session":"s","error":{"code":"canceled","message":"stopped"},"message":{"seq":2,"role":"assistant","backend":"claude","text":"部分",
          "status":"interrupted","sources":[{"category":"daily","date":"2026-12-20"}],"created_at":"2026-12-27T10:00:00+09:00"}}
        """) else { Issue.record("not an event"); return }
        turn.apply(end.kind)
        #expect(!turn.isRunning && turn.approvals.isEmpty && turn.problem?.code == "canceled")
        #expect(turn.message?.text == "部分" && turn.message?.status == "interrupted")
        #expect(turn.message?.sources == [AgentMemorySource(category: "daily", section: nil, date: "2026-12-20")])
        #expect(turn.tools.first?.status == .failed)
    }

    @Test("发出的请求只带用到的字段")
    func requests() throws {
        func text(_ request: AgentRequest) throws -> [String: AnyHashable] {
            try #require(JSONSerialization.jsonObject(with: AgentJSON.encode(request)) as? [String: AnyHashable])
        }
        #expect(try text(.prompt(session: "s", text: "hi")) == ["session": "s", "prompt": "hi"])
        #expect(try text(.prompt(session: "s", text: "hi", retry: true, context: "c", images: [AgentImage(mime: "image/jpeg", data: Data([1, 2, 3]))]))
            == ["session": "s", "prompt": "hi", "retry": true, "context": "c", "images": [["mime": "image/jpeg", "data": "AQID"]]])
        #expect(try text(.cancel(session: "s")) == ["session": "s", "cancel": true])
        #expect(try text(.answer(approval: "q", .session)) == ["approval": "q", "answer": "session"])
        let change = AgentSettingsChange(defaultBackend: "codex", models: ["claude": ""], amai: .init(enabled: true, url: "https://h:1/mcp", token: "t"))
        let sent = try #require(JSONSerialization.jsonObject(with: AgentJSON.encode(change)) as? [String: AnyHashable])
        let amai: [String: AnyHashable] = ["enabled": true, "url": "https://h:1/mcp", "token": "t"]
        #expect(sent == ["default_backend": "codex", "models": ["claude": ""], "amai": amai])
    }
}
