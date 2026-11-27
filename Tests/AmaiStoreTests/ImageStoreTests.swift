import AmaiCore
import CoreGraphics
import Foundation
import GRDB
import Testing
@testable import AmaiStore

// 图像的持久化（方案 §4.3 / §4.7 / §4.10）：编解码、写入与同屏去重、按访问主体的遮挡、生命周期、清扫、回扫。
// 全部用 CoreGraphics 画出来的合成画面。

// MARK: - 合成画面

/// 白底的"屏幕"：`blocks()` 给每一行文字的位置（x 10%–60%，第 i 行 y 从 5i% 起、高 3%）上画一条灰色的"文字"。
/// `variant` 在右下角画一块不同深浅的色块，用来得到内容不同的画面。400×300 时第 i 行占 x 40–240、y 15i–15i+9。
func syntheticScreen(lines: Int = 3, variant: Int = 0, width: Int = 400, height: Int = 300) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // 在 sRGB 里直接给值：读回来就是 128。
    context.setFillColor(CGColor(srgbRed: 128.0 / 255, green: 128.0 / 255, blue: 128.0 / 255, alpha: 1))
    for line in 0..<lines {
        let top = 0.05 * Double(line) * Double(height)
        // CoreGraphics 的原点在左下角。
        context.fill(CGRect(x: 0.1 * Double(width), y: Double(height) - top - 0.03 * Double(height), width: 0.5 * Double(width), height: 0.03 * Double(height)))
    }
    if variant > 0 {
        context.setFillColor(CGColor(gray: 0.2 + 0.1 * Double(variant % 6), alpha: 1))
        context.fill(CGRect(x: Double(width) * 0.7, y: 0, width: Double(width) * 0.2, height: Double(height) * 0.2))
    }
    return context.makeImage()!
}

/// (x, y) 处的红色分量（画面都是灰度的），y 从上往下数。
func gray(_ image: CGImage, _ x: Int, _ y: Int) -> Int {
    let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = context.data!.assumingMemoryBound(to: UInt8.self)
    return Int(data[(y * image.width + x) * 4])
}

/// 有损编码之后的像素与预期值的允许误差。
let codecTolerance = 12

func near(_ value: Int, _ expected: Int, tolerance: Int = codecTolerance) -> Bool {
    abs(value - expected) <= tolerance
}

func redacted(_ image: CGImage, version: Int = 1) -> RedactedImage {
    // 测试里的合成画面没有需要脱敏的内容；这里就是"声明已脱敏"的那个入口。
    .alreadyRedacted(image, state: .noneNeeded, version: version)
}

// MARK: - 数据

/// 一次感知，一个面。感知数据的 id 就是 `id`。
///
/// 注意：内容块与上下文按（应用，标题）去重，已存在时沿用原有的等级。要给同样的文字不同的等级，换一个 `app`。
func surface(
    _ t: TimeInterval, id: String, scope: String = "display", display: UInt32? = 1, window: UInt32? = nil,
    app: String = "Notes", text: String? = "第一行\n第二行\n第三行", levels: [PrivacyLevel?]? = nil, boxes: Bool = true,
    appLevel: PrivacyLevel? = nil, title: String? = nil, titleLevel: PrivacyLevel? = nil,
    ocrState: String? = nil, truncated: Bool = false
) -> CaptureWrite {
    CaptureWrite(
        id: "c-\(id)", wallTime: at(t), monoTime: UInt64(t * 1e9) + 1, triggerKind: "timer", origin: "test",
        observations: [ObservationWrite(
            id: id, scope: scope, displayId: display, windowId: window,
            context: ContextWrite(
                appName: app, bundleId: "com.example.\(app)", windowTitle: title,
                appPrivacy: verdict(appLevel), titlePrivacy: verdict(titleLevel), cloudCheck: "test"
            ),
            isFocused: true, blocks: text.map { blocks($0, levels: levels, boxes: boxes) }, truncated: truncated,
            ocrState: ocrState ?? (text == nil ? "empty" : "fresh"), redactionVersion: 1
        )]
    )
}

struct StoredBlob: Equatable {
    let id: Int64
    let hash: Data
    let path: String
    let bytes: Int
    let state: String
    let version: Int
    let regions: Int
}

extension AmaiDatabase {
    func storedBlobs() async throws -> [StoredBlob] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM blob ORDER BY id").map {
                StoredBlob(
                    id: $0["id"], hash: $0["hash"], path: $0["path"], bytes: $0["bytes"], state: $0["redaction_state"],
                    version: $0["redaction_version"], regions: $0["redaction_regions"]
                )
            }
        }
    }

    func imageState(_ observationId: String) async throws -> (state: String, blob: Int64?, reason: String?)? {
        try await writer.read { db in
            try Row.fetchOne(
                db, sql: "SELECT image_state, image_blob_id, image_withheld_reason FROM observation WHERE id = ?", arguments: [observationId]
            ).map { ($0["image_state"], $0["image_blob_id"], $0["image_withheld_reason"]) }
        }
    }

    /// 写入一个面并附上图像。
    @discardableResult
    func add(_ t: TimeInterval, id: String, image: CGImage, _ configure: (TimeInterval, String) -> CaptureWrite = { surface($0, id: $1) }) async throws -> ImageAttachOutcome {
        _ = try await write(configure(t, id))
        return try await attachImage(redacted(image), to: id)
    }
}

/// 图像目录下的全部文件（相对路径），递归。
func blobFiles(_ directory: URL) -> [String] {
    let root = directory.appendingPathComponent("blobs")
    guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [] }
    var files: [String] = []
    for case let path as String in enumerator {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isDirectory), !isDirectory.boolValue {
            files.append(path)
        }
    }
    return files.sorted()
}

func permissions(_ url: URL) throws -> Int {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

func expectImage(_ result: ObservationImage?, sourceLocation: SourceLocation = #_sourceLocation) throws -> (image: CGImage, masked: Int) {
    guard case .image(let image, let masked, _) = result else {
        Issue.record("expected an image, got \(String(describing: result))", sourceLocation: sourceLocation)
        throw CancellationError()
    }
    return (image, masked)
}

func disclosure(_ result: ObservationImage?) -> Disclosure? {
    if case .image(_, _, let disclosure) = result { return disclosure }
    return nil
}

func isDenied(_ result: ObservationImage?, _ reason: ImageDenial, sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
    if case .denied(reason) = result { return true }
    Issue.record("expected denied(\(reason)), got \(String(describing: result))", sourceLocation: sourceLocation)
    return false
}

func isUnavailable(_ result: ObservationImage?, _ reason: ImageUnavailable, sourceLocation: SourceLocation = #_sourceLocation) -> Bool {
    if case .unavailable(reason) = result { return true }
    Issue.record("expected unavailable(\(reason)), got \(String(describing: result))", sourceLocation: sourceLocation)
    return false
}

let imageAgent = AccessPrincipal.external("mcp:test")
let imageEngine = AccessPrincipal.onDevice("memory-engine")

/// 开在临时目录上的数据库；`body` 结束后目录删除。
func withImageStore(_ body: (AmaiDatabase, URL) async throws -> Void) async throws {
    let dir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    try await body(try AmaiDatabase(directory: dir), dir)
}

// MARK: - 编解码

@Suite struct ImageCodecTests {
    @Test func heicRoundTripKeepsSizeAndContent() throws {
        let image = syntheticScreen()
        let data = try #require(ImageCodec.heic(image))
        let decoded = try #require(ImageCodec.decode(data, expecting: .heic))
        #expect(decoded.width == 400)
        #expect(decoded.height == 300)
        #expect(near(gray(decoded, 300, 150), 255))
        #expect(near(gray(decoded, 140, 19), 128))
        // 记录的格式与实际内容对不上时不解码。
        #expect(ImageCodec.decode(data, expecting: .jpeg) == nil)
        #expect(ImageCodec.decode(Data("not an image".utf8)) == nil)
        #expect(ImageCodec.decode(Data()) == nil)
    }

    /// 给 Agent 工具结果用的格式。
    @Test func jpegAndPngEncodeForToolResults() throws {
        let image = syntheticScreen()
        let png = try #require(ImageCodec.png(image))
        let fromPng = try #require(ImageCodec.decode(png, expecting: .png))
        // PNG 无损。
        #expect(gray(fromPng, 140, 19) == gray(image, 140, 19))
        #expect(gray(fromPng, 300, 150) == 255)
        let jpeg = try #require(ImageCodec.jpeg(image))
        let fromJpeg = try #require(ImageCodec.decode(jpeg, expecting: .jpeg))
        #expect(fromJpeg.width == 400)
        #expect(near(gray(fromJpeg, 140, 19), 128))
        #expect(ImageCodec.decode(jpeg, expecting: .heic) == nil)
    }

    @Test func downscalingKeepsTheAspectRatioAndNeverEnlarges() throws {
        let image = syntheticScreen()
        let small = try #require(ImageCodec.downscaled(image, maxHeight: 150))
        #expect(small.height == 150)
        #expect(small.width == 200)
        #expect(near(gray(small, 150, 75), 255))
        let same = try #require(ImageCodec.downscaled(image, maxHeight: 300))
        #expect(same.width == 400 && same.height == 300)
        let larger = try #require(ImageCodec.downscaled(image, maxHeight: 1000))
        #expect(larger.width == 400 && larger.height == 300)
        #expect(ImageCodec.downscaled(image, maxHeight: 0) == nil)
    }

    /// 哈希只取决于像素：两次独立画出的同一幅画面相同，差一小块就不同，尺寸不同也不同。
    @Test func pixelHashIdentifiesIdenticalPixels() throws {
        let hash = try #require(ImageCodec.pixelHash(syntheticScreen()))
        #expect(hash.count == 32)
        #expect(ImageCodec.pixelHash(syntheticScreen()) == hash)
        #expect(ImageCodec.pixelHash(syntheticScreen(variant: 1)) != hash)
        #expect(ImageCodec.pixelHash(syntheticScreen(lines: 2)) != hash)
        #expect(ImageCodec.pixelHash(syntheticScreen(width: 401)) != hash)
    }
}

// MARK: - 写入

@Suite struct ImageWriteTests {
    @Test func storedImageReadsBackForTheOwner() async throws {
        try await withImageStore { store, dir in
            let outcome = try await store.add(0, id: "o-1", image: syntheticScreen())
            let blob = try #require(try await store.storedBlobs().first)
            #expect(outcome == .stored(blobId: blob.id, bytes: blob.bytes))
            #expect(blob.state == "none_needed")
            #expect(blob.version == 1)
            // 文件在 blobs/<UTC 日期>/ 下，名字是自己的格式。
            #expect(blobFiles(dir) == [blob.path])
            #expect(blob.path.hasPrefix("2026-10-19/b-"))
            #expect(blob.path.hasSuffix(".heic"))
            #expect(BlobDirectory.isValidRelativePath(blob.path))
            let size = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("blobs/\(blob.path)").path)[.size] as? Int
            #expect(size == blob.bytes)

            let state = try #require(try await store.imageState("o-1"))
            #expect(state.state == "stored")
            #expect(state.blob == blob.id)

            let read = try expectImage(try await store.observationImage(id: "o-1", as: .owner))
            #expect(read.masked == 0)
            #expect(read.image.width == 400 && read.image.height == 300)
            #expect(near(gray(read.image, 140, 19), 128))
            #expect(near(gray(read.image, 300, 150), 255))

            let stats = try await store.statistics()
            #expect(stats.images == 1)
            #expect(stats.imageBytes == Int64(blob.bytes))
            #expect(stats.observationsWithImage == 1)
            #expect(stats.withheldImages == 0)
        }
    }

    @Test func filesAndDirectoriesArePrivate() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            let blob = try #require(try await store.storedBlobs().first)
            let root = dir.appendingPathComponent("blobs")
            #expect(try permissions(root) == 0o700)
            #expect(try permissions(root.appendingPathComponent("2026-10-19")) == 0o700)
            #expect(try permissions(root.appendingPathComponent(blob.path)) == 0o600)
        }
    }

    /// 同屏去重：同一个面上与上一张已存的图像逐像素相同时复用它，不写文件。
    @Test func unchangedScreenReusesTheStoredImage() async throws {
        try await withImageStore { store, dir in
            let first = try await store.add(0, id: "o-1", image: syntheticScreen())
            guard case .stored(let blobId, _) = first else {
                Issue.record("expected stored")
                return
            }
            // 独立画出的同一幅画面。
            #expect(try await store.add(10, id: "o-2", image: syntheticScreen()) == .reused(blobId: blobId))
            #expect(try await store.add(20, id: "o-3", image: syntheticScreen()) == .reused(blobId: blobId))
            #expect(try await store.storedBlobs().count == 1)
            #expect(blobFiles(dir).count == 1)
            #expect(try await store.statistics().observationsWithImage == 3)
            #expect(near(gray(try expectImage(try await store.observationImage(id: "o-3", as: .owner)).image, 140, 19), 128))

            // 画面变了：新的一张。
            guard case .stored(let changed, _) = try await store.add(30, id: "o-4", image: syntheticScreen(variant: 1)) else {
                Issue.record("expected stored")
                return
            }
            #expect(changed != blobId)
            // 比的是"上一张"：变回去之后与更早的那张相同也另存一张。
            guard case .stored = try await store.add(40, id: "o-5", image: syntheticScreen()) else {
                Issue.record("expected stored")
                return
            }
            #expect(try await store.storedBlobs().count == 3)
            #expect(blobFiles(dir).count == 3)
        }
    }

    /// 去重以面为界：另一块显示器、另一个窗口上逐像素相同的画面各存各的。
    @Test func differentSurfacesDoNotShareImages() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "d1", image: syntheticScreen())
            guard case .stored = try await store.add(10, id: "d2", image: syntheticScreen(), { surface($0, id: $1, display: 2) }) else {
                Issue.record("another display must not reuse the image")
                return
            }
            guard case .stored(let window7, _) = try await store.add(20, id: "w7", image: syntheticScreen(), { surface($0, id: $1, scope: "window", window: 7) }) else {
                Issue.record("a window must not reuse the display's image")
                return
            }
            guard case .stored = try await store.add(30, id: "w8", image: syntheticScreen(), { surface($0, id: $1, scope: "window", window: 8) }) else {
                Issue.record("another window must not reuse the image")
                return
            }
            // 同一个窗口再来一次：复用。
            #expect(try await store.add(40, id: "w7b", image: syntheticScreen(), { surface($0, id: $1, scope: "window", window: 7) }) == .reused(blobId: window7))
            #expect(try await store.storedBlobs().count == 4)
            #expect(blobFiles(dir).count == 4)
        }
    }

    /// 哈希是脱敏之后的像素的：存下来的哈希就是这张已脱敏图像的。
    @Test func storedHashIsOfTheRedactedPixels() async throws {
        try await withImageStore { store, _ in
            let image = syntheticScreen()
            try await store.add(0, id: "o-1", image: image)
            #expect(try await store.storedBlobs().first?.hash == ImageCodec.pixelHash(image))
        }
    }

    /// 去重命中时，新图像的规则版本更高，说明按新规则处理的结果与已存的相同：已存的那张算作新版本。
    @Test func reuseCarriesTheNewerRedactionVersion() async throws {
        try await withImageStore { store, _ in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            _ = try await store.write(surface(10, id: "o-2"))
            guard case .reused = try await store.attachImage(redacted(syntheticScreen(), version: 3), to: "o-2") else {
                Issue.record("expected reuse")
                return
            }
            #expect(try await store.storedBlobs().first?.version == 3)
            #expect(try await store.imagesNeedingRedaction(below: 3).isEmpty)
        }
    }

    /// 脱敏失败：只记状态与原因，不产生任何文件。
    @Test func withheldImagesLeaveNoFile() async throws {
        try await withImageStore { store, dir in
            _ = try await store.write(surface(0, id: "o-1"))
            #expect(try await store.markImageWithheld(observationId: "o-1", reason: .unlocatedSecret))
            let state = try #require(try await store.imageState("o-1"))
            #expect(state.state == "withheld")
            #expect(state.reason == "unlocated_secret")
            #expect(state.blob == nil)
            #expect(blobFiles(dir).isEmpty)
            #expect(try await store.storedBlobs().isEmpty)
            #expect(try await store.statistics().withheldImages == 1)
            // 原因只告诉用户本人。
            #expect(isUnavailable(try await store.observationImage(id: "o-1", as: .owner), .withheld))
            #expect(isUnavailable(try await store.observationImage(id: "o-1", as: imageEngine), ImageUnavailable.none))
            // 已有结论：之后不能再附图，也不会被第二次标记改写。
            #expect(try await store.attachImage(redacted(syntheticScreen()), to: "o-1") == .alreadyResolved(state: "withheld"))
            #expect(try await store.markImageWithheld(observationId: "o-1", reason: .maskingFailed) == false)
            #expect(try await store.markImageWithheld(observationId: "missing", reason: .maskingFailed) == false)
            #expect(blobFiles(dir).isEmpty)
        }
    }

    @Test func attachingTwiceChangesNothing() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            #expect(try await store.attachImage(redacted(syntheticScreen(variant: 2)), to: "o-1") == .alreadyResolved(state: "stored"))
            #expect(try await store.storedBlobs().count == 1)
            #expect(blobFiles(dir).count == 1)
        }
    }

    /// 墓碑：落在用户已删除的时间段内的感知数据不附图；感知数据已不存在时同样不写。两种情况都不留文件。
    @Test func nothingIsWrittenInsideErasedRangesOrForMissingObservations() async throws {
        try await withImageStore { store, dir in
            #expect(try await store.attachImage(redacted(syntheticScreen()), to: "never-written") == .observationMissing)

            // 写入之后、附图之前，用户删除了这段时间。
            _ = try await store.write(surface(0, id: "o-1"))
            try await store.erase(from: at(-5), to: at(5))
            #expect(try await store.attachImage(redacted(syntheticScreen()), to: "o-1") == .observationMissing)

            // 墓碑覆盖、但行还在（正常流程里不会出现，这里直接造出来）：以墓碑为准。
            _ = try await store.write(surface(100, id: "o-2"))
            try await store.writer.write { db in
                try db.execute(
                    sql: "INSERT INTO tombstone (start_time, end_time, created_at) VALUES (?, ?, ?)",
                    arguments: [at(90).timeIntervalSince1970, at(110).timeIntervalSince1970, at(200).timeIntervalSince1970]
                )
            }
            #expect(try await store.attachImage(redacted(syntheticScreen()), to: "o-2") == .tombstoned)
            #expect(try await store.imageState("o-2")?.state == "none")

            #expect(blobFiles(dir).isEmpty)
            #expect(try await store.storedBlobs().isEmpty)
        }
    }

    /// 并发附图：不管谁先提交，每条感知数据都有图，文件与记录一一对应——编码期间情况变了而多写出来的文件不会留下。
    @Test func concurrentAttachesLeaveNoStrayFiles() async throws {
        try await withImageStore { store, dir in
            for index in 0..<8 { _ = try await store.write(surface(Double(index), id: "o-\(index)")) }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<8 {
                    group.addTask { try await store.attachImage(redacted(syntheticScreen(variant: index % 2)), to: "o-\(index)") }
                }
                try await group.waitForAll()
            }
            let blobs = try await store.storedBlobs()
            #expect((2...8).contains(blobs.count))
            #expect(blobFiles(dir) == blobs.map(\.path).sorted())
            #expect(try await store.statistics().observationsWithImage == 8)
            for index in 0..<8 {
                #expect(try expectImage(try await store.observationImage(id: "o-\(index)", as: .owner)).masked == 0)
            }
            #expect(try await store.sweepBlobs(now: Date().addingTimeInterval(3600)) == BlobSweepReport())
        }
    }

    /// 内存数据库没有图像目录：明确地不保存，其余接口照常工作。
    @Test func inMemoryDatabaseHasNoBlobStore() async throws {
        let store = try AmaiDatabase.inMemory()
        _ = try await store.write(surface(0, id: "o-1"))
        #expect(try await store.attachImage(redacted(syntheticScreen()), to: "o-1") == .noBlobStore)
        #expect(isUnavailable(try await store.observationImage(id: "o-1", as: .owner), ImageUnavailable.none))
        #expect(try await store.sweepBlobs() == BlobSweepReport())
        #expect(try await store.purgeImages(olderThan: at(100)) == ImagePurgeOutcome())
        #expect(try await store.replaceImage(blobId: 1, with: redacted(syntheticScreen())) == .noBlobStore)
        try await store.erase(from: at(-1), to: at(1))
        #expect(try await store.statistics().images == 0)
    }

    /// 从上一个版本的数据库升级：已有的感知数据没有图像，之后可以正常附图。
    @Test func upgradingFromTheDerivedSchemaAddsImageSupport() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let old = try AmaiDatabase(directory: dir, migratingUpTo: "v2-derived")
            _ = try await old.write(surface(0, id: "o-1"))
        }
        let store = try AmaiDatabase(directory: dir)
        #expect(try await store.imageState("o-1")?.state == "none")
        #expect(isUnavailable(try await store.observationImage(id: "o-1", as: .owner), ImageUnavailable.none))
        guard case .stored = try await store.attachImage(redacted(syntheticScreen()), to: "o-1") else {
            Issue.record("expected stored")
            return
        }
        #expect(try await store.integrityProblems().isEmpty)
        #expect(try await store.observation(id: "o-1", as: .owner)?.text == "第一行\n第二行\n第三行")
    }
}

// MARK: - 按访问主体读取

@Suite struct ImageAccessTests {
    /// L4 的内容块对 Amai 自己的引擎也不可见：读图时涂黑，其余像素与用户本人看到的一样；落盘的文件不变。
    @Test func engineGetsL4BlocksBlackedOut() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen()) { surface($0, id: $1, levels: [nil, .cloudProhibited, nil]) }
            let file = dir.appendingPathComponent("blobs/\(try #require(try await store.storedBlobs().first).path)")
            let before = try Data(contentsOf: file)

            let owner = try expectImage(try await store.observationImage(id: "o-1", as: .owner))
            #expect(owner.masked == 0)
            #expect(near(gray(owner.image, 140, 19), 128))

            let engine = try expectImage(try await store.observationImage(id: "o-1", as: imageEngine))
            #expect(engine.masked == 1)
            // 第二行（y 15–24）整条是纯黑。
            for x in [41, 140, 239] {
                for y in [15, 19, 23] { #expect(gray(engine.image, x, y) == 0) }
            }
            // 其余位置与用户本人看到的一致：上下两行、空白处、右侧。
            for (x, y) in [(140, 4), (140, 34), (300, 19), (140, 150), (20, 19), (399, 299)] {
                #expect(near(gray(engine.image, x, y), gray(owner.image, x, y), tolerance: 2))
            }
            #expect(near(gray(engine.image, 140, 4), 128))
            #expect(near(gray(engine.image, 140, 34), 128))

            // 遮挡是读取时生成的。
            #expect(try Data(contentsOf: file) == before)
            #expect(near(gray(try expectImage(try await store.observationImage(id: "o-1", as: .owner)).image, 140, 19), 128))
        }
    }

    /// 辅助功能的内容块在图上定不了位：主体看不到的辅助功能内容（这里是 L4）让整张图被拒绝；看得到的不影响。
    @Test func hiddenAccessibilityContentDeniesTheImage() async throws {
        try await withImageStore { store, _ in
            // 文字各不相同：同一个上下文里文字与位置相同的内容块会被复用（连同它的等级）。
            func withAX(_ t: TimeInterval, _ id: String, axLevel: PrivacyLevel?) -> CaptureWrite {
                var write = surface(t, id: id, scope: "window", window: 7)
                write.observations[0].axBlocks = [BlockWrite(
                    text: "输入框说明 \(id)", box: OCRBox(x: 0.1, y: 0.1, width: 0.2, height: 0.05),
                    privacy: axLevel.map { PrivacyVerdict(level: $0, basis: .auto(version: "test")) }, cloudCheck: "test"
                )]
                write.observations[0].axState = "fresh"
                return write
            }
            try await store.add(0, id: "hidden", image: syntheticScreen()) { t, id in withAX(t, id, axLevel: .cloudProhibited) }
            try await store.add(10, id: "visible", image: syntheticScreen(variant: 1)) { t, id in withAX(t, id, axLevel: .personal) }
            #expect(isDenied(try await store.observationImage(id: "hidden", as: imageEngine), .unlocatedContent))
            #expect(try expectImage(try await store.observationImage(id: "visible", as: imageEngine)).masked == 0)
            #expect(try expectImage(try await store.observationImage(id: "hidden", as: .owner)).masked == 0)
        }
    }

    /// 图像整体的等级取应用与标题等级中较高的一个：其中一个是 L4，引擎就取不到整张图。未分类对引擎是允许的。
    @Test func engineIsDeniedWhenTheAppOrTitleIsL4() async throws {
        try await withImageStore { store, _ in
            try await store.add(0, id: "app", image: syntheticScreen()) { surface($0, id: $1, app: "A", appLevel: .cloudProhibited) }
            // 应用未分类、标题是 L4：L4 压过未分类。
            try await store.add(10, id: "title", image: syntheticScreen(variant: 1)) { surface($0, id: $1, app: "B", title: "保险箱", titleLevel: .cloudProhibited) }
            try await store.add(20, id: "plain", image: syntheticScreen(variant: 2)) { surface($0, id: $1, app: "C", title: "笔记", titleLevel: nil) }
            // 这两条的文字对引擎是可见的：被拒绝的只是图像。
            #expect(try await store.observation(id: "app", as: imageEngine)?.blocks.count == 3)
            #expect(try await store.observation(id: "title", as: imageEngine)?.blocks.count == 3)
            #expect(isDenied(try await store.observationImage(id: "app", as: imageEngine), .imageLevel))
            #expect(isDenied(try await store.observationImage(id: "title", as: imageEngine), .imageLevel))
            #expect(try expectImage(try await store.observationImage(id: "plain", as: imageEngine)).masked == 0)
            // 用户本人不受影响。
            #expect(try expectImage(try await store.observationImage(id: "app", as: .owner)).masked == 0)
        }
    }

    /// 云端引擎：没被选为引擎时读不到；被选为引擎但没有图像授权时取不到图；有图像授权时与本机引擎一样遮掉 L4。
    @Test func cloudEngineNeedsTheSeparateImageGrant() async throws {
        try await withImageStore { store, _ in
            try await store.add(0, id: "o-1", image: syntheticScreen()) { surface($0, id: $1, levels: [nil, .cloudProhibited, nil]) }
            let cloud = AccessPrincipal.cloudEngine("anthropic")
            await #expect(throws: StoreError.self) { _ = try await store.observationImage(id: "o-1", as: cloud) }

            try await store.authorizeCloudEngine("anthropic")
            #expect(isDenied(try await store.observationImage(id: "o-1", as: cloud), .imagesNotAuthorized))
            // 文字照常可读：图像是独立的授权。
            #expect(try await store.observation(id: "o-1", as: cloud)?.blocks.count == 2)

            try await store.authorizeCloudEngine("anthropic", allowsImages: true)
            let image = try expectImage(try await store.observationImage(id: "o-1", as: cloud))
            #expect(image.masked == 1)
            #expect(gray(image.image, 140, 19) == 0)
            #expect(near(gray(image.image, 140, 4), 128))
        }
    }

    /// 下游 Agent：没有授权时明确拒绝；有文字授权、没有图像授权时取不到图——无论这条感知数据存不存在。
    @Test func downstreamAgentNeedsBothGrants() async throws {
        try await withImageStore { store, _ in
            try await store.add(0, id: "o-1", image: syntheticScreen()) { surface($0, id: $1, levels: [.shareable, .personal, .personal], appLevel: .personal) }
            await #expect(throws: StoreError.accessDenied(principal: "external:mcp:test", scope: "observation")) {
                _ = try await store.observationImage(id: "o-1", as: imageAgent)
            }
            await #expect(throws: StoreError.accessDenied(principal: "external:mcp:test", scope: "observation")) {
                _ = try await store.observationImage(id: "missing", as: imageAgent)
            }

            try await store.setGrant(principal: imageAgent, scope: .observation, maxLevel: .personal)
            #expect(isDenied(try await store.observationImage(id: "o-1", as: imageAgent), .imagesNotAuthorized))
            #expect(isDenied(try await store.observationImage(id: "missing", as: imageAgent), .imagesNotAuthorized))
            #expect(try await store.observation(id: "o-1", as: imageAgent)?.blocks.count == 3)

            // 别的范围的图像授权不算数。
            try await store.setGrant(principal: imageAgent, scope: .activity, maxLevel: .personal, allowsImages: true)
            #expect(isDenied(try await store.observationImage(id: "o-1", as: imageAgent), .imagesNotAuthorized))

            try await store.setGrant(principal: imageAgent, scope: .observation, maxLevel: .personal, allowsImages: true)
            let image = try expectImage(try await store.observationImage(id: "o-1", as: imageAgent))
            #expect(image.masked == 0)
            #expect(near(gray(image.image, 140, 19), 128))
        }
    }

    /// 有图像授权的下游 Agent：超出上限的块、未分类的块涂黑，看得到的块原样。
    @Test func downstreamAgentGetsHiddenBlocksBlackedOut() async throws {
        try await withImageStore { store, _ in
            try await store.setGrant(principal: imageAgent, scope: .observation, maxLevel: .personal, allowsImages: true)
            try await store.add(0, id: "o-1", image: syntheticScreen()) { surface($0, id: $1, levels: [.personal, .sensitive, nil], appLevel: .shareable) }
            let image = try expectImage(try await store.observationImage(id: "o-1", as: imageAgent))
            #expect(image.masked == 2)
            #expect(near(gray(image.image, 140, 4), 128))
            #expect(gray(image.image, 140, 19) == 0)
            #expect(gray(image.image, 140, 34) == 0)
            #expect(near(gray(image.image, 300, 19), 255))
            // 文字接口给出的是同一个划分。
            #expect(try await store.observation(id: "o-1", as: imageAgent)?.text == "第一行")

            // 上限提高到 L2（需要额外确认）：第二行露出来，未分类的仍然遮着。
            try await store.setGrant(principal: imageAgent, scope: .observation, maxLevel: .sensitive, sensitiveConfirmed: true, allowsImages: true)
            let wider = try expectImage(try await store.observationImage(id: "o-1", as: imageAgent))
            #expect(wider.masked == 1)
            #expect(near(gray(wider.image, 140, 19), 128))
            #expect(gray(wider.image, 140, 34) == 0)
        }
    }

    /// 图像整体（内容块之外的像素）的等级：应用或标题未分类、或超出上限时，下游 Agent 取不到整张图。
    @Test func downstreamAgentIsDeniedWhenTheImageLevelIsUnknownOrTooHigh() async throws {
        try await withImageStore { store, _ in
            try await store.setGrant(principal: imageAgent, scope: .observation, maxLevel: .personal, allowsImages: true)
            let visible: [PrivacyLevel?] = [.personal, .personal, .personal]
            try await store.add(0, id: "app-unclassified", image: syntheticScreen()) { surface($0, id: $1, app: "A", levels: visible, appLevel: nil) }
            try await store.add(10, id: "app-high", image: syntheticScreen(variant: 1)) { surface($0, id: $1, app: "B", levels: visible, appLevel: .sensitive) }
            try await store.add(20, id: "title-unclassified", image: syntheticScreen(variant: 2)) {
                surface($0, id: $1, app: "C", levels: visible, appLevel: .personal, title: "某个标题", titleLevel: nil)
            }
            try await store.add(30, id: "title-high", image: syntheticScreen(variant: 3)) {
                surface($0, id: $1, app: "D", levels: visible, appLevel: .shareable, title: "体检报告", titleLevel: .sensitive)
            }
            try await store.add(40, id: "ok", image: syntheticScreen(variant: 4)) {
                surface($0, id: $1, app: "E", levels: visible, appLevel: .shareable, title: "购物清单", titleLevel: .personal)
            }
            // 每条的文字本身都是可见的：被拒绝只因为图像整体的等级。
            for id in ["app-high", "title-unclassified", "title-high", "ok"] {
                #expect(try await store.observation(id: id, as: imageAgent)?.blocks.count == 3, "\(id)")
            }
            for id in ["app-unclassified", "app-high", "title-unclassified", "title-high"] {
                #expect(isDenied(try await store.observationImage(id: id, as: imageAgent), .imageLevel), "\(id)")
            }
            #expect(try expectImage(try await store.observationImage(id: "ok", as: imageAgent)).masked == 0)
        }
    }

    /// 要遮的内容没有坐标：遮不掉，拒绝整张（对下游 Agent 是未分类或超限的块，对引擎是 L4 的块）。
    /// 没有需要遮的内容时，坐标不全不影响。
    @Test func contentThatCannotBeLocatedDeniesTheWholeImage() async throws {
        try await withImageStore { store, _ in
            try await store.setGrant(principal: imageAgent, scope: .observation, maxLevel: .personal, allowsImages: true)
            try await store.add(0, id: "unclassified", image: syntheticScreen()) {
                surface($0, id: $1, app: "A", levels: [.personal, nil, .personal], boxes: false, appLevel: .personal)
            }
            try await store.add(10, id: "too-high", image: syntheticScreen(variant: 1)) {
                surface($0, id: $1, app: "B", levels: [.personal, .sensitive, .personal], boxes: false, appLevel: .personal)
            }
            try await store.add(20, id: "l4", image: syntheticScreen(variant: 2)) {
                surface($0, id: $1, app: "C", levels: [.personal, .cloudProhibited, .personal], boxes: false, appLevel: .personal)
            }
            try await store.add(30, id: "all-visible", image: syntheticScreen(variant: 3)) {
                surface($0, id: $1, app: "D", levels: [.personal, .personal, .shareable], boxes: false, appLevel: .personal)
            }
            #expect(isDenied(try await store.observationImage(id: "unclassified", as: imageAgent), .incompleteLayout))
            #expect(isDenied(try await store.observationImage(id: "too-high", as: imageAgent), .incompleteLayout))
            #expect(isDenied(try await store.observationImage(id: "l4", as: imageAgent), .incompleteLayout))
            #expect(isDenied(try await store.observationImage(id: "l4", as: imageEngine), .incompleteLayout))
            // 引擎看得到未分类与 L2：没有要遮的。
            #expect(try expectImage(try await store.observationImage(id: "unclassified", as: imageEngine)).masked == 0)
            #expect(try expectImage(try await store.observationImage(id: "too-high", as: imageEngine)).masked == 0)
            #expect(try expectImage(try await store.observationImage(id: "all-visible", as: imageAgent)).masked == 0)
            // 用户本人总是拿到原图。
            #expect(try expectImage(try await store.observationImage(id: "l4", as: .owner)).masked == 0)
        }
    }

    /// 文字被存储上限截断：图上有不在内容块里的文字，按坐标不完整处理。
    @Test func truncatedTextCountsAsIncompleteLayout() async throws {
        try await withImageStore { store, _ in
            try await store.add(0, id: "o-1", image: syntheticScreen()) { surface($0, id: $1, levels: [nil, .cloudProhibited, nil], truncated: true) }
            #expect(isDenied(try await store.observationImage(id: "o-1", as: imageEngine), .incompleteLayout))
            #expect(try expectImage(try await store.observationImage(id: "o-1", as: .owner)).masked == 0)
        }
    }

    /// 没有文字识别结果的图像：上面有什么没人检查过，只有用户本人取得到。
    @Test func imagesWithoutRecognizedTextAreOwnerOnly() async throws {
        try await withImageStore { store, _ in
            try await store.setGrant(principal: imageAgent, scope: .observation, maxLevel: .personal, allowsImages: true)
            try await store.add(0, id: "failed", image: syntheticScreen()) { surface($0, id: $1, text: nil, appLevel: .shareable, ocrState: "failed") }
            try await store.add(10, id: "skipped", image: syntheticScreen(variant: 1)) { surface($0, id: $1, text: nil, appLevel: .shareable, ocrState: "skipped:backlog") }
            try await store.add(20, id: "empty", image: syntheticScreen(lines: 0)) { surface($0, id: $1, text: nil, appLevel: .shareable) }
            for id in ["failed", "skipped"] {
                #expect(isDenied(try await store.observationImage(id: id, as: imageEngine), .textUnavailable))
                #expect(isDenied(try await store.observationImage(id: id, as: imageAgent), .textUnavailable))
                #expect(try expectImage(try await store.observationImage(id: id, as: .owner)).masked == 0)
            }
            // 识别过、确实没有文字：可以提供。
            #expect(try expectImage(try await store.observationImage(id: "empty", as: imageEngine)).masked == 0)
            #expect(try expectImage(try await store.observationImage(id: "empty", as: imageAgent)).masked == 0)
        }
    }

    /// "看不到"与"不存在"对下游 Agent 不可区分：没有任何可见内容的感知数据，取图的结果与不存在的 id 相同。
    /// 被拒绝的主体也不知道图像在不在。
    @Test func invisibleObservationsLookLikeMissingOnes() async throws {
        try await withImageStore { store, _ in
            try await store.setGrant(principal: imageAgent, scope: .observation, maxLevel: .personal, allowsImages: true)
            try await store.add(0, id: "hidden", image: syntheticScreen()) {
                surface($0, id: $1, levels: [.restricted, .restricted, .restricted], appLevel: .restricted)
            }
            #expect(try await store.observationImage(id: "hidden", as: imageAgent) == nil)
            #expect(try await store.observationImage(id: "missing", as: imageAgent) == nil)
            #expect(try await store.observation(id: "hidden", as: imageAgent) == nil)
            #expect(try await store.observationImage(id: "missing", as: .owner) == nil)

            // 应用可见、图像整体等级不允许：拒绝的理由与图像是否存在无关。
            _ = try await store.write(surface(10, id: "no-image", app: "B", levels: [.personal, .personal, .personal], appLevel: .sensitive))
            try await store.add(20, id: "has-image", image: syntheticScreen(variant: 1)) {
                surface($0, id: $1, app: "B", levels: [.personal, .personal, .personal], appLevel: .sensitive)
            }
            #expect(isDenied(try await store.observationImage(id: "no-image", as: imageAgent), .imageLevel))
            #expect(isDenied(try await store.observationImage(id: "has-image", as: imageAgent), .imageLevel))
        }
    }

    /// 图像披露了什么：图像整体（应用、标题）的等级，加上没被涂黑的内容块的等级。被涂黑的不算。
    @Test func disclosureCoversTheImageLevelAndUnmaskedBlocks() async throws {
        try await withImageStore { store, _ in
            try await store.setGrant(principal: imageAgent, scope: .observation, maxLevel: .personal, allowsImages: true)
            try await store.add(0, id: "o-1", image: syntheticScreen()) {
                surface($0, id: $1, levels: [.shareable, .sensitive, .cloudProhibited], appLevel: .personal)
            }
            #expect(disclosure(try await store.observationImage(id: "o-1", as: imageAgent)) == Disclosure(maxLevel: .personal))
            #expect(disclosure(try await store.observationImage(id: "o-1", as: imageEngine)) == Disclosure(maxLevel: .sensitive))
            #expect(disclosure(try await store.observationImage(id: "o-1", as: .owner)) == Disclosure(maxLevel: .cloudProhibited))
            // 与文字接口是同一个口径。
            #expect(try await store.observation(id: "o-1", as: imageEngine)?.disclosure == Disclosure(maxLevel: .sensitive))

            // 应用未分类：引擎拿到的图像披露了未分类的内容。
            try await store.add(10, id: "o-2", image: syntheticScreen(variant: 1)) { surface($0, id: $1, app: "B", levels: [.personal, .personal, .personal]) }
            #expect(disclosure(try await store.observationImage(id: "o-2", as: imageEngine)) == Disclosure(maxLevel: .personal, includesUnclassified: true))
        }
    }

    @Test func maxHeightScalesTheResultAfterMasking() async throws {
        try await withImageStore { store, _ in
            try await store.add(0, id: "o-1", image: syntheticScreen()) { surface($0, id: $1, levels: [nil, .cloudProhibited, nil]) }
            let small = try expectImage(try await store.observationImage(id: "o-1", as: imageEngine, maxHeight: 150))
            #expect(small.image.height == 150 && small.image.width == 200)
            #expect(small.masked == 1)
            // 第二行在缩小后的图上是 y 7.5–12：中间是黑的。
            #expect(gray(small.image, 70, 9) < 8)
            #expect(near(gray(small.image, 150, 75), 255))
            let full = try expectImage(try await store.observationImage(id: "o-1", as: .owner, maxHeight: 2000))
            #expect(full.image.height == 300)
        }
    }

    @Test func imageBaseLevelTakesTheHigherOfAppAndTitle() {
        #expect(AmaiDatabase.imageBaseLevel(appLevel: 1, titleLevel: nil, hasTitle: false) == .personal)
        #expect(AmaiDatabase.imageBaseLevel(appLevel: 1, titleLevel: 2, hasTitle: true) == .sensitive)
        #expect(AmaiDatabase.imageBaseLevel(appLevel: 3, titleLevel: 0, hasTitle: true) == .restricted)
        #expect(AmaiDatabase.imageBaseLevel(appLevel: nil, titleLevel: 0, hasTitle: true) == nil)
        #expect(AmaiDatabase.imageBaseLevel(appLevel: 1, titleLevel: nil, hasTitle: true) == nil)
        #expect(AmaiDatabase.imageBaseLevel(appLevel: nil, titleLevel: nil, hasTitle: false) == nil)
        // L4 压过未分类：未分类对引擎是放行的，L4 不是。
        #expect(AmaiDatabase.imageBaseLevel(appLevel: nil, titleLevel: 4, hasTitle: true) == .cloudProhibited)
        #expect(AmaiDatabase.imageBaseLevel(appLevel: 4, titleLevel: nil, hasTitle: true) == .cloudProhibited)
        // 没有标题时，标题列里的值不参与。
        #expect(AmaiDatabase.imageBaseLevel(appLevel: 0, titleLevel: 4, hasTitle: false) == .shareable)
        // 认不得的等级值不当成未分类（未分类对引擎是放行的）。
        #expect(AmaiDatabase.imageBaseLevel(appLevel: 9, titleLevel: nil, hasTitle: false) == .cloudProhibited)
    }
}

// MARK: - 生命周期

@Suite struct ImageLifecycleTests {
    /// 用户删除：范围内的感知数据的图像，行与文件都消失；范围外的不动。
    @Test func eraseRemovesImageRowsAndFiles() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "keep", image: syntheticScreen())
            try await store.add(100, id: "gone", image: syntheticScreen(variant: 1))
            let blobs = try await store.storedBlobs()
            #expect(blobs.count == 2)

            try await store.erase(from: at(50), to: at(150))
            #expect(try await store.storedBlobs() == [blobs[0]])
            #expect(blobFiles(dir) == [blobs[0].path])
            #expect(try await store.rowCount("blob_trash") == 0)
            #expect(try await store.observationImage(id: "gone", as: .owner) == nil)
            #expect(try expectImage(try await store.observationImage(id: "keep", as: .owner)).masked == 0)
            let stats = try await store.statistics()
            #expect(stats.images == 1)
            #expect(stats.observationsWithImage == 1)
            // 清扫没有剩下的事可做。
            #expect(try await store.sweepBlobs(now: Date().addingTimeInterval(3600)) == BlobSweepReport())
        }
    }

    /// 去重后被范围外的感知数据引用的图像保留；最后一个引用被删除时才消失。
    @Test func imageSharedWithObservationsOutsideTheRangeSurvives() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "first", image: syntheticScreen())
            #expect(try await store.add(100, id: "second", image: syntheticScreen()) == .reused(blobId: try #require(try await store.storedBlobs().first).id))
            let blob = try #require(try await store.storedBlobs().first)

            try await store.erase(from: at(50), to: at(150))
            #expect(try await store.storedBlobs() == [blob])
            #expect(blobFiles(dir) == [blob.path])
            #expect(near(gray(try expectImage(try await store.observationImage(id: "first", as: .owner)).image, 140, 19), 128))

            try await store.erase(from: at(-10), to: at(10))
            #expect(try await store.storedBlobs().isEmpty)
            #expect(blobFiles(dir).isEmpty)
            #expect(try await store.rowCount("blob_trash") == 0)
        }
    }

    /// 删除前的预览在事务里做完再回滚：图像的行与文件都不受影响，待删清单里也不留东西。
    @Test func erasePreviewLeavesImagesUntouched() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            let blobs = try await store.storedBlobs()
            _ = try await store.previewErase(from: at(-10), to: at(10), as: .owner)
            #expect(try await store.storedBlobs() == blobs)
            #expect(blobFiles(dir) == [blobs[0].path])
            #expect(try await store.rowCount("blob_trash") == 0)
            #expect(try await store.imageState("o-1")?.state == "stored")
        }
    }

    /// 图像保留期限：只删图像。感知数据、文字、检索都不变；仍被期限内的数据引用的图像保留。
    @Test func purgeImagesOnlyTouchesImages() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "old", image: syntheticScreen())
            try await store.add(10, id: "old-shared", image: syntheticScreen(variant: 1))
            #expect(try await store.add(100, id: "new-shared", image: syntheticScreen(variant: 1), { surface($0, id: $1) }) != .observationMissing)
            try await store.add(110, id: "new", image: syntheticScreen(variant: 2))
            _ = try await store.write(surface(20, id: "old-withheld"))
            try await store.markImageWithheld(observationId: "old-withheld", reason: .maskingFailed)
            let before = try await store.storedBlobs()
            #expect(before.count == 3)
            let textBefore = try await store.statistics()

            let outcome = try await store.purgeImages(olderThan: at(50))
            #expect(outcome.observations == 2)
            #expect(outcome.images == 1)
            #expect(outcome.bytes == Int64(before[0].bytes))
            #expect(outcome.filesNotRemoved == 0)

            #expect(try await store.storedBlobs() == Array(before.dropFirst()))
            #expect(blobFiles(dir) == before.dropFirst().map(\.path).sorted())
            #expect(isUnavailable(try await store.observationImage(id: "old", as: .owner), .expired))
            #expect(isUnavailable(try await store.observationImage(id: "old-shared", as: .owner), .expired))
            #expect(isUnavailable(try await store.observationImage(id: "old-withheld", as: .owner), .withheld))
            #expect(try expectImage(try await store.observationImage(id: "new-shared", as: .owner)).masked == 0)
            #expect(try expectImage(try await store.observationImage(id: "new", as: .owner)).masked == 0)

            // 文字一点没动。
            let after = try await store.statistics()
            #expect(after.observations == textBefore.observations)
            #expect(after.blocks == textBefore.blocks)
            #expect(after.contents == textBefore.contents)
            #expect(after.captures == textBefore.captures)
            #expect(after.images == 2)
            #expect(after.expiredImages == 2)
            #expect(after.observationsWithImage == 2)
            #expect(after.withheldImages == 1)
            #expect(try await store.observation(id: "old", as: .owner)?.text == "第一行\n第二行\n第三行")
            #expect(try await search(store) { $0.keywords = "第二行" }.isEmpty == false)
            #expect(try await store.tombstoneCount() == 0)

            // 已过期的不能再附图，再清一次也没有可做的。
            #expect(try await store.attachImage(redacted(syntheticScreen()), to: "old") == .alreadyResolved(state: "expired"))
            #expect(try await store.purgeImages(olderThan: at(50)) == ImagePurgeOutcome())
        }
    }

    /// 文本到期删除感知数据时，它的图像一并删除。
    @Test func textExpiryRemovesTheImagesOfExpiredObservations() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "old", image: syntheticScreen())
            try await store.add(100, id: "new", image: syntheticScreen(variant: 1))
            let blobs = try await store.storedBlobs()
            let outcome = try await store.purgeObservations(before: at(50))
            #expect(outcome.observations == 1)
            #expect(try await store.storedBlobs() == [blobs[1]])
            #expect(blobFiles(dir) == [blobs[1].path])
            #expect(try await store.rowCount("blob_trash") == 0)
        }
    }
}

// MARK: - 清扫

@Suite struct BlobSweepTests {
    private let later = Date().addingTimeInterval(3600)

    private func write(_ url: URL, _ text: String = "x") throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// 无主文件（写文件之后、提交之前崩溃留下的）与写到一半的临时文件被删除；记录在的文件不动。
    @Test func orphansAndStaleTemporaryFilesAreRemoved() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            let blob = try #require(try await store.storedBlobs().first)
            let day = dir.appendingPathComponent("blobs/2026-10-19")
            let orphan = day.appendingPathComponent("b-\(String(repeating: "a", count: 32)).heic")
            let temporary = day.appendingPathComponent("b-\(String(repeating: "b", count: 32)).heic.tmp")
            let otherDay = dir.appendingPathComponent("blobs/2026-01-02/b-\(String(repeating: "c", count: 32)).heic")
            try write(orphan)
            try write(temporary)
            try write(otherDay)

            // 刚写的文件可能正在等事务提交：不动。
            let cautious = try await store.sweepBlobs()
            #expect(cautious.recentFilesSkipped == 3)
            #expect(cautious.orphanFiles == 0 && cautious.staleTemporaryFiles == 0)
            #expect(exists(orphan) && exists(temporary) && exists(otherDay))

            let report = try await store.sweepBlobs(now: later)
            #expect(report.orphanFiles == 2)
            #expect(report.staleTemporaryFiles == 1)
            #expect(report.missingFiles == 0)
            #expect(report.unrecognizedEntries == 0)
            #expect(report.failedRemovals == 0)
            #expect(blobFiles(dir) == [blob.path])
            // 清空了的日期目录被移走，有文件的留着。
            #expect(!exists(otherDay.deletingLastPathComponent()))
            #expect(exists(day))
            #expect(try expectImage(try await store.observationImage(id: "o-1", as: .owner)).masked == 0)
        }
    }

    /// 清扫只碰图像目录里自己格式的文件。目录里别的东西、目录之外的文件、符号链接指向的文件，永远不删。
    @Test func nothingOutsideItsOwnFilesIsEverRemoved() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            let blobs = dir.appendingPathComponent("blobs")
            let day = blobs.appendingPathComponent("2026-10-19")
            let hex = String(repeating: "d", count: 32)
            let outside = [
                // 图像目录之外。
                dir.appendingPathComponent("backups/b-\(hex).heic"),
                dir.appendingPathComponent("b-\(hex).heic"),
                dir.appendingPathComponent("notes.txt"),
            ]
            let foreign = [
                // 图像目录里、但不是这里写的。
                blobs.appendingPathComponent("b-\(hex).heic"),
                blobs.appendingPathComponent("README.txt"),
                blobs.appendingPathComponent("not-a-day/b-\(hex).heic"),
                blobs.appendingPathComponent("2026-10-19x/b-\(hex).heic"),
                day.appendingPathComponent("photo.heic"),
                day.appendingPathComponent("b-\(hex).txt"),
                day.appendingPathComponent("b-\(String(repeating: "D", count: 32)).heic"),
                day.appendingPathComponent("b-\(hex.dropLast()).heic"),
                day.appendingPathComponent("b-\(hex).heic.bak"),
                day.appendingPathComponent("x.tmp"),
                // 日期目录里的子目录：不递归。
                day.appendingPathComponent("nested/b-\(hex).heic"),
                day.appendingPathComponent("b-\(String(repeating: "e", count: 32)).heic/inner.txt"),
            ]
            for url in outside + foreign { try write(url, "keep me") }
            // 名字合格、其实是指向目录之外的符号链接：不跟过去，也不删。
            let target = dir.appendingPathComponent("precious.txt")
            try write(target, "precious")
            let link = day.appendingPathComponent("b-\(String(repeating: "f", count: 32)).heic")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            // 名字像日期的符号链接目录。
            let linkedDay = blobs.appendingPathComponent("2026-02-03")
            try FileManager.default.createSymbolicLink(at: linkedDay, withDestinationURL: dir.appendingPathComponent("backups"))
            let database = dir.appendingPathComponent(AmaiDatabase.databaseFileName)

            let report = try await store.sweepBlobs(now: later, minimumAge: 0)
            #expect(report.orphanFiles == 0)
            #expect(report.staleTemporaryFiles == 0)
            // blobs 下 5 项（两个文件、两个目录、一个符号链接）+ 日期目录下 9 项（六个文件、两个目录、一个符号链接）。
            #expect(report.unrecognizedEntries == 14)
            for url in outside + foreign + [target, database] { #expect(exists(url), "\(url.lastPathComponent)") }
            #expect(try String(contentsOf: target, encoding: .utf8) == "precious")
            #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil)
            #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: linkedDay.path)) != nil)
            #expect(try await store.storedBlobs().count == 1)
            #expect(try expectImage(try await store.observationImage(id: "o-1", as: .owner)).masked == 0)
        }
    }

    /// 图像目录被换成了指向别处的符号链接：不往里写，也不清扫那里的任何东西。
    @Test func symlinkedBlobRootIsNeverWrittenOrSwept() async throws {
        try await withImageStore { store, dir in
            let elsewhere = dir.appendingPathComponent("elsewhere")
            let victim = elsewhere.appendingPathComponent("2026-10-19/b-\(String(repeating: "a", count: 32)).heic")
            try write(victim, "not ours")
            try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("blobs"), withDestinationURL: elsewhere)

            _ = try await store.write(surface(0, id: "o-1"))
            await #expect(throws: ImageStoreError.self) { try await store.attachImage(redacted(syntheticScreen()), to: "o-1") }
            #expect(try await store.imageState("o-1")?.state == "none")
            #expect(try await store.storedBlobs().isEmpty)

            try await store.writer.write { db in
                try db.execute(sql: "INSERT INTO blob_trash (path) VALUES (?)", arguments: ["2026-10-19/b-\(String(repeating: "a", count: 32)).heic"])
            }
            let report = try await store.sweepBlobs(now: later, minimumAge: 0)
            #expect(report.orphanFiles == 0)
            // 待删清单里的那一项没有被当成"已经删了"：如实报告没删掉，留着下次再试。
            #expect(report.trashedFiles == 0)
            #expect(report.failedRemovals == 1)
            #expect(try await store.rowCount("blob_trash") == 1)
            #expect(exists(victim))
            #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.appendingPathComponent("2026-10-19").path).count == 1)
        }
    }

    /// 记录还在、文件没了：读取如实报告；清扫把引用它的感知数据改成已过期并删除记录。
    @Test func missingFilesAreReportedAndRepaired() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            try await store.add(10, id: "o-2", image: syntheticScreen())
            try await store.add(20, id: "o-3", image: syntheticScreen(variant: 1))
            let blobs = try await store.storedBlobs()
            #expect(blobs.count == 2)
            try FileManager.default.removeItem(at: dir.appendingPathComponent("blobs/\(blobs[0].path)"))

            #expect(isUnavailable(try await store.observationImage(id: "o-1", as: .owner), .fileMissing))
            #expect(isUnavailable(try await store.observationImage(id: "o-2", as: imageEngine), .fileMissing))

            let report = try await store.sweepBlobs()
            #expect(report.missingFiles == 1)
            #expect(report.expiredObservations == 2)
            #expect(report.orphanFiles == 0)
            #expect(try await store.storedBlobs() == [blobs[1]])
            #expect(try await store.rowCount("blob_trash") == 0)
            #expect(isUnavailable(try await store.observationImage(id: "o-1", as: .owner), .expired))
            #expect(isUnavailable(try await store.observationImage(id: "o-2", as: .owner), .expired))
            #expect(try expectImage(try await store.observationImage(id: "o-3", as: .owner)).masked == 0)
            // 文字不受影响。
            #expect(try await store.observation(id: "o-1", as: .owner)?.blocks.count == 3)
            #expect(try await store.sweepBlobs(now: later) == BlobSweepReport())
        }
    }

    /// 文件在、内容坏了：读取如实报告，不崩溃。
    @Test func corruptFilesAreReportedAsUnreadable() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            let blob = try #require(try await store.storedBlobs().first)
            try Data("garbage".utf8).write(to: dir.appendingPathComponent("blobs/\(blob.path)"))
            #expect(isUnavailable(try await store.observationImage(id: "o-1", as: .owner), .unreadable))
            #expect(try await store.storedImage(blobId: blob.id) == nil)
        }
    }

    /// 行已删除、文件还没删时崩溃：待删清单还在，清扫接着删（不必等文件"够旧"）。
    /// 清单里不合格式的路径不会被拿去删任何东西。
    @Test func trashListSurvivesACrashAndRejectsForeignPaths() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            let blob = try #require(try await store.storedBlobs().first)
            let file = dir.appendingPathComponent("blobs/\(blob.path)")
            let precious = dir.appendingPathComponent("precious.txt")
            try write(precious, "precious")
            // 模拟"事务提交了、文件没来得及删"：只做事务那一半。
            try await store.writer.write { db in
                try db.execute(sql: "DELETE FROM capture")
                for path in ["../precious.txt", precious.path, "2026-10-19/../../precious.txt", "\(AmaiDatabase.databaseFileName)"] {
                    try db.execute(sql: "INSERT INTO blob_trash (path) VALUES (?)", arguments: [path])
                }
            }
            #expect(try await store.storedBlobs().isEmpty)
            #expect(try await store.rowCount("blob_trash") == 5)
            #expect(exists(file))

            let report = try await store.sweepBlobs()
            #expect(report.trashedFiles == 5)
            #expect(report.failedRemovals == 0)
            #expect(!exists(file))
            #expect(exists(precious))
            #expect(exists(dir.appendingPathComponent(AmaiDatabase.databaseFileName)))
            #expect(try await store.rowCount("blob_trash") == 0)
            #expect(try await store.integrityProblems().isEmpty)
        }
    }
}

// MARK: - 规则升级后的回扫

@Suite struct ImageRescanTests {
    @Test func outdatedImagesAreListedByVersion() async throws {
        try await withImageStore { store, _ in
            _ = try await store.write(surface(0, id: "o-1"))
            _ = try await store.write(surface(10, id: "o-2"))
            _ = try await store.write(surface(20, id: "o-3"))
            try await store.attachImage(redacted(syntheticScreen(), version: 1), to: "o-1")
            try await store.attachImage(redacted(syntheticScreen(variant: 1), version: 2), to: "o-2")
            try await store.attachImage(redacted(syntheticScreen(variant: 2), version: 1), to: "o-3")
            let blobs = try await store.storedBlobs()
            #expect(try await store.imagesNeedingRedaction(below: 1).isEmpty)
            let outdated = try await store.imagesNeedingRedaction(below: 2)
            #expect(outdated.map(\.id) == [blobs[0].id, blobs[2].id])
            #expect(outdated.allSatisfy { $0.redactionVersion == 1 && $0.width == 400 && $0.height == 300 && $0.format == "heic" })
            #expect(outdated[0].firstSeen == at(0))
            // 分页。
            #expect(try await store.imagesNeedingRedaction(below: 3, limit: 2).map(\.id) == [blobs[0].id, blobs[1].id])
            #expect(try await store.imagesNeedingRedaction(below: 3, after: blobs[1].id, limit: 2).map(\.id) == [blobs[2].id])
            // 回扫拿到的是落盘的样子。
            let stored = try #require(try await store.storedImage(blobId: blobs[0].id))
            #expect(near(gray(stored, 140, 19), 128))
        }
    }

    /// 补遮挡：文件换成新的，旧文件不再存在；哈希、版本、状态随之更新；引用它的感知数据读到新图。
    @Test func replacingAnImageSwapsTheFileAndUpdatesTheRecord() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            try await store.add(10, id: "o-2", image: syntheticScreen())
            let before = try #require(try await store.storedBlobs().first)
            let oldFile = dir.appendingPathComponent("blobs/\(before.path)")

            // 新规则多遮了第二行。
            let masked = try #require(ImageMasking.mask(syntheticScreen(), boxes: [OCRBox(x: 0.1, y: 0.05, width: 0.5, height: 0.03)]))
            let replacement = RedactedImage.alreadyRedacted(masked, state: .masked, version: 2, maskedRegions: 1)
            let outcome = try await store.replaceImage(blobId: before.id, with: replacement)

            let after = try #require(try await store.storedBlobs().first)
            #expect(outcome == .replaced(bytes: after.bytes))
            #expect(after.id == before.id)
            #expect(after.path != before.path)
            #expect(after.path.hasPrefix("2026-10-19/"))
            #expect(after.hash == ImageCodec.pixelHash(masked))
            #expect(after.hash != before.hash)
            #expect(after.version == 2)
            #expect(after.state == "masked")
            #expect(after.regions == 1)
            #expect(!FileManager.default.fileExists(atPath: oldFile.path))
            #expect(blobFiles(dir) == [after.path])
            #expect(try await store.rowCount("blob_trash") == 0)
            #expect(try permissions(dir.appendingPathComponent("blobs/\(after.path)")) == 0o600)
            #expect(try await store.imagesNeedingRedaction(below: 2).isEmpty)
            #expect(try await store.statistics().imageBytes == Int64(after.bytes))

            // 两条感知数据都读到补过遮挡的图。
            for id in ["o-1", "o-2"] {
                let image = try expectImage(try await store.observationImage(id: id, as: .owner)).image
                #expect(gray(image, 140, 19) < 8)
                #expect(near(gray(image, 140, 4), 128))
            }
            #expect(try await store.sweepBlobs(now: Date().addingTimeInterval(3600)) == BlobSweepReport())
        }
    }

    @Test func replacementWithIdenticalPixelsOnlyBumpsTheVersion() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            let before = try #require(try await store.storedBlobs().first)
            #expect(try await store.replaceImage(blobId: before.id, with: redacted(syntheticScreen(), version: 2)) == .versionUpdated)
            let after = try #require(try await store.storedBlobs().first)
            #expect(after.path == before.path && after.hash == before.hash)
            #expect(after.version == 2)
            #expect(blobFiles(dir) == [before.path])

            // 版本比已存的还旧：拒绝。图像不存在：如实报告，不留文件。
            #expect(try await store.replaceImage(blobId: before.id, with: redacted(syntheticScreen(variant: 1), version: 1)) == .staleVersion)
            #expect(try await store.replaceImage(blobId: 9999, with: redacted(syntheticScreen(variant: 1), version: 5)) == .imageMissing)
            #expect(try await store.storedBlobs() == [after])
            #expect(blobFiles(dir) == [before.path])
        }
    }

    /// 回扫检查过、没有要补遮的：只更新版本，文件原封不动（取出来的是有损解码的图，重存会再损失一代）。
    /// 之后真的补遮时，遮挡处数累加，"已涂黑"的状态不会被改回去。
    @Test func confirmingKeepsTheFileAndLaterMasksAccumulate() async throws {
        try await withImageStore { store, dir in
            _ = try await store.write(surface(0, id: "o-1"))
            let first = try #require(ImageMasking.mask(syntheticScreen(), boxes: [OCRBox(x: 0.1, y: 0, width: 0.5, height: 0.03)]))
            try await store.attachImage(.alreadyRedacted(first, state: .masked, version: 1, maskedRegions: 1), to: "o-1")
            let before = try #require(try await store.storedBlobs().first)
            let bytes = try Data(contentsOf: dir.appendingPathComponent("blobs/\(before.path)"))

            #expect(try await store.confirmImageRedaction(blobId: before.id, version: 2))
            #expect(try await store.confirmImageRedaction(blobId: before.id, version: 2) == false)
            #expect(try await store.confirmImageRedaction(blobId: before.id, version: 1) == false)
            #expect(try await store.confirmImageRedaction(blobId: 9999, version: 5) == false)
            var blob = try #require(try await store.storedBlobs().first)
            #expect(blob.version == 2)
            #expect(blob.path == before.path && blob.hash == before.hash && blob.state == "masked" && blob.regions == 1)
            #expect(try Data(contentsOf: dir.appendingPathComponent("blobs/\(before.path)")) == bytes)
            #expect(try await store.imagesNeedingRedaction(below: 2).isEmpty)

            // 版本 3 的规则在已存的图上又遮了一处，这一次的结果自己声明的是"无需遮挡"以外的任何状态都不会让记录变回"未涂黑"。
            let stored = try #require(try await store.storedImage(blobId: before.id))
            let second = try #require(ImageMasking.mask(stored, boxes: [OCRBox(x: 0.1, y: 0.1, width: 0.5, height: 0.03)]))
            guard case .replaced = try await store.replaceImage(blobId: before.id, with: .alreadyRedacted(second, state: .masked, version: 3, maskedRegions: 1)) else {
                Issue.record("expected replaced")
                return
            }
            blob = try #require(try await store.storedBlobs().first)
            #expect(blob.version == 3 && blob.state == "masked" && blob.regions == 2)
            let image = try expectImage(try await store.observationImage(id: "o-1", as: .owner)).image
            // 两次遮的都在：第一行（y 0–9）与第三行（y 30–39）。
            #expect(gray(image, 140, 4) < 8)
            #expect(gray(image, 140, 34) < 8)
            #expect(near(gray(image, 140, 19), 128))
            #expect(blobFiles(dir) == [blob.path])
        }
    }

    /// 新规则判定不能保留：删除图像，引用它的感知数据记为未保存与原因。
    @Test func droppingAnImageWithholdsItFromEveryObservation() async throws {
        try await withImageStore { store, dir in
            try await store.add(0, id: "o-1", image: syntheticScreen())
            try await store.add(10, id: "o-2", image: syntheticScreen())
            try await store.add(20, id: "o-3", image: syntheticScreen(variant: 1))
            let blobs = try await store.storedBlobs()
            #expect(try await store.dropImage(blobId: blobs[0].id, reason: .rescanRejected) == 2)
            #expect(try await store.storedBlobs() == [blobs[1]])
            #expect(blobFiles(dir) == [blobs[1].path])
            for id in ["o-1", "o-2"] {
                let state = try #require(try await store.imageState(id))
                #expect(state.state == "withheld")
                #expect(state.reason == "rescan_rejected")
                #expect(state.blob == nil)
            }
            #expect(isUnavailable(try await store.observationImage(id: "o-1", as: .owner), .withheld))
            #expect(try expectImage(try await store.observationImage(id: "o-3", as: .owner)).masked == 0)
            #expect(try await store.dropImage(blobId: blobs[0].id, reason: .rescanRejected) == 0)
            #expect(try await store.observation(id: "o-1", as: .owner)?.blocks.count == 3)
        }
    }
}
