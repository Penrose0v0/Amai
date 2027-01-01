package store

import (
	"context"
	"database/sql"
	"errors"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 运行记录：一次 Agent 运行的开始与结束，以及它的每次写入类操作是被接受还是被拒绝。
// 只有元数据：不记录提示词、工具结果与模型输出的内容（提示词与工具目录只存摘要值）。
// 运行记录不随"删除时间段"清理，所以 Error、RejectReason 与 Diagnostics 里不得出现内容。
// 读取只给用户本人（不变式 26）。对应 AmaiDatabase+AgentRuns.swift。
//
// 审计由调用方写：存储层的写接口自己不记审计。

// InterruptedRunError 是运行记录里的 error：进程在运行途中退出（崩溃、被强行结束），没来得及写 FinishRun。
const InterruptedRunError = "interrupted"

// BeginRun 记下一次运行的开始（status = running）。同一个标识只能开始一次：查重与写入在同一个写事务里。
func (s *Store) BeginRun(ctx context.Context, run AgentRunStart, now time.Time) error {
	if run.ID == "" {
		return domain.InvalidWrite("agent run id is empty")
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		exists, err := existsRow(tx, "SELECT 1 FROM agent_run WHERE id = ?", run.ID)
		if err != nil {
			return err
		}
		if exists {
			return domain.InvalidWrite("agent run " + run.ID + " already exists")
		}
		_, err = tx.Exec(
			`INSERT INTO agent_run (id, mode, range_start, range_end, executor, model, prompt_digest, tools_digest, status, started_at)
			 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			run.ID, run.Mode, nullTimeArg(run.RangeStart), nullTimeArg(run.RangeEnd), run.Executor, nullString(run.Model),
			nullString(run.PromptDigest), nullString(run.ToolsDigest), string(RunRunning), toUnix(now))
		return err
	})
}

// FinishRun 记下一次运行的结束：状态、步数、用量，以及它读到过的最高等级。
func (s *Store) FinishRun(ctx context.Context, id string, result AgentRunFinish, now time.Time) error {
	if result.Read.Level != nil && !result.Read.Level.Valid() {
		return domain.InvalidWrite("privacy level out of range")
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec(
			`UPDATE agent_run SET status = ?, steps = ?, input_tokens = ?, output_tokens = ?,
			     read_max_level = ?, read_unclassified = ?, finished_at = ?, error = ?, diagnostics = ?
			 WHERE id = ?`,
			string(result.Status), result.Steps, result.InputTokens, result.OutputTokens, levelArg(result.Read.Level),
			result.Read.Unclassified, toUnix(now), nullString(result.Error), nullString(result.Diagnostics), id)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return domain.NotFound("agent_run", id)
		}
		return nil
	})
}

// CloseInterruptedRuns 收尾上一次进程留下的、停在 running 的运行：记为 failed（error = interrupted），结束时间取收尾的时刻。
// 只在启动时、调度器开始之前调用；startedBefore 取本进程启动的时刻，本进程自己发起的运行不受影响。
// 重试不在这里：记忆生成的游标只在运行做完后前移，中断的那段时间下一次照常重跑；
// 中断前已经被接受的写入保留（每一次都经过校验并记入审计），重跑时模型会读到它们并在其上更新。返回收尾的条数。
func (s *Store) CloseInterruptedRuns(ctx context.Context, startedBefore, now time.Time) (int, error) {
	closed := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec(
			"UPDATE agent_run SET status = ?, finished_at = ?, error = ? WHERE status = ? AND started_at < ?",
			string(RunFailed), toUnix(now), InterruptedRunError, string(RunRunning), toUnix(startedBefore))
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		closed = int(n)
		return nil
	})
	if err != nil {
		return 0, err
	}
	return closed, nil
}

// RecordRunWrite 记下一次写入类操作的结果。由执行写入工具的一方调用：上层校验的拒绝与存储层的拒绝都记在这里。
func (s *Store) RecordRunWrite(ctx context.Context, runID string, write AgentRunWrite, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		exists, err := existsRow(tx, "SELECT 1 FROM agent_run WHERE id = ?", runID)
		if err != nil {
			return err
		}
		if !exists {
			return domain.NotFound("agent_run", runID)
		}
		_, err = tx.Exec(
			`INSERT INTO agent_run_write (run_id, target_kind, target_id, operation, accepted, reject_reason, created_at)
			 VALUES (?, ?, ?, ?, ?, ?, ?)`,
			runID, write.TargetKind, nullString(write.TargetID), write.Operation, write.Accepted, nullString(write.RejectReason), toUnix(now))
		return err
	})
}

const agentRunColumns = `id, mode, range_start, range_end, executor, model, prompt_digest, tools_digest, status, steps,
	input_tokens, output_tokens, read_max_level, read_unclassified, started_at, finished_at, error, diagnostics`

func scanAgentRun(row rowScanner) (AgentRunRecord, error) {
	var r AgentRunRecord
	var rangeStart, rangeEnd, finishedAt sql.NullFloat64
	var model, promptDigest, toolsDigest, runError, diagnostics sql.NullString
	var status string
	var readLevel sql.NullInt64
	var startedAt float64
	err := row.Scan(&r.ID, &r.Mode, &rangeStart, &rangeEnd, &r.Executor, &model, &promptDigest, &toolsDigest, &status, &r.Steps,
		&r.InputTokens, &r.OutputTokens, &readLevel, &r.Read.Unclassified, &startedAt, &finishedAt, &runError, &diagnostics)
	if err != nil {
		return r, err
	}
	r.RangeStart, r.RangeEnd, r.FinishedAt = nullTime(rangeStart), nullTime(rangeEnd), nullTime(finishedAt)
	r.Model, r.PromptDigest, r.ToolsDigest = stringPointer(model), stringPointer(promptDigest), stringPointer(toolsDigest)
	r.Status = parseRunStatus(status)
	r.Read.Level = levelPointer(readLevel)
	r.StartedAt = fromUnix(startedAt)
	r.Error, r.Diagnostics = stringPointer(runError), stringPointer(diagnostics)
	return r, nil
}

// AgentRun 返回一次运行的记录；不存在时为 nil。运行记录是给用户本人核查用的，其他主体不可读。
func (s *Store) AgentRun(ctx context.Context, principal domain.Principal, id string) (*AgentRunRecord, error) {
	if err := requireOwner(principal, "agent_run"); err != nil {
		return nil, err
	}
	var record *AgentRunRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		r, err := scanAgentRun(tx.QueryRow("SELECT "+agentRunColumns+" FROM agent_run WHERE id = ?", id))
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		record = &r
		return nil
	})
	if err != nil {
		return nil, err
	}
	return record, nil
}

// RecentAgentRuns 返回最近的运行记录（按开始时间倒序）。只给用户本人。
func (s *Store) RecentAgentRuns(ctx context.Context, principal domain.Principal, limit int) ([]AgentRunRecord, error) {
	if err := requireOwner(principal, "agent_run"); err != nil {
		return nil, err
	}
	var out []AgentRunRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryRows(tx, func(rows *sql.Rows) (AgentRunRecord, error) { return scanAgentRun(rows) },
			"SELECT "+agentRunColumns+" FROM agent_run ORDER BY started_at DESC LIMIT ?", limit)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// RunWrites 返回一次运行写了什么：它的全部写入类操作，按发生的先后。只给用户本人。
func (s *Store) RunWrites(ctx context.Context, principal domain.Principal, runID string) ([]AgentRunWrite, error) {
	if err := requireOwner(principal, "agent_run"); err != nil {
		return nil, err
	}
	var out []AgentRunWrite
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryRows(tx, func(rows *sql.Rows) (AgentRunWrite, error) {
			var w AgentRunWrite
			var targetID, reason sql.NullString
			err := rows.Scan(&w.TargetKind, &targetID, &w.Operation, &w.Accepted, &reason)
			w.TargetID, w.RejectReason = stringPointer(targetID), stringPointer(reason)
			return w, err
		}, "SELECT target_kind, target_id, operation, accepted, reject_reason FROM agent_run_write WHERE run_id = ? ORDER BY id", runID)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// ShortestExceededRun 返回覆盖 at 这一刻、因为超出步数、预算或时间而没有做完的运行里，范围最短的那次有多长；没有时为 0。
// 只有时长，没有内容。记忆生成用它把下一批切小。
func (s *Store) ShortestExceededRun(ctx context.Context, mode string, at time.Time) (time.Duration, error) {
	var seconds sql.NullFloat64
	// 范围的起点与游标是同一个时刻的两次换算，可能差不到一毫秒。一次运行总是晚于它的范围开始，用 started_at 的索引。
	moment := toUnix(at)
	err := s.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRow(
			`SELECT MIN(range_end - range_start) FROM agent_run
			 WHERE started_at >= ? AND mode = ? AND status IN (?, ?, ?) AND range_start <= ? AND range_end > ?`,
			moment, mode, string(RunMaxSteps), string(RunBudget), string(RunTimeout), moment+0.001, moment+0.001,
		).Scan(&seconds)
	})
	if err != nil || !seconds.Valid {
		return 0, err
	}
	return time.Duration(seconds.Float64 * float64(time.Second)), nil
}
