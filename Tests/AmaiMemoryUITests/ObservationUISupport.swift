import AmaiCore
import AmaiModels
import AmaiPreviewStore
import AppKit
import Foundation
import os
import SwiftUI
import Testing
@testable import AmaiMemoryUI

/// 感知数据界面测试用的合成数据。全部是编出来的内容，不读取任何真实数据。
///
/// 数据放在 `PreviewData`（内存里的界面接口实现，与隔离预览共用）里，界面的环境由 `PreviewFixture` 接上；不打开任何数据库。
enum ObservationUIFixture {
    /// 固定的"现在"：2026-11-27T15:00:00Z。时间范围（今天、昨天、最近 7 天）都相对它计算。
    // 必须早于真实的"现在"：删除的结束时间会被夹到当前时刻（墓碑不覆盖未来），夹具里的数据若在未来就删不到了。
    static let now = Date(timeIntervalSince1970: 1_792_335_600)

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// 相对"现在"的时刻，单位秒；负数是过去。
    static func time(_ offset: TimeInterval) -> Date { now.addingTimeInterval(offset) }

    static func capture(
        _ offset: TimeInterval, id: String, app: String, bundle: String, title: String? = nil,
        lines: [(String, PrivacyLevel?)] = [], scope: String = "display", appLevel: PrivacyLevel? = .personal,
        titleLevel: PrivacyLevel? = .personal, redactionCount: Int = 0, truncated: Bool = false, ocrState: String? = nil
    ) -> CaptureWrite {
        let auto = PrivacyBasis.auto(version: "rules-test")
        let blocks = lines.enumerated().map { index, line in
            // 没有等级的块是"刚入库、还没有被分类"的常态：不带任何分类记录。
            BlockWrite(
                text: line.0, box: OCRBox(x: 0.05, y: 0.05 + Double(index) * 0.02, width: 0.6, height: 0.018),
                confidence: 0.9, privacy: line.1.map { PrivacyVerdict(level: $0, basis: modelBasis) }, cloudCheck: "test"
            )
        }
        let observation = ObservationWrite(
            id: id, scope: scope, displayId: 1,
            context: ContextWrite(
                appName: app, bundleId: bundle, windowTitle: title,
                appPrivacy: PrivacyVerdict(level: appLevel, basis: auto),
                titlePrivacy: PrivacyVerdict(level: titleLevel, basis: auto), cloudCheck: "test"
            ),
            isFocused: true, blocks: blocks.isEmpty ? nil : blocks, redactionCount: redactionCount, truncated: truncated,
            ocrState: ocrState ?? (blocks.isEmpty ? "empty" : "fresh"), redactionVersion: 1
        )
        return CaptureWrite(
            id: "capture-\(id)", wallTime: time(offset), monoTime: UInt64(max(0, 1_000_000 + offset)),
            triggerKind: "timer", origin: "batch", observations: [observation]
        )
    }

    /// 有等级的块都由"记忆生成的模型"分类（`auto:llm:<模型>`）。
    static let modelBasis = PrivacyBasis.auto(version: "llm:test-model")

    static let xcodeLines: [(String, PrivacyLevel?)] = [
        ("func captureFrame() 实现截图", .personal),
        ("let retentionDays = 30", .sensitive),
        ("// TODO 酒店预订 确认", nil),
    ]

    /// 标准场景：
    /// - 今天 14:00 / 14:01 / 14:02，Xcode「AmaiDatabase.swift — Amai」，同样的三行（合并成一条，3 次）；
    /// - 今天 14:30，Xcode 的另一个窗口标题，里面有与上面相同的一行（另一个上下文）；
    /// - 今天 13:00，Safari，日文；今天 14:50，只有应用切换（没有文字）；
    /// - 昨天 10:00，Notes，英文；5 天前，Mail；10 天前，Terminal。
    static func seeded() async throws -> PreviewFixture {
        PreviewFixture(try seededData())
    }

    /// 标准场景的数据本身，供在它之上继续写入的场景使用。
    static func seededData() throws -> PreviewData {
        var data = PreviewData()
        let captures = [
            capture(-3600, id: "xcode-1", app: "Xcode", bundle: "com.apple.dt.Xcode", title: "AmaiDatabase.swift — Amai", lines: xcodeLines),
            capture(-3540, id: "xcode-2", app: "Xcode", bundle: "com.apple.dt.Xcode", title: "AmaiDatabase.swift — Amai", lines: xcodeLines),
            capture(-3480, id: "xcode-3", app: "Xcode", bundle: "com.apple.dt.Xcode", title: "AmaiDatabase.swift — Amai", lines: xcodeLines),
            capture(-1800, id: "xcode-other", app: "Xcode", bundle: "com.apple.dt.Xcode", title: "Package.swift — Amai",
                    lines: [("func captureFrame() 实现截图", .personal)]),
            capture(-7200, id: "safari-1", app: "Safari", bundle: "com.apple.Safari", title: "東京の天気 - Safari",
                    lines: [("明日の東京は晴れ", .shareable), ("最高気温 18 度", .shareable)]),
            capture(-600, id: "finder-app", app: "Finder", bundle: "com.apple.finder", scope: "app", ocrState: "skipped:app"),
            capture(-29 * 3600, id: "notes-1", app: "Notes", bundle: "com.apple.Notes", title: "Meeting notes",
                    lines: [("quarterly planning review", .personal), ("budget draft v2", .sensitive)]),
            capture(-5 * 86_400, id: "mail-1", app: "Mail", bundle: "com.apple.mail", title: "收件箱",
                    lines: [("工资单 已发放", .restricted)]),
            capture(-10 * 86_400, id: "terminal-1", app: "Terminal", bundle: "com.apple.Terminal", title: "zsh",
                    lines: [("swift build 完成", .personal)]),
        ]
        for capture in captures { _ = try data.write(capture) }
        return data
    }

    /// 今天之内、每分钟一条、内容各不相同的 `count` 条感知数据。供分页与计数使用。
    static func sequence(_ count: Int, into store: PreviewFixture, spacing: TimeInterval = 60) async throws {
        try await store.write { data in
            for index in 1...count {
                _ = try data.write(capture(
                    -Double(index) * spacing, id: "seq-\(index)", app: "Editor", bundle: "test.editor", title: "notes.txt",
                    lines: [("sequence line number\(index)", .personal)]
                ))
            }
        }
    }

    static func environment(_ store: PreviewFixture) -> ObservationBrowserEnvironment {
        var env = store.observationBrowserEnvironment()
        // 与界面接口的真实实现相同：派生内容的删除预览由 App 另外接上，测试需要时自己设置。
        env.derivedImpact = nil
        env.now = { now }
        return env
    }

    @MainActor
    static func model(_ store: PreviewFixture, pageSize: Int = 30) -> ObservationBrowserModel {
        ObservationBrowserModel(env: environment(store), pageSize: pageSize, calendar: calendar)
    }

    /// 假的应用配置：保留期限与"是否把图像发给云端引擎"。记下每次保存的值；`failing` 为真时保存失败。
    final class RetentionStore: Sendable {
        struct Unwritable: Error {}

        private struct State {
            var value: Int?
            var saves: [Int?] = []
            var engineImages = false
            var engineImageSaves: [Bool] = []
            var failing = false
        }

        private let state: OSAllocatedUnfairLock<State>

        init(_ value: Int? = nil) {
            state = OSAllocatedUnfairLock(initialState: State(value: value))
        }

        var value: Int? { state.withLock { $0.value } }
        var saves: [Int?] { state.withLock { $0.saves } }
        var engineImages: Bool { state.withLock { $0.engineImages } }
        var engineImageSaves: [Bool] { state.withLock { $0.engineImageSaves } }
        func setFailing(_ failing: Bool) { state.withLock { $0.failing = failing } }

        func load() -> Int? { value }

        func save(_ days: Int?) throws {
            try state.withLock { state in
                if state.failing { throw Unwritable() }
                state.value = days
                state.saves.append(days)
            }
        }

        func saveEngineImages(_ allowed: Bool) throws {
            try state.withLock { state in
                if state.failing { throw Unwritable() }
                state.engineImages = allowed
                state.engineImageSaves.append(allowed)
            }
        }
    }

    static func settingsEnvironment(
        _ store: PreviewFixture, retention: RetentionStore = RetentionStore(), engine: MemoryEngineKind? = nil
    ) -> PrivacySettingsEnvironment {
        var env = store.privacySettingsEnvironment(
            loadTextRetentionDays: { retention.load() }, saveTextRetentionDays: { try retention.save($0) },
            memoryEngine: { engine },
            loadCloudEngineImages: { retention.engineImages }, saveCloudEngineImages: { try retention.saveEngineImages($0) }
        )
        env.imageRetention = { .days(30) }
        return env
    }

    /// 主数据库不可用时的设置环境。
    static func unavailableSettings(_ reason: ObservationStoreUnavailable, retention: RetentionStore = RetentionStore()) -> PrivacySettingsEnvironment {
        .unavailable(
            reason, loadTextRetentionDays: { retention.load() }, saveTextRetentionDays: { try retention.save($0) },
            loadCloudEngineImages: { retention.engineImages }, saveCloudEngineImages: { try retention.saveEngineImages($0) }
        )
    }
}

/// 线程安全的计数与开关，供注入的闭包使用。
final class ObservationUIProbe: Sendable {
    private let state = OSAllocatedUnfairLock<(calls: [ClosedRange<Date>], failing: Bool)>(initialState: ([], false))

    var calls: [ClosedRange<Date>] { state.withLock { $0.calls } }
    var failing: Bool { state.withLock { $0.failing } }
    func record(_ from: Date, _ to: Date) { state.withLock { $0.calls.append(from...to) } }
    func setFailing(_ failing: Bool) { state.withLock { $0.failing = failing } }
}

struct ObservationUITestFailure: Error {}

// MARK: - 渲染检查

/// 离屏渲染一个视图，并从它的辅助功能树里读出界面上的文字。
///
/// 现有的记忆窗口测试只检查"能排版、不崩溃"（离屏抓图画不出 SwiftUI 的文字）。辅助功能树里有每个文字、按钮、
/// 标签实际显示的字符串，所以这里可以进一步检查关键文案确实出现在界面上。
/// 它检查不了的：字号、颜色、截断、遮挡、对齐——这些仍然需要在真机界面上看。
@MainActor
enum ObservationUIRender {
    static func texts(of view: some View, size: CGSize = CGSize(width: 1000, height: 700), locale: String = "zh-Hans") -> Set<String> {
        // SwiftUI 只在有辅助功能客户端时才建这棵树。
        _ = NSApplication.shared
        (NSApp as AnyObject).accessibilitySetValue?(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        let host = NSHostingView(
            rootView: view.environment(\.locale, Locale(identifier: locale)).frame(width: size.width, height: size.height)
        )
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // 列表的行由 AppKit 在下一轮事件循环里创建。
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width > 0)
        var texts = Set<String>()
        var visited = Set<ObjectIdentifier>()
        collect(host, into: &texts, visited: &visited, depth: 0)
        window.contentView = nil
        return texts
    }

    private static func collect(_ element: Any, into texts: inout Set<String>, visited: inout Set<ObjectIdentifier>, depth: Int) {
        let object = element as AnyObject
        guard depth < 120, visited.insert(ObjectIdentifier(object)).inserted else { return }
        for name in ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"] {
            let selector = NSSelectorFromString(name)
            if object.responds(to: selector), let text = object.perform(selector)?.takeUnretainedValue() as? String, !text.isEmpty {
                texts.insert(text)
            }
        }
        for name in ["accessibilityChildren", "accessibilityRows"] {
            let selector = NSSelectorFromString(name)
            if object.responds(to: selector), let children = object.perform(selector)?.takeUnretainedValue() as? [Any] {
                for child in children { collect(child, into: &texts, visited: &visited, depth: depth + 1) }
            }
        }
        if let view = element as? NSView {
            for subview in view.subviews { collect(subview, into: &texts, visited: &visited, depth: depth + 1) }
        }
    }
}

extension Set where Element == String {
    /// 界面上是否有一段文字包含 `fragment`。
    func shows(_ fragment: String) -> Bool {
        contains { $0.contains(fragment) }
    }
}
