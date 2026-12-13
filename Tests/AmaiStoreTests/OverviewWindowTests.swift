import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

// 段内的摘录按窗口组织、按窗口分配（2026-12-13）。数据全部是合成的。

private func capture(_ t: TimeInterval, app: String, title: String, lines: [String]) -> CaptureWrite {
    CaptureWrite(
        id: "c-\(Int(t))", wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, triggerKind: "click", idleSeconds: 2, origin: "test",
        observations: [ObservationWrite(
            id: "\(app.lowercased())-\(Int(t))", scope: "window", displayId: 1,
            context: ContextWrite(
                appName: app, bundleId: "com.example.\(app.lowercased())", windowTitle: title,
                appPrivacy: verdict(.personal), titlePrivacy: verdict(.personal), cloudCheck: "test"
            ),
            isFocused: true,
            blocks: lines.enumerated().map { index, line in
                BlockWrite(text: line, box: OCRBox(x: 0.1, y: 0.04 * Double(index), width: 0.6, height: 0.02), privacy: verdict(.personal), cloudCheck: "test")
            },
            ocrState: "fresh", redactionVersion: 1
        )]
    )
}

/// 聊天窗口停留了大部分时间、每次都有新的短消息；中间 10 秒切到浏览器，读到几行很长的正文。两者并在同一段里。
private func chatWithABriefBrowserVisit() async throws -> AmaiDatabase {
    let store = try AmaiDatabase.inMemory()
    var t = 0.0
    var message = 0
    while t < 120 {
        if t == 60 || t == 65 {
            let lines = (0..<4).map { "浏览器里的长段落第 \(Int(t)) 秒第 \($0) 行：这是一段相当长的说明文字，介绍某个框架的设计动机与取舍" }
            _ = try await store.write(capture(t, app: "Browser", title: "文档", lines: lines))
        } else {
            message += 1
            _ = try await store.write(capture(t, app: "Chat", title: "聊天", lines: ["小林说:第\(message)条 到站了吗", "我说:还没 第\(message)条"]))
        }
        t += 5
    }
    return store
}

private func overview(_ store: AmaiDatabase, budget: OverviewBudget, parameters: OverviewParameters = OverviewParameters()) async throws -> PerceptionOverview {
    try await store.perceptionOverview(from: at(0), to: at(120), budget: budget, as: .owner, parameters: parameters).overview
}

@Suite struct OverviewWindowTests {
    /// 行不够分给每个窗口时，停留久、新内容多的窗口先得——即使另一个窗口的单行得分更高。
    @Test func theMainWindowGetsTheFirstLine() async throws {
        let store = try await chatWithABriefBrowserVisit()
        let result = try await overview(store, budget: .characters(800))
        let segment = try #require(result.segments.first { $0.contextCount > 1 })
        #expect(segment.windows.first?.appName == "Chat")
        #expect(segment.windows.first?.excerpts.isEmpty == false)

        // 只按单行得分（不分窗口）时，浏览器 10 秒里的长行占掉名额。
        var off = OverviewParameters()
        off.excerptPerContext = false
        let baseline = try await overview(store, budget: .characters(800), parameters: off)
        let lines = try #require(baseline.segments.first { $0.contextCount > 1 }).excerpts
        #expect(lines.contains { $0.text.hasPrefix("浏览器里的长段落") })
        let windowed = segment.excerpts
        #expect(windowed.filter { $0.text.hasPrefix("浏览器") }.count <= lines.filter { $0.text.hasPrefix("浏览器") }.count)
    }

    /// 有几个窗口的段按窗口分组写出：每组一行窗口与它自己的标识，下面是这个窗口的摘录。只有一个窗口的段照旧。
    @Test func excerptsAreGroupedByWindowWithTheirOwnIdentifiers() async throws {
        let store = try await chatWithABriefBrowserVisit()
        let result = try await overview(store, budget: .characters(3000))
        let segment = try #require(result.segments.first { $0.contextCount > 1 })
        #expect(Set(segment.windows.compactMap(\.appName)) == ["Chat", "Browser"])
        for window in segment.windows where !window.excerpts.isEmpty {
            #expect(!window.observationIds.isEmpty)
            #expect(window.observationIds.allSatisfy { $0.hasPrefix(window.appName!.lowercased()) })
            #expect(window.excerpts.allSatisfy { $0.observationId.hasPrefix(window.appName!.lowercased()) })
        }
        // 分组只是写法：全部的摘录与标识仍在 `excerpts` 与 `observationIds` 里。
        #expect(segment.windows.flatMap(\.excerpts).count == segment.excerpts.count)
        #expect(Set(segment.windows.flatMap(\.observationIds)) == Set(segment.observationIds))

        let text = result.rendered(timeZone: TimeZone(secondsFromGMT: 0)!)
        // 段头只写窗口数；窗口与时长写在各自的一行里，不重复。
        #expect(text.contains(" 2 个窗口｜"))
        #expect(text.contains("\n  窗口 Chat「聊天」 1m"), "\(text)")
        #expect(text.range(of: #"\n  窗口 Chat「聊天」 1m\d*s? 观测 o:chat-"#, options: .regularExpression) != nil, "\(text)")
        #expect(text.range(of: #"\n  窗口 Browser「文档」 \d+s 观测 o:browser-"#, options: .regularExpression) != nil, "\(text)")
        #expect(!text.contains("Chat「聊天」 1m；"))
        for single in result.segments where single.contextCount == 1 { #expect(single.windows.isEmpty) }
    }

    /// 分组多出的窗口行算在预算里：各种预算下都不超，也不会因为算错而退回没有摘录的样子。
    @Test func groupedOutputStaysWithinBudget() async throws {
        let store = try await chatWithABriefBrowserVisit()
        for budget in [OverviewBudget.characters(800), .characters(1200), .characters(3000), .tokens(400), .tokens(1200)] {
            let result = try await overview(store, budget: budget)
            #expect(budget.cost(of: result.rendered()) <= budget.limit, "\(budget)")
            #expect(!result.segments.flatMap(\.excerpts).isEmpty, "\(budget)")
        }
    }
}
