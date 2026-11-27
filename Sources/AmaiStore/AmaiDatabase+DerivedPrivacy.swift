import AmaiCore
import Foundation
import GRDB

/// 若干内容的等级合在一起的结果（方案 §4.9）：已有等级的内容里最高的那个。
///
/// **未分类的内容不参与**：感知内容刚入库时都没有 L0–L3 的等级，引用它不应让派生数据也变成未分类并一直粘住。
/// 派生数据的等级来自写入它的模型给出的分类（存为下限），再与它的关键证据里已有的等级取高——
/// 所以证据之后被调高（包括被本地检测或用户标成 L4）时，派生数据跟着变高；证据没有等级时，以模型给的为准。
/// 什么依据都没有（模型没给、证据也都没有等级）才是未分类。
struct LevelMix: Equatable, Sendable {
    /// 已有等级的内容里最高的等级。
    private(set) var highest: Int?
    /// 保留给已有的列 `privacy_floor_unclassified`；新的规则下恒为 false。
    var unclassified: Bool { false }

    init() {}

    init(highest: Int?, unclassified: Bool) {
        self.highest = highest
    }

    init(_ floor: PrivacyFloor) {
        self.init(highest: floor.level?.rawValue, unclassified: false)
    }

    /// 并入一段内容的等级；nil（未分类）不改变结果。
    mutating func add(level: Int?) {
        if let level { highest = max(highest ?? level, level) }
    }

    mutating func add(_ other: LevelMix) {
        add(level: other.highest)
    }

    /// 什么都没有并入：没有模型给的等级，也没有任何带等级的有效关键证据。
    var isEmpty: Bool { highest == nil }

    /// 写进 `privacy_level` 的值；nil 表示未分类。
    var level: Int? { highest }

    /// 一个已保存的等级的高低；未分类排在最低——任何明确的等级都可以替换它。
    static func rank(_ level: Int?) -> Double {
        level.map(Double.init) ?? -1
    }
}

/// 来源里发生了等级变化的东西。传给 `propagatePrivacy(from:)`。
public enum PrivacyChange: Sendable, Hashable {
    /// 一个内容块的等级变了（`setBlockPrivacy`）。
    case block(Int64)
    /// 一条感知数据所在上下文的字段（应用、窗口标题）的等级变了（`setContextPrivacy`）：同一上下文的所有感知数据都受影响。
    case observationContext(observationId: String)
    /// 一条感知数据的各内容块与上下文字段都变了（`setObservationPrivacy`）。
    case observation(String)
    /// 一条活动的等级变了。
    case activity(String)
}

extension AmaiDatabase {
    // MARK: - 用户设定等级

    /// 用户手动设定一条活动的等级（L0–L4）。之后不再随来源变化；引用它的记忆随之重新计算。
    /// 这是唯一能把等级调低、或直接设成 L4 的入口：模型的写入只能声明 L0–L3（`DerivedPrivacy.inherited`），而且只升不降。
    ///
    /// 用户的设定取代此前记下的下限（模型过去声明的等级、已失效证据的等级）：否则用户调低之后，
    /// 下一次 Agent 改写哪怕声明的等级不高于用户设的，也会被旧的下限顶回调低之前的等级。
    public func setActivityPrivacy(id: String, level: PrivacyLevel) async throws {
        let id = Self.canonicalActivityId(id) ?? id
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE activity SET privacy_level = ?, privacy_basis = 'user', privacy_floor = NULL, privacy_floor_unclassified = 0
                    WHERE id = ?
                    """,
                arguments: [level.rawValue, id]
            )
            guard db.changesCount > 0 else { throw StoreError.notFound(kind: "activity", id: id) }
            try Self.propagatePrivacy(from: [.activity(id)], in: db)
        }
    }

    /// 用户手动设定一条记忆的等级（L0–L4）。之后不再随来源变化；此前记下的下限同样被取代。
    public func setMemoryPrivacy(id: String, level: PrivacyLevel) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE memory SET privacy_level = ?, privacy_basis = 'user', privacy_floor = NULL, privacy_floor_unclassified = 0
                    WHERE id = ?
                    """,
                arguments: [level.rawValue, id]
            )
            guard db.changesCount > 0 else { throw StoreError.notFound(kind: "memory", id: id) }
        }
    }

    /// 用户手动设定一条笔记的等级。
    public func setNotePrivacy(id: String, level: PrivacyLevel) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE note SET privacy_level = ?, privacy_basis = 'user' WHERE id = ?", arguments: [level.rawValue, id]
            )
            guard db.changesCount > 0 else { throw StoreError.notFound(kind: "note", id: id) }
        }
    }

    // MARK: - 传播

    /// 来源的等级变化之后调用：沿来源关联反向找到所有受影响的、等级为"继承"的派生数据并重新计算，
    /// 先活动、再记忆，逐层传播。用户设定的与规则给定的等级不动。返回等级发生变化的派生数据条数。
    ///
    /// 设置感知数据等级的接口（`setBlockPrivacy`、`setContextPrivacy`、`setObservationPrivacy`）目前不会自己调用它，
    /// 需要由调用方在设置之后触发；成批重新分类之后用 `recalculateInheritedPrivacy()` 更合适。
    @discardableResult
    public func propagatePrivacy(from changes: [PrivacyChange]) async throws -> Int {
        guard !changes.isEmpty else { return 0 }
        let changed = try await writer.write { db in
            try Self.propagatePrivacy(from: changes, in: db)
        }
        if changed > 0 { log.info("privacy propagated to \(changed) derived rows") }
        return changed
    }

    /// 把所有"继承"得到的等级重新算一遍（先全部活动，再全部记忆）。
    /// 用于成批改动感知数据的等级之后（本地 L4 规则升级后的重新检查、模型成批回写内容块的分类）：
    /// 逐块传播要为每个内容块各查一次，这里只按派生数据的条数计。
    @discardableResult
    public func recalculateInheritedPrivacy() async throws -> Int {
        let changed = try await writer.write { db in
            var changed = 0
            for kind in ["activity", "memory"] {
                for id in try String.fetchAll(db, sql: "SELECT id FROM \(kind) WHERE privacy_basis = 'inherited' ORDER BY seq") {
                    let ref: DerivedRef = kind == "activity" ? .activity(id) : .memory(id)
                    if try Self.recalculatePrivacy(of: ref, in: db) { changed += 1 }
                }
            }
            return changed
        }
        if changed > 0 { log.info("privacy recalculated for \(changed) derived rows") }
        return changed
    }

    @discardableResult
    static func propagatePrivacy(from changes: [PrivacyChange], in db: Database) throws -> Int {
        var activities = Set<String>()
        var memories = Set<String>()
        func collect(_ sources: [DerivedRef]) {
            for source in sources {
                switch source {
                case .activity(let id): activities.insert(id)
                case .memory(let id): memories.insert(id)
                }
            }
        }
        // 一个内容块的等级既影响直接引用它的派生数据，也影响引用了"含有它的感知数据"的派生数据。
        func collect(block id: Int64) throws {
            collect(try keySources(of: "block", where: "l.to_id = ?", arguments: [String(id)], in: db))
            collect(try keySources(
                of: "observation",
                where: """
                    l.to_id IN (SELECT o.id FROM content_block cb JOIN observation o ON o.text_content_id = cb.content_id
                                WHERE cb.block_id = ?
                                UNION
                                SELECT o.id FROM content_block cb JOIN observation o ON o.ax_content_id = cb.content_id
                                WHERE cb.block_id = ?)
                    """,
                arguments: [id, id], in: db
            ))
        }
        func collect(contextOf observationId: String) throws {
            collect(try keySources(
                of: "observation",
                where: "l.to_id IN (SELECT id FROM observation WHERE context_id = (SELECT context_id FROM observation WHERE id = ?))",
                arguments: [observationId], in: db
            ))
        }
        for change in changes {
            switch change {
            case .block(let id):
                try collect(block: id)
            case .observationContext(let observationId):
                try collect(contextOf: observationId)
            case .observation(let observationId):
                try collect(contextOf: observationId)
                let blockIds = try Int64.fetchAll(
                    db,
                    sql: """
                        SELECT cb.block_id FROM observation o
                        JOIN content_block cb ON cb.content_id IN (o.text_content_id, o.ax_content_id)
                        WHERE o.id = ?
                        """,
                    arguments: [observationId]
                )
                for id in blockIds { try collect(block: id) }
            case .activity(let id):
                collect(try keySources(of: "activity", where: "l.to_id = ?", arguments: [canonicalActivityId(id) ?? id], in: db))
            }
        }
        var changed = 0
        // 先活动：活动的等级变了，引用它的记忆才需要重新计算。
        for id in activities.sorted() where try recalculatePrivacy(of: .activity(id), in: db) {
            changed += 1
            collect(try keySources(of: "activity", where: "l.to_id = ?", arguments: [id], in: db))
        }
        for id in memories.sorted() where try recalculatePrivacy(of: .memory(id), in: db) {
            changed += 1
        }
        return changed
    }

    /// 以有效的关键证据引用了某类终点的派生数据。
    private static func keySources(
        of kind: String, where condition: String, arguments: StatementArguments, in db: Database
    ) throws -> [DerivedRef] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT DISTINCT l.from_kind, l.from_id FROM link l
                WHERE l.to_kind = ? AND l.role = 'key' AND l.state = 'valid' AND \(condition)
                """,
            arguments: [kind] + arguments
        ).map { row in
            let id: String = row["from_id"]
            return (row["from_kind"] as String) == "activity" ? .activity(id) : .memory(id)
        }
    }

    // MARK: - 计算

    /// 重新计算一条派生数据的等级：下限（写入方给的等级）与有效关键证据里已有等级的最高者；
    /// 两者都没有时是未分类。没有等级的证据不参与。只对"继承"的行生效。返回等级是否变了。
    @discardableResult
    static func recalculatePrivacy(of ref: DerivedRef, in db: Database) throws -> Bool {
        guard let row = try privacyRow(of: ref, in: db), row.basis == PrivacyBasis.inherited.storageValue else { return false }
        var mix = row.floor
        mix.add(try evidenceMix(of: ref, in: db))
        guard mix.level != row.level else { return false }
        try db.execute(sql: "UPDATE \(ref.kind) SET privacy_level = ? WHERE id = ?", arguments: [mix.level, ref.id])
        return true
    }

    /// 重新计算；等级变了的是活动时，继续传播到引用它的记忆。
    static func refreshPrivacy(of ref: DerivedRef, in db: Database) throws {
        guard try recalculatePrivacy(of: ref, in: db) else { return }
        if case .activity(let id) = ref {
            try propagatePrivacy(from: [.activity(id)], in: db)
        }
    }

    /// 一条派生数据全部有效关键证据里已有等级的最高者。
    static func evidenceMix(of ref: DerivedRef, in db: Database) throws -> LevelMix {
        var mix = LevelMix()
        let rows = try Row.fetchAll(
            db, sql: "SELECT to_kind, to_id FROM link WHERE from_kind = ? AND from_id = ? AND role = 'key' AND state = 'valid'",
            arguments: [ref.kind, ref.id]
        )
        for row in rows {
            // 标为有效的关联找不到终点（不应出现）：与没有等级的证据一样，不参与。
            if let target = try targetMix(kind: row["to_kind"], id: row["to_id"], in: db) { mix.add(target) }
        }
        return mix
    }

    /// 一个证据的等级。内容块取它自己的；感知数据取它的内容块与上下文字段（应用、窗口标题）里已有等级的最高者——
    /// 其中任何一处被标成 L4，整条感知数据就是 L4；活动取它自己的。没有等级的部分不参与；终点不存在时返回 nil。
    static func targetMix(kind: String, id: String, in db: Database) throws -> LevelMix? {
        var mix = LevelMix()
        switch kind {
        case "activity":
            guard let row = try Row.fetchOne(db, sql: "SELECT privacy_level FROM activity WHERE id = ?", arguments: [id]) else { return nil }
            mix.add(level: row["privacy_level"])
        case "block":
            guard let blockId = Int64(id),
                  let row = try Row.fetchOne(db, sql: "SELECT privacy_level FROM block WHERE id = ?", arguments: [blockId])
            else { return nil }
            mix.add(level: row["privacy_level"])
        case "observation":
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT o.text_content_id, o.ax_content_id, x.app_name, x.bundle_id, x.window_title, x.app_level, x.title_level
                    FROM observation o JOIN context x ON x.id = o.context_id WHERE o.id = ?
                    """,
                arguments: [id]
            ) else { return nil }
            // "用了哪个应用"与窗口标题也是内容；没有这个字段时不参与。
            if (row["app_name"] as String?) != nil || (row["bundle_id"] as String?) != nil { mix.add(level: row["app_level"]) }
            if (row["window_title"] as String?) != nil { mix.add(level: row["title_level"]) }
            // 文字识别与辅助功能两份内容都算：整条引用的感知数据，等级取其中全部内容块的最高者。
            for contentId in [row["text_content_id"] as Int64?, row["ax_content_id"] as Int64?].compactMap({ $0 }) {
                mix.add(level: try Int.fetchOne(
                    db,
                    sql: """
                        SELECT MAX(b.privacy_level) FROM content_block cb JOIN block b ON b.id = cb.block_id
                        WHERE cb.content_id = ?
                        """,
                    arguments: [contentId]
                ))
            }
        default:
            return nil
        }
        return mix
    }

    // MARK: - 写入时的等级

    struct PrivacyRow {
        var level: Int?
        var basis: String?
        var floor: LevelMix
    }

    static func privacyRow(of ref: DerivedRef, in db: Database) throws -> PrivacyRow? {
        try Row.fetchOne(
            db,
            sql: "SELECT privacy_level, privacy_basis, privacy_floor, privacy_floor_unclassified FROM \(ref.kind) WHERE id = ?",
            arguments: [ref.id]
        ).map { row in
            PrivacyRow(
                level: row["privacy_level"], basis: row["privacy_basis"],
                floor: LevelMix(highest: row["privacy_floor"], unclassified: row["privacy_floor_unclassified"])
            )
        }
    }

    private static func store(floor: LevelMix, of ref: DerivedRef, in db: Database) throws {
        try db.execute(
            sql: "UPDATE \(ref.kind) SET privacy_floor = ?, privacy_floor_unclassified = ? WHERE id = ?",
            arguments: [floor.highest, floor.unclassified, ref.id]
        )
    }

    /// 谁可以用哪种方式给出等级。
    /// - Agent（模型）只能用 `.inherited(floor:)` 声明它的分类：这样存储层才能保证它的改写只升不降、不低于关键证据。
    /// - 声明的等级只能是 L0–L3。L4 回答的是"能不能发给云端模型"，只来自本地检测与用户手动设定，不由写入方声明。
    /// - `user` 这个依据只有用户本人能用。
    static func validate(_ privacy: DerivedPrivacy, by author: WriteAuthor) throws {
        switch privacy {
        case .inherited(let floor):
            try validate(declared: floor)
        case .fixed(let verdict):
            if case .agent = author {
                throw StoreError.invalidWrite("an agent cannot fix a privacy level; pass the model's classification as .inherited(floor:)")
            }
            if verdict.basis == .inherited {
                throw StoreError.invalidWrite("an inherited privacy level is computed by the store; pass .inherited(floor:)")
            }
            if verdict.basis == .user, !author.isUser {
                throw StoreError.invalidWrite("only the user can set a privacy level with basis 'user'")
            }
            if verdict.level == .cloudProhibited, !author.isUser, !verdict.basis.isCloudCheck {
                throw StoreError.invalidWrite("L4 comes only from the local cloud-prohibition check or from the user")
            }
        }
    }

    /// 写入方声明的等级（模型的 L0–L3 分类）。
    static func validate(declared floor: PrivacyFloor) throws {
        if let level = floor.level, !PrivacyLevel.semanticLevels.contains(level.rawValue) {
            throw StoreError.invalidWrite("a declared privacy level must be L0–L3; L4 comes only from the local cloud-prohibition check or from the user")
        }
    }

    /// 新建的行：写入给定的等级，或把写入方声明的等级记为下限、再与已经写入的关键证据取高。来源关联要先写好。
    static func applyInitialPrivacy(_ privacy: DerivedPrivacy, to ref: DerivedRef, in db: Database) throws {
        switch privacy {
        case .fixed(let verdict):
            try db.execute(
                sql: "UPDATE \(ref.kind) SET privacy_level = ?, privacy_basis = ? WHERE id = ?",
                arguments: [verdict.level?.rawValue, verdict.basis.storageValue, ref.id]
            )
        case .inherited(let floor):
            let mix = LevelMix(floor)
            try db.execute(
                sql: """
                    UPDATE \(ref.kind) SET privacy_level = NULL, privacy_basis = 'inherited',
                        privacy_floor = ?, privacy_floor_unclassified = ? WHERE id = ?
                    """,
                arguments: [mix.highest, mix.unclassified, ref.id]
            )
            try recalculatePrivacy(of: ref, in: db)
        }
    }

    /// 非用户的写入改写了一条已有的派生数据之后调用（来源关联要先写好）。等级只升不降，调低只能由用户来做：
    /// - 继承的行：这次声明的等级并入下限（取高），再重新计算；
    /// - 明确给定等级的行（用户设定的、规则给的初值）：这次声明的等级或关键证据高于现有等级时抬高并转为继承——
    ///   原来的等级是给旧内容定的，不能替模型判为更敏感的新内容担保；不高于时保持不动。
    ///   没有等级的行排在最低，任何明确的等级都可以替换它；
    /// - 调用方给的是规则初值（`.fixed`）时：只替换规则给的初值，不动用户设定的与继承得到的，也不冲掉本地检测给的 L4。
    /// 返回等级是否变了。
    static func applyRewritePrivacy(_ privacy: DerivedPrivacy, to ref: DerivedRef, in db: Database) throws -> Bool {
        guard let row = try privacyRow(of: ref, in: db) else { return false }
        let inherited = PrivacyBasis.inherited.storageValue
        switch privacy {
        case .fixed(let verdict):
            // 继承的行仍然由继承决定（这次写入可能带来了新的关键证据）；用户设定的不动。
            if row.basis == inherited { return try recalculatePrivacy(of: ref, in: db) }
            if row.basis == PrivacyBasis.user.storageValue { return false }
            // 本地检测给的 L4 只能由本地检测自己（规则升级后重新检查）或用户撤掉，别的规则给的初值冲不掉它。
            if row.level == PrivacyLevel.cloudProhibited.rawValue, !verdict.basis.isCloudCheck { return false }
            try db.execute(
                sql: "UPDATE \(ref.kind) SET privacy_level = ?, privacy_basis = ? WHERE id = ?",
                arguments: [verdict.level?.rawValue, verdict.basis.storageValue, ref.id]
            )
            return verdict.level?.rawValue != row.level
        case .inherited(let floor):
            var newFloor = row.floor
            newFloor.add(LevelMix(floor))
            if row.basis == inherited {
                if newFloor != row.floor { try store(floor: newFloor, of: ref, in: db) }
                return try recalculatePrivacy(of: ref, in: db)
            }
            var mix = newFloor
            mix.add(try evidenceMix(of: ref, in: db))
            guard !mix.isEmpty, LevelMix.rank(mix.level) > LevelMix.rank(row.level) else {
                if newFloor != row.floor { try store(floor: newFloor, of: ref, in: db) }
                return false
            }
            // 旧内容的等级并进下限：之后证据的等级被调低时，这一行也不会低于它原来的等级。
            if row.basis != nil { newFloor.add(level: row.level) }
            try store(floor: newFloor, of: ref, in: db)
            try db.execute(sql: "UPDATE \(ref.kind) SET privacy_basis = 'inherited' WHERE id = ?", arguments: [ref.id])
            try recalculatePrivacy(of: ref, in: db)
            return true
        }
    }

    /// 把失去的证据的等级并进下限：来源被删除或过期之后，派生数据的等级保持失效前的值，不因来源消失而降低
    ///（包括 L4：证据没了，由它派生的内容仍然不能发给云端）。失去的证据没有等级时没有可并入的东西，
    /// 它本来也没有参与过这条派生数据的等级。
    static func foldIntoFloor(_ lost: LevelMix, of ref: DerivedRef, in db: Database) throws {
        guard !lost.isEmpty, let row = try privacyRow(of: ref, in: db) else { return }
        var floor = row.floor
        floor.add(lost)
        if floor != row.floor { try store(floor: floor, of: ref, in: db) }
    }
}
