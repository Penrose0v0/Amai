import Foundation
import GRDB

/// 感知数据的短标识：完整标识（UUID，36 个字符）在整张表里唯一的最短前缀，至少 `shortObservationIdLength` 个字符；
/// 省不下这么多字符的（较短的标识）写完整标识。
///
/// 给模型看的地方（概览、检索结果、证据列表）都写短标识：一份概览里有几十个 `o:…`，完整的 UUID 要占掉预算的四分之一。
/// 读取时短标识与完整标识等价（`observation(id:as:)` 等按唯一前缀解析），所以模型抄哪一种都行。
///
/// 为什么不用整数编号：`observation` 没有整数主键，隐式的 rowid 会在 `VACUUM` 之后改变；加一列编号要迁移这张最大的表。
/// 前缀直接来自不变的完整标识：同一条感知数据在任何工具、任何一次运行里的短标识都相同（除非之后有新的感知数据恰好
/// 与它共享前缀——8 个十六进制字符下，百万条数据里一条新数据撞上某个给定前缀的概率约为万分之二；撞上之后旧的短标识
/// 不再唯一，按"不存在"处理，模型换用新给出的标识即可）。
extension AmaiDatabase {
    public static let shortObservationIdLength = 8

    /// 一组感知数据的短标识：完整标识 → 短标识。表里没有的标识原样返回（短标识只对存在的数据有意义）。
    public func shortObservationIds(_ ids: [String]) async throws -> [String: String] {
        try await writer.read { db in
            var result: [String: String] = [:]
            for id in Set(ids) { result[id] = try Self.shortObservationId(id, in: db) }
            return result
        }
    }

    /// 与前后相邻的标识（按字节序）比较，取刚好能区分开的前缀长度。两次主键索引查询。
    static func shortObservationId(_ id: String, in db: Database) throws -> String {
        let minimum = shortObservationIdLength
        guard id.utf8.count > minimum, id.utf8.allSatisfy({ $0 < 0x80 }),
              try Bool.fetchOne(db, sql: "SELECT 1 FROM observation WHERE id = ?", arguments: [id]) == true
        else { return id }
        let previous = try String.fetchOne(db, sql: "SELECT id FROM observation WHERE id < ? ORDER BY id DESC LIMIT 1", arguments: [id])
        let next = try String.fetchOne(db, sql: "SELECT id FROM observation WHERE id > ? ORDER BY id LIMIT 1", arguments: [id])
        let shared = max(previous.map { commonPrefixLength(id, $0) } ?? 0, next.map { commonPrefixLength(id, $0) } ?? 0)
        let length = max(minimum, shared + 1)
        // 省不下几个字符时写完整标识：短标识是为 36 个字符的 UUID 准备的。
        return length > id.utf8.count - minimum ? id : String(id.prefix(length))
    }

    /// 把模型给出的感知数据标识解析成完整标识：完整标识原样；唯一的前缀（不少于 `shortObservationIdLength` 个字符）换成它的完整标识。
    /// 前缀对应多条或一条都没有时返回 nil。UUID 以大写保存，小写的写法也认。
    ///
    /// 不看访问权限：解析之后的读取照常按访问主体判定，解析不到与读不到对调用方是同一个结果。
    static func resolveObservationId(_ raw: String, in db: Database) throws -> String? {
        if try Bool.fetchOne(db, sql: "SELECT 1 FROM observation WHERE id = ?", arguments: [raw]) == true { return raw }
        guard raw.utf8.count >= shortObservationIdLength, raw.utf8.count < 64, raw.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        for candidate in Set([raw, raw.uppercased()]) {
            // 前缀范围：[prefix, prefix + U+10FFFF)。标识只含 ASCII，范围查询走主键索引。
            let ids = try String.fetchAll(
                db, sql: "SELECT id FROM observation WHERE id >= ? AND id < ? ORDER BY id LIMIT 2",
                arguments: [candidate, candidate + "\u{10FFFF}"]
            )
            if ids.count == 1 { return ids[0] }
            if ids.count > 1 { return nil }
        }
        return nil
    }

    private static func commonPrefixLength(_ a: String, _ b: String) -> Int {
        zip(a.utf8, b.utf8).prefix { $0 == $1 }.count
    }
}

/// 概览构建时按需取短标识（只取实际考虑写出的那些），同一个标识只查一次。查询出错时用完整标识：只是长一些，不会错。
final class ObservationLabelCache {
    private let db: Database
    private var cache: [String: String] = [:]

    init(_ db: Database) { self.db = db }

    func label(_ id: String) -> String {
        if let known = cache[id] { return known }
        let label = (try? AmaiDatabase.shortObservationId(id, in: db)) ?? id
        cache[id] = label
        return label
    }
}
