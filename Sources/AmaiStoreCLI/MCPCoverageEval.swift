import AmaiCore
import AmaiPrivacy
import AmaiPrivacyEval
import AmaiStore
import Foundation

/// MCP 屏幕检索的覆盖率（2026-11-28）：检索前的按需分类限流之后，下游还能拿到多少用户本人能看到的结果。
///
/// 与 `AmaiMCPServer` 的 `search_observations` 同一条路径：按用户本人的视角找候选（条数上限的两倍）→ 把候选里未分类的分好
/// → 按下游主体的权限检索。分类器换成本机的规则基线（不外发、几乎没有延迟），所以这里量的只是"限流让哪些内容没有分类"，
/// 不是分类准确率。分类结果会写进数据库，所以每种限流方式要用一份新的副本。
enum MCPCoverageEval {
    static let principal = AccessPrincipal.external("mcp:coverage-eval")

    static func run(store: String?, terms: String?, cap: String?, matched: Bool, level: PrivacyLevel) async throws {
        guard let store, let terms else { fail("用法：amai-store mcp-coverage-eval --store <副本目录> --terms <词表文件> [--cap <n>|none]") }
        let directory = URL(fileURLWithPath: (store as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        if let production = try? AmaiPaths.standard().store.standardizedFileURL, directory.resolvingSymlinksInPath() == production.resolvingSymlinksInPath() {
            fail("只能用在副本上：分类结果会写进数据库")
        }
        let words = try String(contentsOfFile: (terms as NSString).expandingTildeInPath, encoding: .utf8)
            .split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        let limit: Int? = cap == nil || cap == "none" ? nil : Int(cap!)
        let database = try AmaiDatabase(directory: directory)
        try await database.setGrant(principal: principal, scope: .observation, maxLevel: level, sensitiveConfirmed: level == .sensitive, allowsImages: false)
        let service = PrivacyClassificationService(store: database) {
            .available(.init(classifier: RuleBaselinePrivacyClassifier(), principalName: nil))
        }

        var ownerHits = 0, downstreamHits = 0, queriesWithLoss = 0, emptyForOwner = 0
        var requested = 0, classified = 0
        var milliseconds: [Int] = []
        for word in words {
            var query = ObservationQuery()
            query.keywords = word
            query.limit = 20
            var candidates = query
            candidates.limit = min(100, query.limit * 2)
            let ids = try await database.searchObservations(candidates, as: .owner).map(\.id)
            let started = Date()
            // 与 MCP 相同：--matched 时只分命中的块与相邻的块；否则按窗口限量分。
            let outcome = matched
                ? await service.classify(
                    blocks: try await database.pendingBlocksMatching(word, inObservations: ids, neighbors: 2, limit: 400), trigger: "eval:coverage"
                )
                : await service.classify(observations: ids, trigger: "eval:coverage", principal: nil, pendingBlocksPerContext: limit)
            milliseconds.append(Int(Date().timeIntervalSince(started) * 1000))
            requested += outcome.requested
            classified += outcome.classified
            let owner = try await database.searchObservations(query, as: .owner).count
            let downstream = try await database.searchObservations(query, as: principal).count
            if owner == 0 { emptyForOwner += 1 }
            ownerHits += owner
            downstreamHits += downstream
            if downstream < owner { queriesWithLoss += 1 }
        }
        let sorted = milliseconds.sorted()
        func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "-" : String(format: "%.1f%%", 100 * Double(a) / Double(b)) }
        print("\(matched ? "只分命中的块与相邻 2 块" : "限流 \(limit.map { "\($0) 块 / 上下文" } ?? "无")") · 下游上限 L\(level.rawValue) · 查询 \(words.count) 个（用户本人无结果 \(emptyForOwner) 个）")
        print("结果：用户本人 \(ownerHits) 条，下游 \(downstreamHits) 条（\(pct(downstreamHits, ownerHits))）；有损失的查询 \(queriesWithLoss) 个")
        print("分类：请求 \(requested) 块，分好 \(classified) 块；每次检索的分类耗时 p50 \(sorted.isEmpty ? 0 : sorted[sorted.count / 2]) ms")
    }
}
