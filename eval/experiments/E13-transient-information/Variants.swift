@testable import AmaiStore

/// 被比较的概览配置。`baseline` 关掉 E13 加的全部几项，等于重构基线（base-r2）的行为。
enum Variants {
    static let order = ["baseline", "ctx", "ctx+cues", "ctx+cues+refs", "full", "cues-only"]
    static let all: [String: OverviewParameters] = {
        var off = OverviewParameters()
        off.excerptPerContext = false
        off.cueBonus = 0
        off.referencePerContext = false
        off.backgroundShare = 0
        var ctx = off
        ctx.excerptPerContext = true
        var ctxCues = ctx
        ctxCues.cueBonus = 24
        var ctxCuesRefs = ctxCues
        ctxCuesRefs.referencePerContext = true
        var cuesOnly = off
        cuesOnly.cueBonus = 24
        return [
            "baseline": off, "ctx": ctx, "ctx+cues": ctxCues, "ctx+cues+refs": ctxCuesRefs,
            "full": OverviewParameters(), "cues-only": cuesOnly,
        ]
    }()
    static func extraExcerpts(_ overview: PerceptionOverview) -> [PerceptionOverview.Excerpt] {
        overview.segments.flatMap { $0.backgroundWindows.compactMap(\.excerpt) }
    }
    static func extraObservationIds(_ overview: PerceptionOverview) -> [String] {
        overview.segments.flatMap { $0.backgroundWindows.map(\.observationId) }
    }
}
