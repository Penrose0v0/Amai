import AmaiCore
import CryptoKit
import Foundation

/// 分词规则在 `AmaiCore.SearchTerms`，记忆检索与感知数据检索共用。
typealias MemoryTerms = SearchTerms

/// 把一个 section 切成检索用的小块。
///
/// 记忆文件里的内容本来就是一条一条的（长期记忆的条目、时间线的片段），所以按条目切、不做重叠：
/// 以 `- ` 开头的行开始一个新条目，后面不以 `- ` 开头的行（摘要、续行）跟着它；相邻的条目合并到接近上限为止。
/// section 内的小节标题（`### 项目名`）另起一块并成为这一块的标题，不同项目的条目不会混在一起。
/// 块小，命中更准，放进提示词的内容也更少。
enum MemoryChunker {
    struct Chunk: Equatable {
        let heading: String
        let content: String
        let position: Int
    }

    /// 一块的大小上限，按估算的 token 数（汉字每字 1，其余每 4 个字符 1）。
    /// 取 240：既装得下几条相关的条目，又留在小型向量模型 512 token 的输入上限之内。
    static let maxTokens = 240

    static func estimatedTokens(_ text: String) -> Int {
        var wide = 0
        var narrow = 0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x2E80 { wide += 1 } else { narrow += 1 }
        }
        return wide + (narrow + 3) / 4
    }

    static func chunks(heading: String, content: String, startingAt position: Int) -> [Chunk] {
        var chunks: [Chunk] = []
        var subheading = heading
        var current: [String] = []
        var size = 0
        func flush() {
            guard !current.isEmpty else { return }
            chunks.append(Chunk(heading: subheading, content: current.joined(separator: "\n"), position: position + chunks.count))
            current = []
            size = 0
        }
        func add(_ entry: String) {
            for part in split(entry) {
                let tokens = estimatedTokens(part)
                if size + tokens > maxTokens { flush() }
                current.append(part)
                size += tokens
            }
        }
        var entry: String?
        var isBullet = false
        for line in content.split(separator: "\n") {
            if line.hasPrefix("#") {
                // 小节标题（长期记忆里的项目名、专题名）：另起一块，并作为这一块的标题。
                if let entry { add(entry) }
                entry = nil
                isBullet = false
                flush()
                let name = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                subheading = name.isEmpty ? heading : name
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                // 每个条目单独成块：一块只讲一件事，向量不被同一天里的其他活动稀释，放进提示词的也只是相关的那一条。
                if let entry { add(entry) }
                flush()
                entry = String(line)
                isBullet = true
            } else if entry == nil || (isBullet && line.isEmpty) {
                if let entry { add(entry) }
                entry = String(line)
                isBullet = false
            } else {
                entry = (entry ?? "") + "\n" + line
            }
        }
        if let entry { add(entry) }
        flush()
        return chunks
    }

    /// 单个条目超过上限时按字符硬切（极少见：一整段没有换行的长文）。
    private static func split(_ entry: String) -> [String] {
        guard estimatedTokens(entry) > maxTokens else { return [entry] }
        var parts: [String] = []
        var current = ""
        var size = 0
        for character in entry {
            let tokens = estimatedTokens(String(character))
            if size + tokens > maxTokens, !current.isEmpty {
                parts.append(current)
                current = ""
                size = 0
            }
            current.append(character)
            size += tokens
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// 送去计算向量的文字：标题加正文。它的哈希是向量缓存的键，内容没变就不重算。
    static func embeddingText(heading: String, content: String) -> String {
        heading.isEmpty ? content : heading + "\n" + content
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
