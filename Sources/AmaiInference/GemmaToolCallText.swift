import Foundation

/// 直接读 Gemma 的工具调用文本：`call:name{key:value,…}`，字符串写在定界符之间（Gemma 4 是 `<|"|>`）。
///
/// 上游的解析器（mlx-swift-lm 3.32.3）对下面两种写法给出错的结果，而这两种写法本地 Gemma 模型都经常用：
///
/// 1. 数组、对象里的字符串：`evidence:[<|"|>o:…<|"|>,<|"|>b:12<|"|>]`——整个值原样落回成一段文字
///    （接受下来的调用里由 `GemmaToolArguments` 补救）。
/// 2. **把整个数组又包进一层定界符**：`evidence:<|"|>[<|"|>o:…<|"|>]<|"|>`——上游把值读到第一个内层定界符为止，
///    得到单个字符 `[`，后面的内容全部丢掉。这种情况下解析结果里已经没有原文，补救不了；
///    只有让上游按 schema 严格校验、把这次调用连同原文一起退回来（`RejectedToolCall.rawTextPreview`），再在这里重读。
///
/// 这里只做"把模型写下的东西原样读出来"：不猜缺失的字段、不改标识、不放宽任何校验——读出来的参数
/// 照常交给工具自己的参数校验与写入校验。读不出来时返回 nil，由调用方把它当作一次无效调用告诉模型。
enum GemmaToolCallText {
    struct Call: Equatable {
        var name: String
        var argumentsJSON: String
    }

    /// - Parameter marker: 字符串定界符（Gemma 4 `<|"|>`，FunctionGemma `<escape>`）。
    static func parse(_ raw: String, marker: String = "<|\"|>") -> Call? {
        guard let start = raw.range(of: "call:") else { return nil }
        var reader = Reader(text: Substring(raw[start.upperBound...]), marker: marker)
        guard let name = reader.identifier(), reader.peek() == "{", let arguments = reader.object() else { return nil }
        guard JSONSerialization.isValidJSONObject(arguments),
              let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { return nil }
        return Call(name: name, argumentsJSON: json)
    }

    /// 上游用的定界符（按它判定的格式）。不是 Gemma 的格式返回 nil。
    static func marker(forFormat format: String) -> String? {
        switch format {
        case "gemma4": "<|\"|>"
        case "gemma": "<escape>"
        default: nil
        }
    }

    private struct Reader {
        var text: Substring
        let marker: String

        mutating func skipWhitespace() {
            text = text.drop(while: { $0.isWhitespace })
        }

        func peek() -> Character? {
            text.first
        }

        mutating func consume(_ character: Character) -> Bool {
            skipWhitespace()
            guard text.first == character else { return false }
            text = text.dropFirst()
            return true
        }

        mutating func consumeMarker() -> Bool {
            guard text.hasPrefix(marker) else { return false }
            text = text.dropFirst(marker.count)
            return true
        }

        /// 函数名与不带引号的键。
        mutating func identifier() -> String? {
            skipWhitespace()
            let name = text.prefix(while: { $0.isLetter || $0.isNumber || "_-.".contains($0) })
            guard !name.isEmpty else { return nil }
            text = text.dropFirst(name.count)
            return String(name)
        }

        /// 定界符之间的文字，原样（里面可以有任何标点）。
        mutating func markerString() -> String? {
            guard consumeMarker(), let close = text.range(of: marker) else { return nil }
            let content = String(text[..<close.lowerBound])
            text = text[close.upperBound...]
            return content
        }

        /// JSON 写法的字符串（`"…"`，带反斜杠转义）。
        mutating func quotedString() -> String? {
            guard text.first == "\"" else { return nil }
            var index = text.index(after: text.startIndex)
            var escaped = false
            while index < text.endIndex {
                let character = text[index]
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    let literal = String(text[...index])
                    guard let value = try? JSONDecoder().decode(String.self, from: Data(literal.utf8)) else { return nil }
                    text = text[text.index(after: index)...]
                    return value
                }
                index = text.index(after: index)
            }
            return nil
        }

        mutating func object() -> [String: Any]? {
            guard consume("{") else { return nil }
            var result: [String: Any] = [:]
            skipWhitespace()
            if consume("}") { return result }
            while true {
                skipWhitespace()
                let key: String
                if text.hasPrefix(marker) {
                    guard let quoted = markerString() else { return nil }
                    key = quoted
                } else if text.first == "\"" {
                    guard let quoted = quotedString() else { return nil }
                    key = quoted
                } else {
                    guard let bare = identifier() else { return nil }
                    key = bare
                }
                guard consume(":"), let value = value() else { return nil }
                result[key] = value
                if consume(",") { continue }
                return consume("}") ? result : nil
            }
        }

        mutating func array() -> [Any]? {
            guard consume("[") else { return nil }
            var result: [Any] = []
            skipWhitespace()
            if consume("]") { return result }
            while true {
                guard let value = value() else { return nil }
                result.append(value)
                if consume(",") { continue }
                return consume("]") ? result : nil
            }
        }

        mutating func value() -> Any? {
            skipWhitespace()
            if text.hasPrefix(marker) {
                // 先试"数组或对象外面又包了一层定界符"：定界符、`[` 或 `{`、一个完整的结构、定界符，
                // 而且后面紧跟着的是分隔符。不成立就按普通字符串读（例如标题就是一个 "["）。
                var attempt = self
                if attempt.consumeMarker() {
                    attempt.skipWhitespace()
                    let structure: Any? = attempt.peek() == "[" ? attempt.array() : attempt.peek() == "{" ? attempt.object() : nil
                    if let structure {
                        attempt.skipWhitespace()
                        if attempt.consumeMarker() {
                            attempt.skipWhitespace()
                            if let next = attempt.peek(), ",}]".contains(next) {
                                self = attempt
                                return structure
                            }
                        }
                    }
                }
                return markerString()
            }
            switch text.first {
            case "[": return array()
            case "{": return object()
            case "\"": return quotedString()
            default:
                // 不带引号的值：数字、true / false / null；其余按文字原样。读到同一层的分隔符为止。
                let token = text.prefix(while: { !",}]".contains($0) })
                text = text.dropFirst(token.count)
                let literal = token.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !literal.isEmpty else { return nil }
                switch literal {
                case "true": return true
                case "false": return false
                case "null": return NSNull()
                default:
                    if let integer = Int(literal) { return integer }
                    if let number = Double(literal), number.isFinite { return number }
                    return literal
                }
            }
        }
    }
}
