// E2 窗口图像来源：对当前屏幕上的可见窗口比较三种做法。用法见同目录 README.md。
//
// 隐私：只输出数量、耗时、比例与布尔值。窗口标题、应用名、bundle id、识别出的文字都只在内存里用于计算，
// 不写入输出，也不保存任何图像。应用只以匿名类别出现（native / browser / electron / other）。

import AmaiCore
import AmaiPerception
import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

// MARK: - 小工具

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func ms(since start: UInt64) -> Double { Double(now() - start) / 1_000_000 }
func rounded(_ value: Double, _ digits: Int = 1) -> Double {
    let scale = pow(10, Double(digits))
    return (value * scale).rounded() / scale
}

func median(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
}

/// 匿名类别：只看应用包里带的框架，不记录是哪个应用。
func category(pid: pid_t, bundleId: String?) -> String {
    let browsers: Set<String> = ["com.apple.Safari", "org.mozilla.firefox", "com.apple.SafariTechnologyPreview"]
    if let bundleId, PrivateBrowsing.browserBundleIds.contains(bundleId) || browsers.contains(bundleId) { return "browser" }
    guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return "other" }
    let frameworks = (try? FileManager.default.contentsOfDirectory(
        atPath: url.appendingPathComponent("Contents/Frameworks").path
    ))?.map { $0.lowercased() } ?? []
    if frameworks.contains(where: { $0.hasPrefix("electron framework") }) { return "electron" }
    if frameworks.contains(where: { $0.contains("chromium") || $0.contains("chrome framework") }) { return "browser" }
    return "native"
}

struct TextStats {
    var lines: Set<String>
    var terms: Set<String>
    var lineCount: Int
    var chars: Int
    var confidence: Double

    init(_ result: OCRResult) {
        lines = ScreenTextSimilarity.lines(result.text)
        terms = Set(SearchTerms.indexTerms(result.text))
        lineCount = result.lines.count
        chars = result.lines.reduce(0) { $0 + $1.text.count }
        confidence = result.meanConfidence
    }

    var json: [String: Any] {
        ["lines": lineCount, "chars": chars, "meanConfidence": rounded(confidence, 3)]
    }
}

/// a 里有多少也在 b 里。
func containment(_ a: Set<String>, in b: Set<String>) -> Double? {
    a.isEmpty ? nil : rounded(Double(a.intersection(b).count) / Double(a.count), 3)
}

func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double? {
    let union = a.union(b).count
    return union == 0 ? nil : rounded(Double(a.intersection(b).count) / Double(union), 3)
}

func compare(_ a: TextStats, _ b: TextStats, _ nameA: String, _ nameB: String) -> [String: Any] {
    var json: [String: Any] = [:]
    json["lineJaccard"] = jaccard(a.lines, b.lines)
    json["\(nameA)LinesIn\(nameB)"] = containment(a.lines, in: b.lines)
    json["\(nameB)LinesIn\(nameA)"] = containment(b.lines, in: a.lines)
    json["termJaccard"] = jaccard(a.terms, b.terms)
    json["\(nameA)TermsIn\(nameB)"] = containment(a.terms, in: b.terms)
    json["\(nameB)TermsIn\(nameA)"] = containment(b.terms, in: a.terms)
    return json
}

func even(_ value: CGFloat) -> Int { max(2, Int(value.rounded(.down)) & ~1) }

func regionContains(_ region: [CGRect], _ point: CGPoint) -> Bool { region.contains { $0.contains(point) } }

// MARK: - 运行

let arguments = CommandLine.arguments
let outputPath = arguments.firstIndex(of: "--out").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
let repeats = 3

guard CGPreflightScreenCaptureAccess() else {
    FileHandle.standardError.write(Data("没有屏幕录制权限：不触发授权提示，直接退出。\n".utf8))
    exit(2)
}

let recognizer = VisionTextRecognizer()
let listSource = SystemWindowListSource()
let privacy = WindowPrivacyPolicy()
let frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
var scales: [UInt32: CGFloat] = [:]
for screen in NSScreen.screens {
    if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
        scales[number.uint32Value] = screen.backingScaleFactor
    }
}

// 预热：进程内第一次识别要加载模型（十几秒），不计入耗时。
do {
    let context = CGContext(
        data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    _ = try await recognizer.recognize(jpeg: JPEGEncoder.encode(context.makeImage()!, quality: 0.9))
}

/// 同一张图识别 `repeats` 次：返回结果、耗时的中位数，以及第一次与最后一次结果的行集合重合度（识别是否确定）。
@MainActor
func recognize(_ image: CGImage) async throws -> (result: OCRResult, ms: Double, selfJaccard: Double?) {
    var times: [Double] = []
    var results: [OCRResult] = []
    for _ in 0..<repeats {
        let start = now()
        results.append(try await recognizer.recognize(jpeg: JPEGEncoder.encode(image, quality: 0.9)))
        times.append(ms(since: start))
    }
    let first = TextStats(results[0]), last = TextStats(results[results.count - 1])
    return (results[0], median(times), jaccard(first.lines, last.lines))
}

/// 在内存里把 `patch` 贴到 `image` 的 `rect`（像素坐标，原点左上）上。只用于模拟遮挡，不显示到屏幕上。
func composite(_ image: CGImage, patch: CGImage, at rect: CGRect) -> CGImage? {
    guard let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { return nil }
    context.interpolationQuality = .none
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    context.draw(patch, in: CGRect(x: rect.minX, y: CGFloat(image.height) - rect.maxY, width: rect.width, height: rect.height))
    return context.makeImage()
}

func subtract(_ hole: CGRect, from region: [CGRect]) -> [CGRect] {
    region.flatMap { rect -> [CGRect] in
        let cut = rect.intersection(hole)
        guard !cut.isNull, cut.width > 0.5, cut.height > 0.5 else { return [rect] }
        return [
            CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
            CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
            CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
            CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height),
        ].filter { $0.width > 0.5 && $0.height > 0.5 }
    }
}

var conditions: [[String: Any]] = []
var layoutJSON: [String: Any] = [:]

// 两种分辨率：产品默认（缩到 1080 高）与原始分辨率。
for (label, targetHeight) in [("1080", 1080), ("native", 100_000)] {
    let inventoryStart = now()
    let snapshot = try listSource.snapshot()
    let inventory = WindowInventory.build(from: snapshot, frontmostPid: frontmostPid, privacy: privacy)
    let inventoryMs = ms(since: inventoryStart)

    let captureStart = now()
    let capture = try await ScreenCaptureKitSource().captureAll(
        excludingBundleIds: privacy.excludedBundleIds, targetHeight: targetHeight, frontmostPid: frontmostPid
    )
    let displayCaptureMs = ms(since: captureStart)
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)

    // 方法 3：逐个窗口单独截图。与整屏截图挨着做，尽量是同一时刻的内容。
    struct WindowShot { var image: CGImage; var captureMs: Double }
    var shots: [UInt32: WindowShot] = [:]
    for window in inventory.windows {
        guard let scWindow = content.windows.first(where: { $0.windowID == window.windowId }),
              let displayId = window.displayId,
              let frame = capture.frames.first(where: { $0.displayId == displayId }),
              let display = inventory.displays.first(where: { $0.displayId == displayId })
        else { continue }
        // 与整屏截图同样的缩放比例，两种做法的像素密度一致。
        let ratio = CGFloat(frame.image.height) / display.bounds.height
        let config = SCStreamConfiguration()
        config.width = even(window.frame.width * ratio)
        config.height = even(window.frame.height * ratio)
        config.scalesToFit = true
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        var times: [Double] = []
        var image: CGImage?
        for _ in 0..<repeats {
            let start = now()
            image = try? await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: scWindow), configuration: config
            )
            times.append(ms(since: start))
        }
        if let image { shots[window.windowId] = WindowShot(image: image, captureMs: median(times)) }
    }

    // 截图前后窗口布局是否变过（变了的话三种方法看到的不是同一个画面）。
    let after = WindowInventory.build(from: try listSource.snapshot(), frontmostPid: frontmostPid, privacy: privacy)
    let layoutChanged = after.windows.map(\.windowId) != inventory.windows.map(\.windowId)
        || after.windows.map(\.frame) != inventory.windows.map(\.frame)

    if layoutJSON.isEmpty {
        let normal = snapshot.windows.filter { $0.layer == 0 }
        let upper = snapshot.windows.filter { $0.layer > 0 && $0.alpha >= 0.5 }
        let displayArea = snapshot.displays.reduce(0) { $0 + $1.bounds.width * $1.bounds.height }
        // 普通层之上、面积超过一块屏幕一半的窗口：如果把它们算作遮挡，下面的窗口会被误判成不可见。
        let largeUpper = upper.filter { window in
            snapshot.displays.contains { display in
                let shared = display.bounds.intersection(window.frame)
                return !shared.isNull && shared.width * shared.height >= 0.5 * display.bounds.width * display.bounds.height
            }
        }
        layoutJSON = [
            "displays": snapshot.displays.count,
            "displayPoints": snapshot.displays.map { [Int($0.bounds.width), Int($0.bounds.height)] },
            "displayScale": snapshot.displays.map { Double(scales[$0.displayId] ?? 0) },
            "rawWindows": snapshot.windows.count,
            "rawNormalLayerWindows": normal.count,
            "rawUpperLayerWindows": upper.count,
            "upperLayerWindowsCoveringHalfADisplay": largeUpper.count,
            "keptWindows": inventory.windows.count,
            "excludedRegionRects": inventory.excludedRegions.count,
            "excludedAreaFractionOfDisplays": rounded(Double(inventory.excludedRegions.reduce(0) { $0 + $1.width * $1.height } / displayArea), 4),
            "visibleFractions": inventory.windows.map { rounded($0.visibleFraction, 3) },
            "visibleRegionRectCounts": inventory.windows.map(\.visibleRegion.count),
            "inventoryMs": rounded(inventoryMs, 2),
        ]
    }

    var windowsJSON: [[String: Any]] = []
    var method1Ms = 0.0, method2Ms = 0.0, method3Ms = 0.0
    var displaysJSON: [[String: Any]] = []

    for frame in capture.frames {
        guard let display = inventory.displays.first(where: { $0.displayId == frame.displayId }) else { continue }
        let mapping = DisplayImageMapping(display: display, image: frame.image)
        let blackoutStart = now()
        let image = try WindowRedaction.blackout(inventory.excludedRegions, in: frame.image, mapping: mapping)
        let blackoutMs = ms(since: blackoutStart)

        // 方法 1：整屏识别一次，再按几何分配。
        let (full, fullMs, fullSelf) = try await recognize(image)
        let assignStart = now()
        let assignment = WindowTextAssigner.assign(full, on: display, to: inventory.windows)
        let assignMs = ms(since: assignStart)
        method1Ms += fullMs + assignMs
        displaysJSON.append([
            "pixels": [image.width, image.height],
            "fullOCRMs": rounded(fullMs), "assignMs": rounded(assignMs, 3), "blackoutMs": rounded(blackoutMs, 2),
            "fullLines": full.lines.count,
            "fullChars": full.lines.reduce(0) { $0 + $1.text.count },
            "unassignedLines": assignment.unassigned.count,
            "repeatLineJaccard": fullSelf as Any,
            // 整屏识别出的行里，外框同时压在两个窗口（或窗口与窗口外）上的：按中心分配时整行归了其中一个。
            "linesStraddlingWindows": full.lines.filter { line in
                guard let rect = line.box?.rect(in: display.bounds) else { return false }
                let owners = inventory.windows.filter { window in
                    window.visibleRegion.contains { piece in
                        let shared = piece.intersection(rect)
                        return !shared.isNull && shared.width * shared.height >= 0.1 * rect.width * rect.height
                    }
                }
                return owners.count >= 2
            }.count,
        ])

        for window in inventory.windows(on: frame.displayId) {
            var json: [String: Any] = [
                "index": windowsJSON.count,
                "category": category(pid: window.pid, bundleId: window.bundleId),
                "isFocused": window.isFocused,
                "zOrder": window.zOrder,
                "visibleFraction": rounded(window.visibleFraction, 3),
                "framePoints": [Int(window.frame.width), Int(window.frame.height)],
            ]
            let m1 = TextStats(assignment.byWindow[window.windowId] ?? OCRResult(lines: []))
            json["m1"] = m1.json

            // 方法 2：裁出可见区域，单独识别。
            var m2: TextStats?
            let cropStart = now()
            if let crop = WindowImageCropper.crop(window, from: image, mapping: mapping) {
                let cropMs = ms(since: cropStart)
                let (result, ocrMs, _) = try await recognize(crop.image)
                method2Ms += cropMs + ocrMs
                let stats = TextStats(result)
                m2 = stats
                var m2JSON = stats.json
                m2JSON["cropPixels"] = [crop.image.width, crop.image.height]
                m2JSON["cropMs"] = rounded(cropMs, 2)
                m2JSON["ocrMs"] = rounded(ocrMs)
                json["m2"] = m2JSON
                json["m1_vs_m2"] = compare(m1, stats, "M1", "M2")

                // 裁剪的大小是否影响识别：从窗口左上角起裁出越来越小的一块，各自识别，
                // 与"整窗识别结果里完全落在这一块之内的行"比较（被裁剪边切开的行不计入参照）。
                if window.visibleFraction > 0.9 {
                    var scaling: [[String: Any]] = []
                    for (fx, fy) in [(0.5, 1.0), (0.5, 0.5), (0.25, 0.5), (0.25, 0.25)] {
                        let part = CGRect(
                            x: window.frame.minX, y: window.frame.minY,
                            width: window.frame.width * fx, height: window.frame.height * fy
                        )
                        guard let pixels = mapping.pixelRect(for: part), let piece = image.cropping(to: pixels) else { continue }
                        let (partResult, partMs, _) = try await recognize(piece)
                        let partStats = TextStats(partResult)
                        let reference = TextStats(OCRResult(lines: result.lines.filter { line in
                            guard let rect = line.box?.rect(in: crop.coverage) else { return false }
                            return part.insetBy(dx: -1, dy: -1).contains(rect)
                        }))
                        var entry: [String: Any] = [
                            "areaFraction": fx * fy, "pixels": [piece.width, piece.height], "ocrMs": rounded(partMs),
                            "lines": partStats.lineCount, "chars": partStats.chars,
                            "referenceLines": reference.lineCount, "referenceChars": reference.chars,
                        ]
                        entry["referenceLinesFound"] = containment(reference.lines, in: partStats.lines)
                        entry["referenceTermsFound"] = containment(reference.terms, in: partStats.terms)
                        scaling.append(entry)
                    }
                    json["cropSizeScaling"] = scaling
                }
            }

            // 方法 3：窗口单独截图（含被遮挡的部分）。
            if let shot = shots[window.windowId] {
                let (result, ocrMs, _) = try await recognize(shot.image)
                method3Ms += shot.captureMs + ocrMs
                let stats = TextStats(result)
                // 行的中心不在可见区域里的，就是用户当时看不到的文字。
                var hiddenLines = 0, hiddenChars = 0
                for line in result.lines {
                    guard let box = line.box else { continue }
                    let rect = box.rect(in: window.frame)
                    if !regionContains(window.visibleRegion, CGPoint(x: rect.midX, y: rect.midY)) {
                        hiddenLines += 1
                        hiddenChars += line.text.count
                    }
                }
                var m3JSON = stats.json
                m3JSON["pixels"] = [shot.image.width, shot.image.height]
                m3JSON["captureMs"] = rounded(shot.captureMs)
                m3JSON["ocrMs"] = rounded(ocrMs)
                m3JSON["linesOutsideVisibleRegion"] = hiddenLines
                m3JSON["charsOutsideVisibleRegion"] = hiddenChars
                m3JSON["hiddenCharFraction"] = stats.chars == 0 ? 0 : rounded(Double(hiddenChars) / Double(stats.chars), 3)
                json["m3"] = m3JSON
                if let m2 { json["m2_vs_m3"] = compare(m2, stats, "M2", "M3") }
            }

            // 模拟遮挡（只在内存里合成，不在屏幕上显示任何东西）：用这个窗口自己左上部分的画面当作"上层窗口"，
            // 盖住它右下约三分之一。比较两种做法在遮挡边界上的表现；参照是未遮挡时识别出的、中心不在被盖住范围里的行。
            let occluder = CGRect(
                x: window.frame.minX + window.frame.width * 0.45, y: window.frame.minY + window.frame.height * 0.4,
                width: window.frame.width * 0.55, height: window.frame.height * 0.6
            )
            let source = CGRect(origin: window.frame.origin, size: occluder.size)
            if window.visibleFraction > 0.9,
               let occluderPixels = mapping.pixelRect(for: occluder), let sourcePixels = mapping.pixelRect(for: source),
               let patch = image.cropping(to: sourcePixels),
               let composed = composite(image, patch: patch, at: occluderPixels) {
                let lowerVisible = subtract(occluder, from: window.visibleRegion)
                let lower = WindowInfo(
                    windowId: window.windowId, pid: window.pid, frame: window.frame, zOrder: 1,
                    displayId: window.displayId, visibleRegion: lowerVisible,
                    visibleFraction: Double(lowerVisible.reduce(0) { $0 + $1.width * $1.height } / (window.frame.width * window.frame.height))
                )
                let upper = WindowInfo(
                    windowId: UInt32.max, pid: 0, frame: occluder, zOrder: 0, displayId: window.displayId,
                    visibleRegion: [occluder], visibleFraction: 1
                )
                let original = assignment.byWindow[window.windowId] ?? OCRResult(lines: [])
                let reference = TextStats(OCRResult(lines: original.lines.filter { line in
                    guard let rect = line.box?.rect(in: window.frame) else { return false }
                    return !occluder.contains(CGPoint(x: rect.midX, y: rect.midY))
                }))
                let hidden = original.lines.filter { line in
                    guard let rect = line.box?.rect(in: window.frame) else { return false }
                    return occluder.contains(CGPoint(x: rect.midX, y: rect.midY))
                }
                let (composedFull, composedMs, _) = try await recognize(composed)
                let simulated = WindowTextAssigner.assign(composedFull, on: display, to: [upper, lower])
                let viaAssign = TextStats(simulated.byWindow[window.windowId] ?? OCRResult(lines: []))
                var simulation: [String: Any] = [
                    "occludedAreaFraction": rounded(1 - lower.visibleFraction, 3),
                    "referenceLines": reference.lineCount, "referenceChars": reference.chars,
                    "m1": viaAssign.json, "m1Ms": rounded(composedMs),
                    "m1_vs_reference": compare(viaAssign, reference, "M1", "Ref"),
                    // 方案 (b) 会多采到的、被盖住的文字占这个窗口全部文字的比例。
                    "hiddenCharFractionIfCapturedWhole": m1.chars == 0 ? 0 : rounded(Double(hidden.reduce(0) { $0 + $1.text.count }) / Double(m1.chars), 3),
                    "linesStraddlingBoundary": composedFull.lines.filter { line in
                        guard let rect = line.box?.rect(in: display.bounds) else { return false }
                        let inUpper = rect.intersection(occluder)
                        let upperShare = inUpper.isNull ? 0 : inUpper.width * inUpper.height / (rect.width * rect.height)
                        return upperShare >= 0.1 && upperShare <= 0.9
                    }.count,
                ]
                if let crop = WindowImageCropper.crop(lower, from: composed, mapping: mapping) {
                    let (result, cropOCRMs, _) = try await recognize(crop.image)
                    let viaCrop = TextStats(result)
                    simulation["m2"] = viaCrop.json
                    simulation["m2Ms"] = rounded(cropOCRMs)
                    simulation["m2_vs_reference"] = compare(viaCrop, reference, "M2", "Ref")
                }
                json["simulatedOcclusion"] = simulation
            }
            windowsJSON.append(json)
        }
    }

    // 完全被盖住（或只露出一条边）的普通窗口：窗口清单不保留它们，方案 (a) 采不到。
    // 方案 (b) 若不看可见比例，会把它们也截下来——这里只统计能截到多少文字。
    var hiddenWindowsJSON: [[String: Any]] = []
    let keptIds = Set(inventory.windows.map(\.windowId))
    let filter = WindowFilter()
    for raw in snapshot.windows where !keptIds.contains(raw.windowId) {
        guard filter.layers.contains(raw.layer), raw.alpha >= filter.minimumAlpha,
              raw.frame.width >= filter.minimumSize.width, raw.frame.height >= filter.minimumSize.height,
              privacy.decision(for: raw) == .allowed,
              let scWindow = content.windows.first(where: { $0.windowID == raw.windowId }),
              let frame = capture.frames.first, let display = inventory.displays.first(where: { $0.displayId == frame.displayId })
        else { continue }
        let ratio = CGFloat(frame.image.height) / display.bounds.height
        let config = SCStreamConfiguration()
        config.width = even(raw.frame.width * ratio)
        config.height = even(raw.frame.height * ratio)
        config.scalesToFit = true
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        let captured: CGImage? = try? await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: scWindow), configuration: config
        )
        guard let image = captured else { continue }
        let (result, _, _) = try await recognize(image)
        let stats = TextStats(result)
        hiddenWindowsJSON.append([
            "category": category(pid: raw.pid, bundleId: raw.bundleId),
            "framePoints": [Int(raw.frame.width), Int(raw.frame.height)],
            "m3": stats.json,
        ])
    }

    conditions.append([
        "condition": label,
        "layoutChangedDuringCapture": layoutChanged,
        "displayCaptureMs": rounded(displayCaptureMs),
        "displays": displaysJSON,
        "totalMs": [
            "m1_fullScreenOCRAndAssign": rounded(method1Ms),
            "m2_cropAndOCRPerWindow": rounded(method2Ms),
            "m3_captureAndOCRPerWindow": rounded(method3Ms),
        ],
        "windows": windowsJSON,
        "hiddenWindowsCapturedByM3": hiddenWindowsJSON,
    ])
}

let report: [String: Any] = [
    "experiment": "E2-window-image",
    "timestamp": ISO8601DateFormatter().string(from: Date()),
    "repeats": repeats,
    "layout": layoutJSON,
    "conditions": conditions,
]
let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
if let outputPath {
    try data.write(to: URL(fileURLWithPath: outputPath))
} else {
    FileHandle.standardOutput.write(data)
}
