import AmaiCore
import CoreGraphics
import Foundation

// 已封装的批次与 `src/proto/amai/v1/ingest.proto` 的相互转换（编码规则见 `ProtobufWire.swift`）。
//
// 对应关系：每个 Swift 字段对应一个契约字段，例外是只在本机有意义的 `SealedSurface.local` 与 `SealedText.withheld`
//（编码时丢掉，解码得到默认值）。图像本体不在消息里：契约只带 `ImageRef`（内容哈希、格式、尺寸、脱敏信息、像素摘要），
// 字节另经 `PUT /v1/blobs/{sha256}` 上传——编码时用 `imageBlobs` 取得要上传的字节，解码时把它们交回来。
//
// 契约里的 proto3 字符串没有"未设置"，空字符串解码为 nil（见 `SealedBatch.swift` 开头）。

/// 本机平台在 `AppIdentity.platform` 里的取值。
let macOSPlatform = "macos"

extension SealedBatch {
    /// 编码为 `amai.v1.SealedBatch` 的二进制。
    public func protobuf() -> Data {
        var w = ProtobufWriter()
        w.string(1, id.uuidString)
        w.message(2) { t in
            t.message(1) { Self.encodeTimestamp(wallTime, into: &$0) }
            t.string(2, timeZone)
            t.int32(3, utcOffsetSeconds)
            t.uint64(4, monoTime)
            t.string(5, bootId)
        }
        w.message(3) { t in
            t.string(1, trigger.kind.rawValue)
            t.string(2, trigger.detail ?? "")
        }
        w.optionalDouble(4, idleSeconds)
        w.optionalDouble(5, keyIdleSeconds)
        w.string(6, skipReason ?? "")
        for surface in surfaces { w.message(7) { surface.encode(into: &$0) } }
        for display in displays {
            w.message(8) { d in
                d.uint64(1, UInt64(display.displayId))
                d.message(2) { encodeRect(display.bounds, into: &$0) }
                d.int32(3, display.pixelWidth)
                d.int32(4, display.pixelHeight)
            }
        }
        w.int32(9, excludedWindowCount)
        w.int32(10, redactionVersion)
        w.string(11, l4RulesVersion ?? "")
        w.uint64(12, modality == .screen ? 1 : 0)
        return w.data
    }

    /// 这一批要上传的图像：内容哈希 → 文件字节。
    public var imageBlobs: [String: Data] {
        var blobs: [String: Data] = [:]
        for surface in surfaces {
            if case .encoded(let image) = surface.image { blobs[image.sha256] = image.data }
        }
        return blobs
    }

    /// 从 `amai.v1.SealedBatch` 的二进制解码。`blobs` 是消息里引用的图像（内容哈希 → 文件字节）。
    public init(protobuf data: Data, blobs: [String: Data] = [:]) throws {
        var r = ProtobufReader(data)
        var id: UUID?
        var wallTime = Date(timeIntervalSince1970: 0), monoTime: UInt64 = 0
        var timeZone = "", utcOffset = 0, bootId = ""
        var trigger: CaptureTrigger?
        var idle: Double?, keyIdle: Double?
        var skip: String?
        var surfaces: [SealedSurface] = []
        var displays: [CapturedDisplay] = []
        var excluded = 0, redactionVersion = 0
        var l4: String?
        var modality = Modality.screen
        while let (field, wire) = try r.next() {
            switch field {
            case 1:
                guard let parsed = UUID(uuidString: try r.string(field, wire)) else { throw ProtobufDecodingError.invalidValue(field: field) }
                id = parsed
            case 2:
                try r.message(field, wire) { t in
                    while let (f, w) = try t.next() {
                        switch f {
                        case 1: wallTime = try t.message(f, w, Self.decodeTimestamp)
                        case 2: timeZone = try t.string(f, w)
                        case 3: utcOffset = try t.int32(f, w)
                        case 4: monoTime = try t.varint(f, w)
                        case 5: bootId = try t.string(f, w)
                        default: try t.skip(f, w)
                        }
                    }
                }
            case 3:
                trigger = try r.message(field, wire) { t in
                    var kind = "", detail = ""
                    while let (f, w) = try t.next() {
                        switch f {
                        case 1: kind = try t.string(f, w)
                        case 2: detail = try t.string(f, w)
                        default: try t.skip(f, w)
                        }
                    }
                    guard let parsed = CaptureTrigger.Kind(rawValue: kind) else { throw ProtobufDecodingError.invalidValue(field: 1) }
                    return CaptureTrigger(parsed, detail: detail.isEmpty ? nil : detail)
                }
            case 4: idle = try r.double(field, wire)
            case 5: keyIdle = try r.double(field, wire)
            case 6: skip = try r.string(field, wire)
            case 7: surfaces.append(try r.message(field, wire) { try SealedSurface(from: &$0, blobs: blobs) })
            case 8:
                displays.append(try r.message(field, wire) { d in
                    var displayId: UInt32 = 0, bounds = CGRect.zero, width = 0, height = 0
                    while let (f, w) = try d.next() {
                        switch f {
                        case 1: displayId = try d.uint32(f, w)
                        case 2: bounds = try d.message(f, w, decodeRect)
                        case 3: width = try d.int32(f, w)
                        case 4: height = try d.int32(f, w)
                        default: try d.skip(f, w)
                        }
                    }
                    return CapturedDisplay(displayId: displayId, bounds: bounds, pixelWidth: width, pixelHeight: height)
                })
            case 9: excluded = try r.int32(field, wire)
            case 10: redactionVersion = try r.int32(field, wire)
            case 11: l4 = try r.string(field, wire)
            case 12:
                guard try r.varint(field, wire) == 1 else { throw ProtobufDecodingError.invalidValue(field: field) }
                modality = .screen
            default: try r.skip(field, wire)
            }
        }
        guard let id, let trigger else { throw ProtobufDecodingError.invalidValue(field: id == nil ? 1 : 3) }
        self.init(
            id: id, wallTime: wallTime, monoTime: monoTime, timeZone: timeZone, utcOffsetSeconds: utcOffset, bootId: bootId,
            trigger: trigger, idleSeconds: idle, keyIdleSeconds: keyIdle, skipReason: skip.flatMap { $0.isEmpty ? nil : $0 },
            surfaces: surfaces, displays: displays, excludedWindowCount: excluded, redactionVersion: redactionVersion,
            l4RulesVersion: l4.flatMap { $0.isEmpty ? nil : $0 }, modality: modality
        )
    }

    /// `google.protobuf.Timestamp`：自 1970 年起的秒与纳秒（纳秒总是非负）。
    static func encodeTimestamp(_ date: Date, into w: inout ProtobufWriter) {
        let t = date.timeIntervalSince1970
        var seconds = t.rounded(.down)
        var nanos = ((t - seconds) * 1e9).rounded()
        if nanos >= 1e9 {
            seconds += 1
            nanos -= 1e9
        }
        w.int64(1, Int64(seconds))
        w.int32(2, Int(nanos))
    }

    static func decodeTimestamp(_ r: inout ProtobufReader) throws -> Date {
        var seconds: Int64 = 0, nanos = 0
        while let (f, w) = try r.next() {
            switch f {
            case 1: seconds = Int64(bitPattern: try r.varint(f, w))
            case 2: nanos = try r.int32(f, w)
            default: try r.skip(f, w)
            }
        }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1e9)
    }
}

func encodeRect(_ rect: CGRect, into w: inout ProtobufWriter) {
    w.double(1, Double(rect.origin.x))
    w.double(2, Double(rect.origin.y))
    w.double(3, Double(rect.size.width))
    w.double(4, Double(rect.size.height))
}

func decodeRect(_ r: inout ProtobufReader) throws -> CGRect {
    var values = [0.0, 0, 0, 0]
    while let (f, w) = try r.next() {
        if (1...4).contains(f) { values[f - 1] = try r.double(f, w) } else { try r.skip(f, w) }
    }
    return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
}

func encodeBox(_ box: OCRBox, into w: inout ProtobufWriter) {
    w.double(1, box.x)
    w.double(2, box.y)
    w.double(3, box.width)
    w.double(4, box.height)
}

func decodeBox(_ r: inout ProtobufReader) throws -> OCRBox {
    let rect = try decodeRect(&r)
    return OCRBox(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height))
}

extension SealedSurface {
    static let scopes: [(CapturedSurface.Scope, UInt64)] = [(.display, 1), (.window, 2), (.app, 3)]

    func encode(into w: inout ProtobufWriter) {
        w.string(1, id.uuidString)
        w.uint64(2, Self.scopes.first { $0.0 == scope }?.1 ?? 0)
        w.optionalVarint(3, displayId.map(UInt64.init))
        w.optionalVarint(4, windowId.map(UInt64.init))
        if appName != nil || bundleId != nil {
            w.message(5) { a in
                a.string(1, macOSPlatform)
                a.string(2, bundleId ?? "")
                a.string(3, appName ?? "")
            }
        }
        w.optionalString(6, windowTitle)
        w.bool(7, titleL4)
        w.bool(8, isFocused)
        w.message(9) { text.encode(into: &$0) }
        w.message(10) { accessibility.encode(into: &$0) }
        if let window {
            w.message(11) { g in
                g.message(1) { encodeRect(window.frame, into: &$0) }
                g.int32(2, window.layer)
                g.int32(3, window.zOrder)
                g.double(4, window.visibleFraction)
                g.string(5, window.imageState.rawValue)
            }
        }
        if let image { w.message(12) { image.encode(into: &$0) } }
        w.bool(13, secureFieldsChecked)
    }

    init(from r: inout ProtobufReader, blobs: [String: Data]) throws {
        var id: UUID?
        var scope: CapturedSurface.Scope?
        var displayId: UInt32?, windowId: UInt32?
        var appName: String?, bundleId: String?, title: String?
        var titleL4 = false, focused = false, checked = false
        var text = SealedText(state: .skipped, reason: "none")
        var accessibility = SealedAccessibility(state: .skipped, reason: "none")
        var window: SealedWindowGeometry?
        var image: SealedImage?
        while let (f, w) = try r.next() {
            switch f {
            case 1:
                guard let parsed = UUID(uuidString: try r.string(f, w)) else { throw ProtobufDecodingError.invalidValue(field: f) }
                id = parsed
            case 2:
                let value = try r.varint(f, w)
                guard let parsed = Self.scopes.first(where: { $0.1 == value })?.0 else { throw ProtobufDecodingError.invalidValue(field: f) }
                scope = parsed
            case 3: displayId = try r.uint32(f, w)
            case 4: windowId = try r.uint32(f, w)
            case 5:
                try r.message(f, w) { a in
                    while let (af, aw) = try a.next() {
                        switch af {
                        case 2: bundleId = try a.string(af, aw)
                        case 3: appName = try a.string(af, aw)
                        default: try a.skip(af, aw)
                        }
                    }
                }
            case 6: title = try r.string(f, w)
            case 7: titleL4 = try r.bool(f, w)
            case 8: focused = try r.bool(f, w)
            case 9: text = try r.message(f, w, SealedText.init(from:))
            case 10: accessibility = try r.message(f, w, SealedAccessibility.init(from:))
            case 11:
                window = try r.message(f, w) { g in
                    var frame = CGRect.zero, layer = 0, zOrder = 0, visible = 0.0, state = ""
                    while let (gf, gw) = try g.next() {
                        switch gf {
                        case 1: frame = try g.message(gf, gw, decodeRect)
                        case 2: layer = try g.int32(gf, gw)
                        case 3: zOrder = try g.int32(gf, gw)
                        case 4: visible = try g.double(gf, gw)
                        case 5: state = try g.string(gf, gw)
                        default: try g.skip(gf, gw)
                        }
                    }
                    guard let imageState = WindowSurface.ImageState(rawValue: state) else { throw ProtobufDecodingError.invalidValue(field: 5) }
                    return SealedWindowGeometry(frame: frame, layer: layer, zOrder: zOrder, visibleFraction: visible, imageState: imageState)
                }
            case 12: image = try r.message(f, w) { try SealedImage(from: &$0, blobs: blobs) }
            case 13: checked = try r.bool(f, w)
            default: try r.skip(f, w)
            }
        }
        guard let id, let scope else { throw ProtobufDecodingError.invalidValue(field: id == nil ? 1 : 2) }
        self.init(
            id: id, scope: scope, displayId: displayId, windowId: windowId,
            appName: appName.flatMap { $0.isEmpty ? nil : $0 }, bundleId: bundleId.flatMap { $0.isEmpty ? nil : $0 },
            windowTitle: title, titleL4: titleL4, isFocused: focused, text: text, accessibility: accessibility,
            window: window, image: image, secureFieldsChecked: checked
        )
    }
}

extension SealedText {
    static let states: [(State, UInt64)] = [(.fresh, 1), (.reused, 2), (.empty, 3), (.skipped, 4), (.failed, 5), (.deferred, 6)]

    func encode(into w: inout ProtobufWriter) {
        w.uint64(1, Self.states.first { $0.0 == state }?.1 ?? 0)
        w.string(2, reason)
        for block in blocks {
            w.message(3) { b in
                b.string(1, block.text)
                if let box = block.box { b.message(2) { encodeBox(box, into: &$0) } }
                b.optionalInt32(3, block.confidence)
                b.bool(4, block.l4)
            }
        }
        w.int32(5, redactionCount)
        w.bool(6, truncated)
        w.bool(7, layoutComplete)
    }

    init(from r: inout ProtobufReader) throws {
        var state: State?
        var reason = ""
        var blocks: [SealedTextBlock] = []
        var count = 0
        var truncated = false
        while let (f, w) = try r.next() {
            switch f {
            case 1:
                let value = try r.varint(f, w)
                guard let parsed = Self.states.first(where: { $0.1 == value })?.0 else { throw ProtobufDecodingError.invalidValue(field: f) }
                state = parsed
            case 2: reason = try r.string(f, w)
            case 3:
                blocks.append(try r.message(f, w) { b in
                    var block = SealedTextBlock(text: "")
                    while let (bf, bw) = try b.next() {
                        switch bf {
                        case 1: block.text = try b.string(bf, bw)
                        case 2: block.box = try b.message(bf, bw, decodeBox)
                        case 3: block.confidence = try b.int32(bf, bw)
                        case 4: block.l4 = try b.bool(bf, bw)
                        default: try b.skip(bf, bw)
                        }
                    }
                    return block
                })
            case 5: count = try r.int32(f, w)
            case 6: truncated = try r.bool(f, w)
            // 7（layout_complete）由块是否都有坐标得出，不单独保存。
            default: try r.skip(f, w)
            }
        }
        guard let state else { throw ProtobufDecodingError.invalidValue(field: 1) }
        self.init(state: state, reason: reason, blocks: blocks, redactionCount: count, truncated: truncated)
    }
}

extension SealedAccessibility {
    func encode(into w: inout ProtobufWriter) {
        w.string(1, state.rawValue)
        w.string(2, reason)
        for block in blocks {
            w.message(3) { b in
                b.string(1, block.text)
                if let box = block.box { b.message(2) { encodeBox(box, into: &$0) } }
                // 平台无关的角色类别还没有定义：只带平台原始的角色名。
                b.string(4, block.role ?? "")
                b.bool(5, block.l4)
            }
        }
        w.bool(5, truncated)
        w.optionalString(6, focusRole)
        w.optionalInt32(7, focusOrdinal)
        w.int32(8, redactionCount)
    }

    init(from r: inout ProtobufReader) throws {
        var state: State?
        var reason = ""
        var blocks: [SealedAccessibilityBlock] = []
        var truncated = false
        var focusRole: String?, focusOrdinal: Int?
        var count = 0
        while let (f, w) = try r.next() {
            switch f {
            case 1:
                guard let parsed = State(rawValue: try r.string(f, w)) else { throw ProtobufDecodingError.invalidValue(field: f) }
                state = parsed
            case 2: reason = try r.string(f, w)
            case 3:
                blocks.append(try r.message(f, w) { b in
                    var block = SealedAccessibilityBlock(text: "")
                    while let (bf, bw) = try b.next() {
                        switch bf {
                        case 1: block.text = try b.string(bf, bw)
                        case 2: block.box = try b.message(bf, bw, decodeBox)
                        case 4:
                            let role = try b.string(bf, bw)
                            block.role = role.isEmpty ? nil : role
                        case 5: block.l4 = try b.bool(bf, bw)
                        default: try b.skip(bf, bw)
                        }
                    }
                    return block
                })
            case 5: truncated = try r.bool(f, w)
            case 6: focusRole = try r.string(f, w)
            case 7: focusOrdinal = try r.int32(f, w)
            case 8: count = try r.int32(f, w)
            default: try r.skip(f, w)
            }
        }
        guard let state else { throw ProtobufDecodingError.invalidValue(field: 1) }
        self.init(
            state: state, reason: reason, blocks: blocks, redactionCount: count, truncated: truncated,
            focusRole: focusRole, focusOrdinal: focusOrdinal
        )
    }
}

extension SealedImage {
    static let contentTypes: [(ImageCodec.Format, String)] = [(.heic, "image/heic"), (.jpeg, "image/jpeg"), (.png, "image/png")]

    func encode(into w: inout ProtobufWriter) {
        switch self {
        case .withheld(let reason):
            w.string(10, reason.rawValue)
        case .encoded(let image):
            w.string(1, image.sha256)
            w.string(2, Self.contentTypes.first { $0.0 == image.format }?.1 ?? "")
            w.int32(3, image.width)
            w.int32(4, image.height)
            w.int64(5, Int64(image.data.count))
            w.int32(6, image.redactionVersion)
            w.int32(7, image.redactionRegions)
            w.string(8, image.redactionState.rawValue)
            w.bytes(9, image.pixelDigest)
        }
    }

    init(from r: inout ProtobufReader, blobs: [String: Data]) throws {
        var sha = "", type = "", state = "", withheld = ""
        var width = 0, height = 0, version = 0, regions = 0
        var digest = Data()
        while let (f, w) = try r.next() {
            switch f {
            case 1: sha = try r.string(f, w)
            case 2: type = try r.string(f, w)
            case 3: width = try r.int32(f, w)
            case 4: height = try r.int32(f, w)
            case 6: version = try r.int32(f, w)
            case 7: regions = try r.int32(f, w)
            case 8: state = try r.string(f, w)
            case 9: digest = try r.data(f, w)
            case 10: withheld = try r.string(f, w)
            default: try r.skip(f, w)
            }
        }
        if !withheld.isEmpty {
            guard let reason = ImageWithheldReason(rawValue: withheld) else { throw ProtobufDecodingError.invalidValue(field: 10) }
            self = .withheld(reason)
            return
        }
        guard let format = Self.contentTypes.first(where: { $0.1 == type })?.0 else { throw ProtobufDecodingError.invalidValue(field: 2) }
        guard let redactionState = ImageRedactionState(rawValue: state) else { throw ProtobufDecodingError.invalidValue(field: 8) }
        guard let data = blobs[sha] else { throw ProtobufDecodingError.invalidValue(field: 1) }
        // 收到的已封装批次声明这张图已经永久脱敏（契约的约定）。
        self = .encoded(.alreadyRedacted(
            data: data, format: format, width: width, height: height, sha256: sha, pixelDigest: digest,
            redactionState: redactionState, redactionVersion: version, redactionRegions: regions
        ))
    }
}

extension RecognitionCompletion {
    /// 编码为 `amai.v1.RecognitionCompletion` 的二进制。
    public func protobuf() -> Data {
        var w = ProtobufWriter()
        w.string(1, surfaceId)
        w.message(2) { text.encode(into: &$0) }
        if let image { w.message(3) { image.encode(into: &$0) } }
        w.string(4, l4RulesVersion ?? "")
        w.int32(5, redactionVersion ?? 0)
        return w.data
    }

    public init(protobuf data: Data, blobs: [String: Data] = [:]) throws {
        var r = ProtobufReader(data)
        var surfaceId = "", l4 = ""
        var redaction = 0
        var text: SealedText?
        var image: SealedImage?
        while let (f, w) = try r.next() {
            switch f {
            case 1: surfaceId = try r.string(f, w)
            case 2: text = try r.message(f, w, SealedText.init(from:))
            case 3: image = try r.message(f, w) { try SealedImage(from: &$0, blobs: blobs) }
            case 4: l4 = try r.string(f, w)
            case 5: redaction = try r.int32(f, w)
            default: try r.skip(f, w)
            }
        }
        guard let text else { throw ProtobufDecodingError.invalidValue(field: 2) }
        self.init(
            surfaceId: surfaceId, text: text, image: image, l4RulesVersion: l4.isEmpty ? nil : l4,
            redactionVersion: redaction == 0 ? nil : redaction
        )
    }
}
