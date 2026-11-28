import AmaiCore
import Foundation
import Testing
@testable import AmaiStore

/// 时间线用的"这段时间里有哪些截图"（`observationFrames`）。合成数据。
@Suite struct ObservationFramesTests {
    /// 同 `surface`，可以设定是否焦点窗口、用哪个应用。
    static func window(_ t: TimeInterval, id: String, focused: Bool, app: String = "Notes") -> CaptureWrite {
        CaptureWrite(
            id: "c-\(id)", wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, triggerKind: "timer", origin: "test",
            observations: [ObservationWrite(
                id: id, scope: "window", displayId: 1, windowId: focused ? 1 : 2,
                context: ContextWrite(appName: app, bundleId: "com.example.\(app)", windowTitle: nil, appPrivacy: nil, titlePrivacy: nil, cloudCheck: "test"),
                isFocused: focused, blocks: blocks("第一行\n第二行", levels: nil, boxes: true), truncated: false,
                ocrState: "fresh", redactionVersion: 1
            )]
        )
    }

    @Test func framesInTheRangeAreEvenlySampled() async throws {
        try await withImageStore { store, _ in
            for i in 0..<10 { try await store.add(Double(i) * 10, id: "o-\(i)", image: syntheticScreen(variant: i % 2)) }
            // 没有图像的不列。
            _ = try await store.write(surface(15, id: "no-image"))
            let all = try await store.observationFrames(from: at(0), to: at(90), limit: 100, as: .owner)
            #expect(all.map(\.id) == (0..<10).map { "o-\($0)" })
            #expect(all.first?.appName == "Notes")
            let sampled = try await store.observationFrames(from: at(0), to: at(90), limit: 4, as: .owner)
            #expect(sampled.map(\.id) == ["o-0", "o-3", "o-6", "o-9"])
            #expect(try await store.observationFrames(from: at(0), to: at(90), limit: 1, as: .owner).map(\.id) == ["o-5"])
            #expect(try await store.observationFrames(from: at(25), to: at(45), limit: 10, as: .owner).map(\.id) == ["o-3", "o-4"])
        }
    }

    @Test func focusedWindowsArePreferred() async throws {
        try await withImageStore { store, _ in
            try await store.add(0, id: "bg-1", image: syntheticScreen()) { Self.window($0, id: $1, focused: false, app: "Monitor") }
            try await store.add(10, id: "fg", image: syntheticScreen(variant: 1)) { Self.window($0, id: $1, focused: true) }
            try await store.add(20, id: "bg-2", image: syntheticScreen()) { Self.window($0, id: $1, focused: false, app: "Monitor") }
            #expect(try await store.observationFrames(from: at(0), to: at(20), limit: 5, as: .owner).map(\.id) == ["fg"])
            // 没有焦点窗口的画面时取其他的。
            #expect(try await store.observationFrames(from: at(15), to: at(20), limit: 5, as: .owner).map(\.id) == ["bg-2"])
        }
    }

    /// 没有图像授权的云端引擎连有哪些时刻有图也拿不到。
    @Test func principalsWithoutImageAccessGetNothing() async throws {
        try await withImageStore { store, _ in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            try await store.authorizeCloudEngine("cloud", allowsImages: false)
            #expect(try await store.observationFrames(from: at(0), to: at(10), limit: 5, as: .cloudEngine("cloud")).isEmpty)
            #expect(try await store.observationFrames(from: at(0), to: at(10), limit: 5, as: imageEngine).map(\.id) == ["o-1"])
        }
    }
}
