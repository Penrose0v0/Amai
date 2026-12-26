import AmaiCore
import AmaiPerception
import CoreGraphics
import Foundation

// 与 `amai-node-probe bench-node` 之间的消息（docs/benchmark.md §7.13）。另一边是 src/node/probe/src/bench/protocol.rs，
// 帧的格式与命令、请求的次序也写在那里。

enum NodeProtocol {
    /// 与 Rust 一侧的 `VERSION` 一起改。
    static let version = 1

    /// 命令与回答的编码：在头里加上 `type`。
    struct Tagged<Payload: Encodable>: Encodable {
        var type: String
        var payload: Payload

        enum CodingKeys: CodingKey { case type }

        func encode(to encoder: any Encoder) throws {
            try payload.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(type, forKey: .type)
        }
    }

    struct Nothing: Encodable {
        enum CodingKeys: CodingKey {}
        func encode(to encoder: any Encoder) throws { _ = encoder.container(keyedBy: CodingKeys.self) }
    }

    struct Point: Codable, Equatable {
        var x, y: Double
    }

    struct Rect: Codable, Equatable {
        var x, y, width, height: Double

        init(_ r: CGRect) { (x, y, width, height) = (r.minX, r.minY, r.width, r.height) }
    }

    // MARK: 命令

    struct Start: Encodable {
        var startMs: Int64
        var timeZone: String
        var intervalSeconds: Double
        var excludedAppIds: [String]
        var spoolDirectory: String
        var storesImages: Bool
    }

    struct Beat: Encodable {
        struct Counters: Encodable {
            var keyDown, leftMouseDown, scrollWheel: UInt32
            var mouse: Point?
        }

        var ms: Int
        var idleSeconds: Double
        var keyIdleSeconds: Double?
        var counters: Counters
        var isSecureInput: Bool
        var isLocked: Bool
        var desktop: Desktop?
        var notices: [Notice]
        var isPlaceholderDue: Bool
    }

    struct Desktop: Encodable, Equatable {
        struct Window: Encodable, Equatable {
            var id: UInt32
            var pid: Int32
            var appId, appName, title: String?
            var frame: Rect
            var layer: Int
        }

        struct Display: Encodable, Equatable {
            var id: UInt32
            var bounds: Rect
        }

        struct App: Encodable, Equatable {
            var id, name: String?
            var pid: Int32
        }

        var windows: [Window]
        var displays: [Display]
        var frontmost: App?
    }

    enum Notice: Encodable, Equatable {
        case userPaused(Bool)
        case appActivated(pid: Int32)
        case focusedWindowChanged(windowId: UInt32, pid: Int32)

        enum CodingKeys: CodingKey { case type, isPaused, pid, windowId }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .userPaused(let paused):
                try c.encode("userPaused", forKey: .type)
                try c.encode(paused, forKey: .isPaused)
            case .appActivated(let pid):
                try c.encode("appActivated", forKey: .type)
                try c.encode(pid, forKey: .pid)
            case .focusedWindowChanged(let windowId, let pid):
                try c.encode("focusedWindowChanged", forKey: .type)
                try c.encode(windowId, forKey: .windowId)
                try c.encode(pid, forKey: .pid)
            }
        }
    }

    // MARK: 回答

    struct ImageShape: Encodable {
        var width, height, stride: Int
    }

    struct Screen: Encodable {
        struct Frame: Encodable {
            var displayId: UInt32
            var width, height, stride: Int
        }

        var id: UInt64
        var frames: [Frame]
        var focusDisplayId: UInt32?
    }

    struct Window: Encodable {
        var id: UInt64
        var image: ImageShape?
    }

    struct Accessibility: Encodable {
        var id: UInt64
        var reading: AXReading
    }

    enum AXReading: Encodable {
        case snapshot(AXTree)
        case unavailable(String)

        enum CodingKeys: CodingKey { case snapshot, unavailable }

        init(_ capture: AXCapture) {
            self = switch capture {
            case .snapshot(let tree): .snapshot(AXTree(tree))
            case .unavailable(let reason): .unavailable(reason.rawValue)
            }
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .snapshot(let tree): try c.encode(tree, forKey: .snapshot)
            case .unavailable(let reason): try c.encode(reason, forKey: .unavailable)
            }
        }
    }

    struct AXTree: Encodable {
        struct Node: Encodable {
            var role: String
            var title, value, description: String?
            var frame: Rect?
            var depth, childCount: Int
            var isFocused: Bool
        }

        var nodes: [Node]
        var elapsedMs: Int

        init(_ s: AXSnapshot) {
            elapsedMs = s.elapsedMs
            nodes = s.nodes.map {
                Node(role: $0.role, title: $0.title, value: $0.value, description: $0.description, frame: $0.frame.map(Rect.init),
                     depth: $0.depth, childCount: $0.childCount, isFocused: $0.isFocused)
            }
        }
    }

    struct Stored: Encodable {
        var id: UInt64
        var error: String?
    }

    // MARK: 按构造生成的批次

    struct Seal: Encodable {
        var batch: Batch
    }

    struct Redact: Encodable {
        var texts: [String]
    }

    /// 只有按构造生成的批次用得到的字段。画面、待补识别的窗口不在其中：遇到时 `init` 返回 nil，不悄悄丢掉。
    struct Batch: Encodable {
        struct Display: Encodable {
            var id: UInt32
            var bounds: Rect
            var pixelWidth, pixelHeight: Int
        }

        struct Surface: Encodable {
            var id: UUID
            var scope: String
            var displayId, windowId: UInt32?
            var appName, appId, title: String?
            var isFocused: Bool
            var text: Extraction<[Line]>
            var accessibility: Extraction<AXTree>
            var window: Window?
        }

        struct Window: Encodable {
            var pid: Int32
            var frame: Rect
            var layer, zOrder: Int
            var visibleRegion: [Rect]
            var visibleFraction: Double
            var isUnchanged: Bool
        }

        enum Extraction<Value: Encodable>: Encodable {
            case fresh(Value), reused(Value), skipped(String)

            enum CodingKeys: CodingKey { case fresh, reused, skipped }

            func encode(to encoder: any Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                switch self {
                case .fresh(let value): try c.encode(value, forKey: .fresh)
                case .reused(let value): try c.encode(value, forKey: .reused)
                case .skipped(let reason): try c.encode(reason, forKey: .skipped)
                }
            }
        }

        var id: UUID
        var timeMs: Int64
        var monoTime: UInt64
        var trigger: String
        var idleSeconds, keyIdleSeconds: Double?
        var skipReason: String?
        var surfaces: [Surface]
        var displays: [Display]

        init?(_ b: CaptureBatch) {
            guard b.excludedWindowCount == 0, b.trigger.detail == nil else { return nil }
            let surfaces = b.surfaces.compactMap(Surface.init)
            guard surfaces.count == b.surfaces.count else { return nil }
            self.surfaces = surfaces
            id = b.id
            timeMs = NodeProtocol.milliseconds(b.wallTime)
            monoTime = b.monoTime
            trigger = b.trigger.kind.rawValue
            idleSeconds = b.idleSeconds
            keyIdleSeconds = b.keyIdleSeconds
            skipReason = b.skipReason
            displays = b.displays.map { .init(id: $0.displayId, bounds: Rect($0.bounds), pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight) }
        }
    }

    struct Line: Codable {
        var text: String
        var confidence: Float?
        var bounds: Rect?

        init(_ l: OCRLine) {
            text = l.text
            confidence = l.confidence
            bounds = l.box.map { Rect(CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)) }
        }

        var line: OCRLine {
            OCRLine(text: text, confidence: confidence ?? 0, box: bounds.map { OCRBox(x: $0.x, y: $0.y, width: $0.width, height: $0.height) })
        }
    }

    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    // MARK: Node → 评测

    enum Message {
        case ready(Ready)
        case failed(String)
        case started
        case beatDone([Tick])
        case finished(Finished)
        case sealed(Sealed)
        case redacted(version: Int, texts: [String])
        case recognized(lines: [Line], milliseconds: Double)
        case needScreen(id: UInt64, targetHeight: Int)
        case needWindow(id: UInt64, windowId: UInt32, maxHeight: Int)
        case needAccessibility(id: UInt64, windowId: UInt32)
        case batch(id: UInt64, record: Record, sealed: Sealed)
    }

    struct Ready: Decodable {
        var `protocol`: Int
        var version: String
        /// 没有开优化的构建。
        var isDebug: Bool
    }

    struct Tick: Decodable {
        var trigger, outcome: String
        var milliseconds: Double
    }

    /// 封装好的一批：各段在二进制里的长度，与封装一侧的计数。
    struct Sealed: Decodable {
        struct Image: Decodable {
            var sha256, contentType: String
            var bytes: Int
        }

        struct Report: Decodable {
            var redactions, withheldTexts, truncatedAxContents, deferredSurfaces: Int
        }

        var protobufBytes: Int
        var images: [Image]
        var report: Report
        var milliseconds: Double
    }

    struct Record: Decodable {
        struct Surface: Decodable {
            struct AXText: Decodable {
                var role, text: String
                var isFocused: Bool
            }

            var id: String
            var windowId: UInt32?
            var scope: String
            var appName, appId, title: String?
            var isFocused: Bool
            var displayId: UInt32?
            var ocrState: String
            var ocrLines: [String]
            var axState: String
            var axTexts: [AXText]
        }

        var id: String
        var timeMs: Int64
        var trigger: String
        var skipReason: String?
        var surfaces: [Surface]
    }

    struct Finished: Decodable {
        struct Windows: Decodable {
            var batches, skipBatches, droppedBatches, discardedBatches, sinkFailures, windowSurfaces: Int
            var windowsPerBatch: [Int]
            var ocrFresh, ocrReused, ocrBacklog, ocrDeferred, ocrDeferredShared, ocrUnrecoverable, ocrFailed: Int
            var axFresh, axReused, axBudgetSkipped, axUnpaired, axUnavailable: Int
            var windowListFailures, discardedFrames: Int
        }

        var windows: Windows
        var signals: [String: Int]
        var recognitionMilliseconds: [Double]
        var receivingSeconds: Double
    }
}

extension NodeProtocol.Batch.Surface {
    init?(_ s: CapturedSurface) {
        guard s.image == nil, s.rawRef == nil else { return nil }
        switch s.text {
        case .fresh(let result): text = .fresh(result.lines.map(NodeProtocol.Line.init))
        case .reused(let result): text = .reused(result.lines.map(NodeProtocol.Line.init))
        case .skipped(let reason): text = .skipped(reason)
        case .failed, .deferred: return nil
        }
        switch s.accessibility {
        case .fresh(let tree): accessibility = .fresh(NodeProtocol.AXTree(tree))
        case .reused(let tree): accessibility = .reused(NodeProtocol.AXTree(tree))
        case .skipped(let reason): accessibility = .skipped(reason)
        case .unavailable: return nil
        }
        // 控件树里场景用不到的部分（子角色、密码框的位置、截断）也不在消息里。
        if let tree = s.accessibility.snapshot,
           tree.hasUnlocatedSecureField || !tree.secureFieldFrames.isEmpty || tree.truncated || tree.nodes.contains(where: { $0.subrole != nil }) { return nil }
        id = s.id
        scope = s.scope.rawValue
        displayId = s.displayId
        windowId = s.windowId
        appName = s.appName
        appId = s.bundleId
        title = s.windowTitle
        isFocused = s.isFocused
        window = s.window.map {
            .init(pid: $0.pid, frame: NodeProtocol.Rect($0.frame), layer: $0.layer, zOrder: $0.zOrder, visibleRegion: $0.visibleRegion.map(NodeProtocol.Rect.init),
                  visibleFraction: $0.visibleFraction, isUnchanged: $0.imageState == .unchanged)
        }
    }
}

extension NodeProtocol.Message: Decodable {
    private enum CodingKeys: CodingKey {
        case type, message, ticks, version, texts, lines, milliseconds, id, targetHeight, windowId, maxHeight, record, sealed
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        self = switch type {
        case "ready": .ready(try NodeProtocol.Ready(from: decoder))
        case "failed": .failed(try c.decode(String.self, forKey: .message))
        case "started": .started
        case "beatDone": .beatDone(try c.decode([NodeProtocol.Tick].self, forKey: .ticks))
        case "finished": .finished(try NodeProtocol.Finished(from: decoder))
        case "sealed": .sealed(try NodeProtocol.Sealed(from: decoder))
        case "redacted": .redacted(version: try c.decode(Int.self, forKey: .version), texts: try c.decode([String].self, forKey: .texts))
        case "recognized":
            .recognized(lines: try c.decode([NodeProtocol.Line].self, forKey: .lines), milliseconds: try c.decode(Double.self, forKey: .milliseconds))
        case "needScreen": .needScreen(id: try c.decode(UInt64.self, forKey: .id), targetHeight: try c.decode(Int.self, forKey: .targetHeight))
        case "needWindow":
            .needWindow(id: try c.decode(UInt64.self, forKey: .id), windowId: try c.decode(UInt32.self, forKey: .windowId),
                        maxHeight: try c.decode(Int.self, forKey: .maxHeight))
        case "needAccessibility": .needAccessibility(id: try c.decode(UInt64.self, forKey: .id), windowId: try c.decode(UInt32.self, forKey: .windowId))
        case "batch":
            .batch(id: try c.decode(UInt64.self, forKey: .id), record: try c.decode(NodeProtocol.Record.self, forKey: .record),
                   sealed: try c.decode(NodeProtocol.Sealed.self, forKey: .sealed))
        default: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "不认识的消息 \(type)")
        }
    }
}
