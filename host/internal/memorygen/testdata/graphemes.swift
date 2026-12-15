// 字形簇切分的逐码位探测：对每个标量 X，把它放进几种固定的上下文里，记下 Swift 的 String.count。
// 输出按相同结果的连续码位合并成区间：`起点 终点 结果`（十六进制码位）。
import Foundation
let contexts: [(String, String)] = [
    ("a", ""), ("", "a"), ("👍", "👍"), ("X", ""), ("क\u{094D}", ""), ("\u{1100}", ""),
    ("👍", "\u{200D}👍"), ("\u{113D1}", ""), ("", "\u{11B60}"), ("\u{11A3A}", ""), ("\r", ""), ("", "\r"),
    ("क\u{094D}", "क"), ("\u{1F1EF}", "\u{1F1F5}"), ("a\u{11B60}\u{200D}", ""),
    ("👍\u{200D}", ""), ("", "\u{200D}👍"), ("\u{2605}\u{200D}", ""), ("👍\u{0CC0}\u{200D}", ""),
]
var out = ""
var start = -1, previous = -1, last = ""
func flush() { if start >= 0 { out += String(format: "%X %X %@\n", start, previous, last) } }
for v in 0...0x10FFFF {
    guard let s = Unicode.Scalar(UInt32(v)) else { continue }
    let x = String(s)
    let key = contexts.map { c -> String in
        let text = c.0 == "X" ? x + x : c.0 + x + c.1
        return String(text.count)
    }.joined()
    if key == last && v == previous + 1 { previous = v; continue }
    flush()
    start = v; previous = v; last = key
}
flush()
try! out.write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
