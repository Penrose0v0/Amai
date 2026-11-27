// E3 辅助功能整树读取的代价与价值：对当前所有可见窗口用 AccessibilitySnapshotter 读一遍。用法见同目录 README.md。
//
// 隐私：只输出数量、耗时、比例与布尔值。窗口标题、应用名、bundle id、辅助功能与识别出的文字都只在内存里用于计算，
// 不写入输出，也不保存任何图像。应用只以匿名类别出现（native / browser / electron / other）。
// 只读：不设置任何辅助功能属性，不执行任何动作，不激活任何应用。

import AmaiCore
import AmaiPerception
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func ms(since start: UInt64) -> Double { Double(now() - start) / 1_000_000 }
func rounded(_ value: Double, _ digits: Int = 1) -> Double {
    let scale = pow(10, Double(digits))
    return (value * scale).rounded() / scale
}

/// 最近邻法的分位数。样本很少时 p95 就是最大值。
func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count) * p).rounded(.up)) - 1)]
}

/// 匿名类别：只看应用包里带的框架，不记录是哪个应用。
func category(pid: pid_t, bundleId: String?) -> String {
    if let bundleId, PrivateBrowsing.browserBundleIds.contains(bundleId) { return "browser" }
    guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return "other" }
    let frameworks = (try? FileManager.default.contentsOfDirectory(
        atPath: url.appendingPathComponent("Contents/Frameworks").path
    ))?.map { $0.lowercased() } ?? []
    if frameworks.contains(where: { $0.hasPrefix("electron framework") }) { return "electron" }
    if frameworks.contains(where: { $0.contains("chromium") || $0.contains("chrome framework") }) { return "browser" }
    return "native"
}

func containment(_ a: Set<String>, in b: Set<String>) -> Double? {
    a.isEmpty ? nil : rounded(Double(a.intersection(b).count) / Double(a.count), 3)
}

func describe(_ capture: AXCapture, wallMs: Double) -> [String: Any] {
    switch capture {
    case .unavailable(let reason):
        return ["available": false, "reason": reason.rawValue, "wallMs": rounded(wallMs)]
    case .snapshot(let snapshot):
        let texts = snapshot.nodes.flatMap(\.texts)
        return [
            "available": true,
            "nodes": snapshot.nodeCount,
            "visited": snapshot.visitedCount,
            "elapsedMs": snapshot.elapsedMs,
            "wallMs": rounded(wallMs),
            "truncations": snapshot.truncations.map(\.rawValue),
            "textChars": texts.reduce(0) { $0 + $1.count },
            "textSegments": texts.count,
            // 同一段文字出现多次的比例（表格的行与列、标题与值重复暴露同一个单元格时会升高）。
            "duplicateSegmentFraction": texts.isEmpty ? 0 : rounded(1 - Double(Set(texts).count) / Double(texts.count), 3),
            "secureFields": snapshot.secureFieldFrames.count,
            "hasUnlocatedSecureField": snapshot.hasUnlocatedSecureField,
            "maxDepth": snapshot.nodes.map(\.depth).max() ?? 0,
            "nodesWithoutFrame": snapshot.nodes.filter { $0.frame == nil }.count,
        ]
    }
}

let arguments = CommandLine.arguments
let outputPath = arguments.firstIndex(of: "--out").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }

guard AXIsProcessTrusted() else {
    FileHandle.standardError.write(Data("没有辅助功能权限：不触发授权提示，直接退出。\n".utf8))
    exit(2)
}
let canCapture = CGPreflightScreenCaptureAccess()

let source = SystemAccessibilityTree()
/// 产品默认的上限（250 ms、5000 节点）。
let production = AccessibilitySnapshotter(source: source)
/// 放宽的上限：看清树到底有多大、读完要多久。
func generous(visibleOnly: Bool, clipsToScrollAreas: Bool = true) -> AccessibilitySnapshotter<SystemAccessibilityTree> {
    AccessibilitySnapshotter(source: source, limits: AccessibilitySnapshotLimits(
        totalBudget: .seconds(3), maxNodes: 50_000, maxVisited: 200_000, maxDepth: 256,
        maxTextLength: 200_000, maxTotalTextLength: 5_000_000, visibleOnly: visibleOnly,
        clipsToScrollAreas: clipsToScrollAreas
    ))
}

@MainActor
func productionReads(_ window: WindowInfo, reads: Int) -> ([String: Any], Double) {
    var wall: [Double] = []
    var truncated = 0
    var unavailable = 0
    var truncations: Set<String> = []
    var lastNodes = 0
    for _ in 0..<reads {
        let start = now()
        let capture = production.read(window)
        wall.append(ms(since: start))
        switch capture {
        case .unavailable: unavailable += 1
        case .snapshot(let snapshot):
            lastNodes = snapshot.nodeCount
            if snapshot.truncated { truncated += 1 }
            truncations.formUnion(snapshot.truncations.map(\.rawValue))
        }
    }
    return ([
        "reads": reads,
        "firstMs": rounded(wall[0]),
        "p50Ms": rounded(percentile(wall, 0.5)),
        "p95Ms": rounded(percentile(wall, 0.95)),
        "maxMs": rounded(wall.max() ?? 0),
        "truncatedReads": truncated,
        "unavailableReads": unavailable,
        "truncations": truncations.sorted(),
        "nodes": lastNodes,
    ], wall[0])
}

let privacy = WindowPrivacyPolicy()
let frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
let inventory = WindowInventory.build(
    from: try SystemWindowListSource().snapshot(), frontmostPid: frontmostPid, privacy: privacy
)

// 同一时刻的截图，用来比较辅助功能文字与识别文字。
var crops: [UInt32: [String: CGImage]] = [:]
if canCapture {
    for (label, targetHeight) in [("1080", 1080), ("native", 100_000)] {
        guard let capture = try? await ScreenCaptureKitSource().captureAll(
            excludingBundleIds: privacy.excludedBundleIds, targetHeight: targetHeight, frontmostPid: frontmostPid
        ) else { continue }
        for frame in capture.frames {
            guard let display = inventory.displays.first(where: { $0.displayId == frame.displayId }) else { continue }
            let mapping = DisplayImageMapping(display: display, image: frame.image)
            guard let image = try? WindowRedaction.blackout(inventory.excludedRegions, in: frame.image, mapping: mapping) else {
                continue
            }
            for window in inventory.windows(on: frame.displayId) {
                if let crop = WindowImageCropper.crop(window, from: image, mapping: mapping) {
                    crops[window.windowId, default: [:]][label] = crop.image
                }
            }
        }
    }
}

var windowsJSON: [[String: Any]] = []
var batchProductionMs = 0.0

for window in inventory.windows {
    var json: [String: Any] = [
        "index": windowsJSON.count,
        "category": category(pid: window.pid, bundleId: window.bundleId),
        "isFocused": window.isFocused,
        "visibleFraction": rounded(window.visibleFraction, 3),
    ]

    // 产品上限下反复读：耗时分布与截断。焦点窗口多读几次。
    let (productionJSON, firstMs) = productionReads(window, reads: window.isFocused ? 12 : 4)
    batchProductionMs += firstMs
    json["production"] = productionJSON

    // 放宽上限：只留可见区域 / 不过滤。
    var start = now()
    let visible = generous(visibleOnly: true).read(window)
    json["generousVisible"] = describe(visible, wallMs: ms(since: start))
    // 只按窗口的可见区域过滤、不把滚动区域当作裁剪边界（对照）。
    start = now()
    let windowOnly = generous(visibleOnly: true, clipsToScrollAreas: false).read(window)
    json["generousVisibleNoScrollClip"] = describe(windowOnly, wallMs: ms(since: start))
    start = now()
    let everything = generous(visibleOnly: false).read(window)
    json["generousAll"] = describe(everything, wallMs: ms(since: start))

    // 与同一窗口的识别文字比较（按检索用的词：英文按词、中日文按相邻两字）。
    if let snapshot = visible.snapshot {
        let axTerms = Set(SearchTerms.indexTerms(snapshot.text))
        let allTerms = Set(SearchTerms.indexTerms(everything.snapshot?.text ?? ""))
        let windowOnlyTerms = Set(SearchTerms.indexTerms(windowOnly.snapshot?.text ?? ""))
        json["axTerms"] = axTerms.count
        json["axTermsNoScrollClip"] = windowOnlyTerms.count
        json["axTermsUnfiltered"] = allTerms.count
        for (label, image) in crops[window.windowId] ?? [:] {
            guard let jpeg = try? JPEGEncoder.encode(image, quality: 0.9),
                  let ocr = try? await VisionTextRecognizer().recognize(jpeg: jpeg)
            else { continue }
            let ocrTerms = Set(SearchTerms.indexTerms(ocr.text))
            var comparison: [String: Any] = [
                "ocrLines": ocr.lines.count,
                "ocrChars": ocr.lines.reduce(0) { $0 + $1.text.count },
                "ocrTerms": ocrTerms.count,
            ]
            // 识别出的词有多少辅助功能里也有（辅助功能能替代多少识别）。
            comparison["ocrTermsInAX"] = containment(ocrTerms, in: axTerms)
            // 辅助功能里的词有多少识别也认出来了；剩下的是辅助功能多给的。
            comparison["axTermsInOCR"] = containment(axTerms, in: ocrTerms)
            comparison["unfilteredAXTermsInOCR"] = containment(allTerms, in: ocrTerms)
            comparison["noScrollClipAXTermsInOCR"] = containment(windowOnlyTerms, in: ocrTerms)
            // 辅助功能里的文字按来源分开看：静态文字的值多半是画在屏幕上的字，标题与描述常常是给读屏用的标签。
            var sources: [String: Set<String>] = [:]
            for node in snapshot.nodes {
                func add(_ key: String, _ text: String?) {
                    guard let text, !text.isEmpty else { return }
                    sources[key, default: []].formUnion(SearchTerms.indexTerms(text))
                }
                add(node.role == "AXStaticText" ? "staticTextValue" : "otherValue", node.value)
                add("title", node.title)
                add("description", node.description)
            }
            comparison["bySource"] = sources.mapValues { terms -> [String: Any] in
                var entry: [String: Any] = ["terms": terms.count]
                entry["inOCR"] = containment(terms, in: ocrTerms)
                entry["ocrTermsCovered"] = containment(ocrTerms, in: terms)
                return entry
            }
            comparison["ocrTermsInNoScrollClipAX"] = containment(ocrTerms, in: windowOnlyTerms)
            json["vsOCR\(label)"] = comparison
        }
    }
    windowsJSON.append(json)
}

let report: [String: Any] = [
    "experiment": "E3-accessibility",
    "timestamp": ISO8601DateFormatter().string(from: Date()),
    "screenCaptureAvailable": canCapture,
    "productionLimits": ["totalBudgetMs": 250, "elementTimeoutMs": 200, "maxNodes": 5000, "maxVisited": 15000],
    "generousLimits": ["totalBudgetMs": 3000, "elementTimeoutMs": 200, "maxNodes": 50000, "maxVisited": 200_000],
    "keptWindows": inventory.windows.count,
    "excludedRegionRects": inventory.excludedRegions.count,
    // 一批里把每个可见窗口各读一次（产品上限）的总耗时：各窗口第一次读取之和。
    "batchFirstReadMs": rounded(batchProductionMs),
    "windows": windowsJSON,
]
let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
if let outputPath {
    try data.write(to: URL(fileURLWithPath: outputPath))
} else {
    FileHandle.standardOutput.write(data)
}
