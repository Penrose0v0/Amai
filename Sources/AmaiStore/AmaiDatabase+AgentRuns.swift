import AmaiCore
import Foundation
import GRDB

extension AmaiDatabase {
    // 运行记录：一次 Agent 运行的开始与结束，以及它的每次写入类操作是被接受还是被拒绝。
    // 只有元数据：不记录提示词、工具结果与模型输出的内容（提示词与工具目录只存摘要值）。
    // 运行记录不随"删除时间段"清理，所以 `error` 与 `rejectReason` 里不得出现内容。

    /// 记下一次运行的开始（`status = running`）。同一个标识只能开始一次。
    public func beginRun(_ run: AgentRunStart, now: Date = Date()) async throws {
        guard !run.id.isEmpty else { throw StoreError.invalidWrite("agent run id is empty") }
        try await writer.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM agent_run WHERE id = ?)", arguments: [run.id]) == false else {
                throw StoreError.invalidWrite("agent run \(run.id) already exists")
            }
            try db.execute(
                sql: """
                    INSERT INTO agent_run (id, mode, range_start, range_end, executor, model, prompt_digest, tools_digest, status, started_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    run.id, run.mode, run.rangeStart?.timeIntervalSince1970, run.rangeEnd?.timeIntervalSince1970,
                    run.executor, run.model, run.promptDigest, run.toolsDigest, AgentRunStatus.running.rawValue,
                    now.timeIntervalSince1970,
                ]
            )
        }
    }

    /// 记下一次运行的结束：状态、步数、用量，以及它读到过的最高等级。
    public func finishRun(id: String, _ result: AgentRunFinish, now: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE agent_run SET status = ?, steps = ?, input_tokens = ?, output_tokens = ?,
                        read_max_level = ?, read_unclassified = ?, finished_at = ?, error = ?, diagnostics = ?
                    WHERE id = ?
                    """,
                arguments: [
                    result.status.rawValue, result.steps, result.inputTokens, result.outputTokens,
                    result.read.level?.rawValue, result.read.unclassified, now.timeIntervalSince1970, result.error,
                    result.diagnostics, id,
                ]
            )
            guard db.changesCount > 0 else { throw StoreError.notFound(kind: "agent_run", id: id) }
        }
    }

    /// 记下一次写入类操作的结果。由执行写入工具的一方调用：上层校验（`MemoryWriter`）的拒绝与存储层的拒绝都记在这里。
    public func recordRunWrite(runId: String, _ write: AgentRunWrite, now: Date = Date()) async throws {
        try await writer.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM agent_run WHERE id = ?)", arguments: [runId]) == true else {
                throw StoreError.notFound(kind: "agent_run", id: runId)
            }
            try db.execute(
                sql: """
                    INSERT INTO agent_run_write (run_id, target_kind, target_id, operation, accepted, reject_reason, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    runId, write.targetKind, write.targetId, write.operation, write.accepted, write.rejectReason,
                    now.timeIntervalSince1970,
                ]
            )
        }
    }

    /// 一次运行的记录。运行记录是给用户本人核查用的，其他主体不可读。
    public func agentRun(id: String, as principal: AccessPrincipal) async throws -> AgentRunRecord? {
        try Self.requireOwner(principal, scope: "agent_run")
        return try await writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM agent_run WHERE id = ?", arguments: [id]).map(Self.agentRunRecord)
        }
    }

    /// 最近的运行记录（按开始时间倒序）。
    public func recentAgentRuns(limit: Int, as principal: AccessPrincipal) async throws -> [AgentRunRecord] {
        try Self.requireOwner(principal, scope: "agent_run")
        return try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM agent_run ORDER BY started_at DESC LIMIT ?", arguments: [limit]).map(Self.agentRunRecord)
        }
    }

    static func agentRunRecord(_ row: Row) -> AgentRunRecord {
        AgentRunRecord(
            id: row["id"], mode: row["mode"],
            rangeStart: (row["range_start"] as Double?).map(Date.init(timeIntervalSince1970:)),
            rangeEnd: (row["range_end"] as Double?).map(Date.init(timeIntervalSince1970:)),
            executor: row["executor"], model: row["model"],
            promptDigest: row["prompt_digest"], toolsDigest: row["tools_digest"],
            status: AgentRunStatus(rawValue: row["status"]) ?? .failed,
            steps: row["steps"], inputTokens: row["input_tokens"], outputTokens: row["output_tokens"],
            read: PrivacyFloor(
                level: (row["read_max_level"] as Int?).flatMap(PrivacyLevel.init(rawValue:)),
                unclassified: row["read_unclassified"]
            ),
            startedAt: Date(timeIntervalSince1970: row["started_at"]),
            finishedAt: (row["finished_at"] as Double?).map(Date.init(timeIntervalSince1970:)),
            error: row["error"],
            diagnostics: row["diagnostics"]
        )
    }

    /// 一次运行写了什么：它的全部写入类操作，按发生的先后。
    public func runWrites(runId: String, as principal: AccessPrincipal) async throws -> [AgentRunWrite] {
        try Self.requireOwner(principal, scope: "agent_run")
        return try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM agent_run_write WHERE run_id = ? ORDER BY id", arguments: [runId]).map { row in
                AgentRunWrite(
                    targetKind: row["target_kind"], targetId: row["target_id"], operation: row["operation"],
                    accepted: row["accepted"], rejectReason: row["reject_reason"]
                )
            }
        }
    }

    /// 只有用户本人可读的数据（历史版本、运行记录、删除预览）。
    static func requireOwner(_ principal: AccessPrincipal, scope: String) throws {
        guard principal == .owner else {
            throw StoreError.accessDenied(principal: principal.identifier, scope: scope)
        }
    }
}
