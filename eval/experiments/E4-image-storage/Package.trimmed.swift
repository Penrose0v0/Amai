// swift-tools-version: 6.0
import PackageDescription

// E4（图像部分）实验用的裁剪版清单：只保留 AmaiCore、AmaiPerception 与实验可执行文件。
// 仅存在于实验工作副本；真实仓库的 Package.swift 不受影响。
let package = Package(
    name: "Amai",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "AmaiCore"),
        .target(name: "AmaiPerception", dependencies: ["AmaiCore"]),
        .executableTarget(
            name: "E4ImageFormats",
            dependencies: ["AmaiCore", "AmaiPerception"],
            path: "eval/experiments/E4-image-storage/Sources/E4ImageFormats",
            // 实验代码大量传递 CGImage / AVFoundation 对象，用 Swift 5 语言模式避免与结论无关的并发标注。
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
