// 生成 swift-json-format.json：Swift 的 JSONEncoder（prettyPrinted、sortedKeys、withoutEscapingSlashes）对一组
// 精心挑选的键、字符串与数值的输出。Go 的 JSON 写出代码（json.go）在 json_format_test.go 里对同一份数据逐字节比较。
//
//   swiftc -O swift_json_format.swift -o /tmp/swift_json_format && /tmp/swift_json_format > swift-json-format.json
//
// 数据必须与 json_format_test.go 里的保持一致。
import Foundation

struct Document: Encodable {
    var keys: [String: String]
    var strings: [String]
    var doubles: [Double]
    var dates: [Date]
    var emptyArray: [String]
    var emptyObject: [String: String]
    var nothing: Int?
    var flag: Bool
    var nested: [[String: [Int]]]

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(keys, forKey: .keys)
        try c.encode(strings, forKey: .strings)
        try c.encode(doubles, forKey: .doubles)
        try c.encode(dates, forKey: .dates)
        try c.encode(emptyArray, forKey: .emptyArray)
        try c.encode(emptyObject, forKey: .emptyObject)
        try c.encode(nothing, forKey: .nothing)
        try c.encode(flag, forKey: .flag)
        try c.encode(nested, forKey: .nested)
    }

    enum Keys: String, CodingKey { case keys, strings, doubles, dates, emptyArray, emptyObject, nothing, flag, nested }
}

let keys = [
    "b", "B", "a", "A", "a10", "a2", "a_b", "aB", "ab", "Ab", "_x", "1", "10", "2", "09", "9", "e", "f", "z", "Z",
    "中", "日本", "あ", "ア", "ｱ", "Ａ", "ａ", "a b", "a-b", "a.b", "", " ", "relationship", "organization", "Role", "role", "ROLE",
    "a01", "a1", "a001", "ß", "ss", "İ", "i", "I", "ı", "😀", "\u{10000}", "\u{FFFF}", "x/y", "x\"y", "x\\y", "ä", "ae", "az", "æ",
    "a1b2", "a1b10", "a1B3", "txn", "cur", "amount", "note", "id", "src", "a_", "a__", "aa", "a~", "a{", "a[", "A_", "é",
]
var all = ""
for value in 0...0xA0 { all.unicodeScalars.append(Unicode.Scalar(UInt32(value))!) }
let strings = [all, "\u{2028}\u{2029}/\u{FEFF}\u{1F600}é\u{65}\u{301}", "</script>", "行一\n行二\r\n\t制表", ""]
let doubles: [Double] = [
    0.88, 1, 0.5, 0.1 + 0.2, 1e-5, 0.0001, 0.00012345, 1e15, 1e16, 1234567, 123456789012345680, 0, -0.0, 5e-324,
    1.7976931348623157e308, 100, 0.495, 0.999, -2.5, 9007199254740993, 1e21, 123456.789,
]
let dates: [Double] = [
    1_800_000_000, 1_800_000_000.0005, 1_800_000_000.9996, 1_800_000_000.1234, 1_800_000_000.9999, 1_797_300_000.4995,
    1_797_300_000.0015, 1_765_000_000.2565, 1_765_000_000.2575, 1_765_000_000.001, 1_765_000_000.002, 1_765_000_000.003,
    1_765_000_000.999, 1_765_000_000.007, 1_792_378_800.125, 978_307_200, 0.5, 1_793_502_001.007, 1_793_502_002.014,
]

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
encoder.dateEncodingStrategy = .custom { date, encoder in
    var container = encoder.singleValueContainer()
    var style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    style.timeZone = TimeZone(identifier: "UTC")!
    try container.encode(style.format(date))
}
let document = Document(
    keys: Dictionary(uniqueKeysWithValues: keys.map { ($0, "v") }), strings: strings, doubles: doubles,
    dates: dates.map(Date.init(timeIntervalSince1970:)), emptyArray: [], emptyObject: [:], nothing: nil, flag: true,
    nested: [["x": [1, 2]], [:], ["y": []]]
)
var data = try! encoder.encode(document)
data.append(0x0A)
FileHandle.standardOutput.write(data)
