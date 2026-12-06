import Foundation

/// Gemma 4 的工具调用把字符串写在 `<|"|>` 定界符之间（`call:name{key:<|"|>文字<|"|>}`）。
///
/// 上游的解析器（mlx-swift-lm 3.32.3 的 `GemmaFunctionParser`）只在参数值**整个**是一段带定界符的字符串时去掉定界符。
/// 数组与对象里的字符串（`evidence:[<|"|>o:…<|"|>,<|"|>b:12<|"|>]`）不是合法的 JSON，解析不出来，
/// 整个值原样落回成一段文字交给工具——于是凡是带字符串数组的参数都通不过校验。记忆生成的每一次写入都要带
/// 证据数组，本地 Gemma 模型因此一条活动、一条记忆都写不进去（2026-12-07 的验证，eval/experiments/E17）。
///
/// 这里在把调用交给上层之前补上这一步：只动"以 `[` 或 `{` 开头、里面出现了定界符"的字符串值，
/// 把它按 Gemma 的写法读成数组或对象；读不出来就原样保留。普通的字符串值上游已经处理好，不会走到这里。
enum GemmaToolArguments {
    static let marker = "<|\"|>"

    /// `argumentsJSON` 是上游解析结果编码成的 JSON 对象。返回修复后的 JSON；没有需要修复的值时原样返回。
    static func repairing(_ argumentsJSON: String) -> String {
        guard argumentsJSON.contains("<|"),
              var object = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any]
        else { return argumentsJSON }
        var changed = false
        for (key, value) in object {
            guard let text = value as? String, let structured = structuredValue(text) else { continue }
            object[key] = structured
            changed = true
        }
        guard changed, let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let repaired = String(data: data, encoding: .utf8)
        else { return argumentsJSON }
        return repaired
    }

    /// 把 `[<|"|>a<|"|>,<|"|>b<|"|>]`、`{name:<|"|>x<|"|>,n:3}` 这样的文字读成数组或对象。不是这种写法时返回 nil。
    static func structuredValue(_ text: String) -> Any? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(marker), let first = trimmed.first, first == "[" || first == "{" else { return nil }

        // 先把定界符之间的字符串换成占位符，免得里面的标点干扰后面对键的处理。
        var strings: [String] = []
        var skeleton = ""
        var rest = trimmed[...]
        while let open = rest.range(of: marker) {
            skeleton += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.range(of: marker) else { return nil }
            strings.append(String(after[..<close.lowerBound]))
            skeleton += "\u{1}\(strings.count - 1)\u{1}"
            rest = after[close.upperBound...]
        }
        skeleton += rest

        // Gemma 写对象时键不带引号：补上。只匹配紧跟在 `{` 或 `,` 之后的标识符。
        if let bareKey = try? NSRegularExpression(pattern: #"([{,]\s*)([A-Za-z_][A-Za-z0-9_.\-]*)\s*:"#) {
            let range = NSRange(skeleton.startIndex..., in: skeleton)
            skeleton = bareKey.stringByReplacingMatches(in: skeleton, range: range, withTemplate: "$1\"$2\":")
        }

        // 占位符换回成 JSON 字符串。
        var json = ""
        var index = 0
        let parts = skeleton.components(separatedBy: "\u{1}")
        for (offset, part) in parts.enumerated() {
            if offset % 2 == 0 {
                json += part
            } else {
                guard let position = Int(part), position == index, position < strings.count,
                      let encoded = try? JSONEncoder().encode(strings[position]),
                      let literal = String(data: encoded, encoding: .utf8)
                else { return nil }
                json += literal
                index += 1
            }
        }
        guard index == strings.count else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(json.utf8))
    }
}
