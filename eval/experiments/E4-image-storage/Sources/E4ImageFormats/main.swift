import Foundation

// E4（图像部分）：截图长期保存的格式比较。说明与结果见上级目录的 README.md。
//
//   E4ImageFormats probe            <raw-snapshot>
//   E4ImageFormats canary           <tmp> <out>
//   E4ImageFormats synthetic        <tmp> <out>
//   E4ImageFormats timing-synthetic <tmp> <out>
//   E4ImageFormats real-storage     <raw-snapshot> <tmp> <out> [--stride N] [--concurrency N]
//   E4ImageFormats real-ocr         <raw-snapshot> <tmp> <out> [--samples N]
//   E4ImageFormats timing-real      <raw-snapshot> <tmp> <out>
//   E4ImageFormats deletion         <raw-snapshot> <tmp> <out>
//   E4ImageFormats gap-probe        <raw-snapshot> <tmp> <out>
//
// <raw-snapshot> 是原始缓冲的只读副本；<tmp> 是仓库之外的临时目录；<out> 是结果 JSON 的目录。
// 输出只有数量、字节数、耗时与比例；不输出任何画面内容、识别文字、应用名或窗口标题。

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else {
    print("usage: E4ImageFormats <command> ...")
    exit(2)
}

func argURL(_ i: Int) -> URL {
    guard args.count > i else { print("missing argument \(i)"); exit(2) }
    return URL(fileURLWithPath: args[i])
}

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), args.count > i + 1 else { return nil }
    return args[i + 1]
}

do {
    switch command {
    case "probe": try await Probe.run(raw: argURL(1))
    case "real-storage":
        try await RealStorage.run(
            raw: argURL(1), tmp: argURL(2), out: argURL(3),
            stride: Int(option("--stride") ?? "1") ?? 1, concurrency: Int(option("--concurrency") ?? "6") ?? 6
        )
    case "synthetic": try await SyntheticRun.run(tmp: argURL(1), out: argURL(2))
    case "canary": try await Canary.run(tmp: argURL(1), out: argURL(2))
    case "timing-real": try await Timing.run(raw: argURL(1), tmp: argURL(2), out: argURL(3))
    case "timing-synthetic": try await Timing.run(raw: nil, tmp: argURL(1), out: argURL(2))
    case "deletion": try await Deletion.run(raw: argURL(1), tmp: argURL(2), out: argURL(3))
    case "gap-probe": try await GapProbe.run(raw: argURL(1), tmp: argURL(2), out: argURL(3))
    case "real-ocr":
        try await RealOCR.run(raw: argURL(1), tmp: argURL(2), out: argURL(3), sampleCount: Int(option("--samples") ?? "60") ?? 60)
    default:
        print("unknown command \(command)")
        exit(2)
    }
    print("segment write retries: \(await Segments.retries.value)")
} catch {
    print("failed: \(error)")
    exit(1)
}
