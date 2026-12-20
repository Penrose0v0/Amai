import AmaiCore
import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import AmaiSealing

/// 已封装批次与 `amai.v1` 二进制的相互转换：往返逐字段相等；编出的字节与录下的参照逐字节相同；线格式的细节（负数、未知字段、截断）。
///
/// 参照（`Fixtures/*.binpb`）录下时用 Go 的生成代码（`src/hub/gen/amai/v1`）核对过：`proto.Unmarshal` 不留未知字段，
/// 每个字段的值与这里构造的一致，再以 `Deterministic` 编码得到的字节与参照完全相同。
/// 录制：`AMAI_RECORD_PROTOBUF_FIXTURE=1 swift test --build-system native --filter ProtobufRoundTrip`。
@Suite struct ProtobufRoundTripTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    static func uid(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-7000-8000-%012d", n))! }

    static func fakeImage(_ text: String, state: ImageRedactionState, regions: Int) -> EncodedImage {
        let data = Data(text.utf8)
        return .alreadyRedacted(
            data: data, format: .heic, width: 400, height: 300,
            sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            pixelDigest: Data(SHA256.hash(data: Data("pixels \(text)".utf8))), redactionState: state, redactionVersion: 1,
            redactionRegions: regions
        )
    }

    /// 手工构造、每个契约字段都有非默认值的批次（图像是假字节：参照不依赖系统的 HEIC 编码器）。
    static let handmade = SealedBatch(
        id: uid(1), wallTime: Date(timeIntervalSince1970: 1_792_378_800.25), monoTime: 123_456_789_012,
        timeZone: "America/St_Johns", utcOffsetSeconds: -12_600, bootId: "boot-7",
        trigger: CaptureTrigger(.click, detail: "pointer"), idleSeconds: 2.5, keyIdleSeconds: 0,
        skipReason: nil,
        surfaces: [
            SealedSurface(
                id: uid(101), scope: .window, displayId: 1, windowId: 4_294_967_295, appName: "Terminal", bundleId: "com.apple.Terminal",
                windowTitle: "zsh — [已脱敏]", titleL4: true, isFocused: true,
                text: SealedText(
                    state: .fresh,
                    blocks: [
                        SealedTextBlock(text: "export KEY=[已脱敏]", box: OCRBox(x: 0.1, y: 0.2, width: 0.8, height: 0.05), confidence: 88, l4: true),
                        SealedTextBlock(text: "普通的一行", box: OCRBox(x: 0, y: 0, width: 1, height: 1), confidence: 0, l4: false),
                        SealedTextBlock(text: "没有位置", box: nil, confidence: nil, l4: false),
                    ],
                    redactionCount: 2, truncated: true
                ),
                accessibility: SealedAccessibility(
                    state: .reused,
                    blocks: [
                        SealedAccessibilityBlock(text: "Sidebar", box: OCRBox(x: 0.25, y: 0.5, width: 0.125, height: 0.0625), role: "AXStaticText"),
                        SealedAccessibilityBlock(text: "token=[已脱敏]", box: nil, role: nil, l4: true),
                    ],
                    redactionCount: 1, truncated: true, focusRole: "AXTextField", focusOrdinal: 0
                ),
                window: SealedWindowGeometry(
                    frame: CGRect(x: -1440, y: 100.5, width: 400, height: 300), layer: 3, zOrder: 2, visibleFraction: 0.75, imageState: .unchanged
                ),
                image: .encoded(fakeImage("window", state: .masked, regions: 2)), secureFieldsChecked: true
            ),
            SealedSurface(
                id: uid(102), scope: .display, displayId: 0, appName: nil, bundleId: "com.apple.finder",
                text: SealedText(state: .skipped, reason: "budget"),
                accessibility: SealedAccessibility(state: .skipped, reason: "none"),
                image: .withheld(.unlocatedSecret)
            ),
            SealedSurface(
                id: uid(103), scope: .app, appName: "Finder", bundleId: nil, windowTitle: "",
                text: SealedText(state: .deferred, reason: "backlog"),
                accessibility: SealedAccessibility(state: .unavailable, reason: "notTrusted")
            ),
            SealedSurface(
                id: uid(104), scope: .window, windowId: 9,
                text: SealedText(state: .failed),
                accessibility: SealedAccessibility(state: .empty, focusRole: "AXSearchField")
            ),
            SealedSurface(id: uid(105), scope: .window, text: SealedText(state: .empty), accessibility: SealedAccessibility(state: .failed)),
            SealedSurface(id: uid(106), scope: .window, text: SealedText(state: .reused, blocks: [SealedTextBlock(text: "x")])),
        ],
        displays: [
            CapturedDisplay(displayId: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), pixelWidth: 3024, pixelHeight: 1964),
            CapturedDisplay(displayId: 0, bounds: CGRect(x: -1440, y: -900, width: 1440, height: 900), pixelWidth: 1440, pixelHeight: 900),
        ],
        excludedWindowCount: 3, redactionVersion: 2, l4RulesVersion: "rules-2"
    )

    static let handmadeCompletion = RecognitionCompletion(
        surfaceId: uid(103).uuidString,
        text: SealedText(state: .fresh, blocks: [SealedTextBlock(text: "Reading list", box: OCRBox(x: 0.05, y: 0.1, width: 0.5, height: 0.1), confidence: 80)]),
        image: .encoded(fakeImage("deferred", state: .noneNeeded, regions: 0)), l4RulesVersion: "rules-2", redactionVersion: 2
    )

    @Test("a handmade batch with every field set survives the round trip field by field")
    func handmadeRoundTrip() throws {
        let batch = Self.handmade
        // 标题是 `optional string`：空字符串的标题照样保留（与"没有标题"可区分）。
        #expect(try SealedBatch(protobuf: batch.protobuf(), blobs: batch.imageBlobs) == batch)
        let image = Self.fakeImage("deferred", state: .noneNeeded, regions: 0)
        let completion = try RecognitionCompletion(protobuf: Self.handmadeCompletion.protobuf(), blobs: [image.sha256: image.data])
        #expect(completion == Self.handmadeCompletion)
    }

    @Test("the encoding is byte-for-byte the recorded reference (cross-checked against the Go generated code)")
    func matchesTheReference() throws {
        let batchFile = Self.fixtures.appendingPathComponent("sealed-batch.binpb")
        let completionFile = Self.fixtures.appendingPathComponent("recognition-completion.binpb")
        if ProcessInfo.processInfo.environment["AMAI_RECORD_PROTOBUF_FIXTURE"] == "1" {
            try FileManager.default.createDirectory(at: Self.fixtures, withIntermediateDirectories: true)
            try Self.handmade.protobuf().write(to: batchFile)
            try Self.handmadeCompletion.protobuf().write(to: completionFile)
            return
        }
        #expect(try Data(contentsOf: batchFile) == Self.handmade.protobuf())
        #expect(try Data(contentsOf: completionFile) == Self.handmadeCompletion.protobuf())
        #expect(try SealedBatch(protobuf: Data(contentsOf: batchFile), blobs: Self.handmade.imageBlobs) == Self.handmade)
    }

    @Test("a batch sealed from a synthetic capture survives the round trip, local fields aside")
    func sealedRoundTrip() throws {
        let sealed = Sealer().sealWithImages(SealingFixtures.batch()).batch
        #expect(sealed.surfaces.contains { if case .encoded = $0.image { true } else { false } })
        #expect(sealed.surfaces.contains { $0.local.rawRef != nil } && sealed.surfaces.contains { $0.local.deferral != nil })
        let decoded = try SealedBatch(protobuf: sealed.protobuf(), blobs: sealed.imageBlobs)
        #expect(decoded == sealed.contractView)
        #expect(decoded != sealed)
        // 补写同样。
        let completions = Sealer().sealRecognition(
            SealingFixtures.windowText, for: [("A", PrivacyContext(appName: "Terminal")), ("B", PrivacyContext(appName: "Safari"))]
        )
        for completion in completions { #expect(try RecognitionCompletion(protobuf: completion.protobuf()) == completion) }
    }

    @Test("wire details: negative int32 uses ten bytes, unknown fields are skipped, truncated input is rejected")
    func wireDetails() throws {
        var w = ProtobufWriter()
        w.int32(3, -1)
        #expect(w.data == Data([0x18] + Array(repeating: 0xFF, count: 9) + [0x01]))
        var reader = ProtobufReader(w.data)
        let (field, wire) = try #require(try reader.next())
        let value = try reader.int32(field, wire)
        #expect(field == 3 && value == -1)

        // 在批次里插入一个将来才有的字段（编号 99 的字符串、编号 98 的 fixed32）：解码照常。
        var extra = ProtobufWriter()
        extra.string(99, "from a newer host")
        extra.tag(98, .fixed32)
        var data = Self.handmade.protobuf()
        data.append(extra.data)
        data.append(contentsOf: [0x01, 0x02, 0x03, 0x04])
        #expect(try SealedBatch(protobuf: data, blobs: Self.handmade.imageBlobs) == Self.handmade)

        let full = Self.handmade.protobuf()
        #expect(throws: ProtobufDecodingError.self) { try SealedBatch(protobuf: full.prefix(full.count - 3), blobs: Self.handmade.imageBlobs) }
        // 引用的图像没有交给解码器：不当作没有图像。
        #expect(throws: ProtobufDecodingError.self) { try SealedBatch(protobuf: full) }
    }
}
