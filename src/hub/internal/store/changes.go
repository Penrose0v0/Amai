package store

import (
	"context"
	"database/sql"
	"fmt"
)

// 全局变更序号（阶段 4，docs/host-client-architecture.md §5.3 的 StatusService）。
//
// 界面今天写完自己重读，并靠 AppModel 的 2 秒轮询看到别的写入；拆成 Host 与 Client 之后，界面经 ListChanges /
// WatchChanges 知道"哪些东西变了"。序号由迁移 0005 的触发器推进：每一行写入在**同一个事务里**推进 change_state.seq
// 并在 change_log 里记下实体的种类与标识（不含内容）。所以：
//   - 写入方（本包的各个写方法、摄入、记忆生成）不需要知道它，也不会漏记；
//   - 事务回滚时序号与日志一起回滚，读者不会看到没有提交的变更；
//   - 只有一个写连接，提交的顺序就是序号的顺序。
//
// 同一实体只保留最后一次变更；日志只保留最近 changeLogWindow 个序号以内的条目（触发器每 256 个序号清理一次），
// 更早的游标要求整体重读（ChangePage.ResetRequired）。
//
// 迁移编号：0003、0004 由并行的任务占用，这里用 0005；合并时在 migrations 里按编号排好。

// changeLogWindow 与迁移里 change_log_prune 触发器的常数相同。
const changeLogWindow = 10000

// 变更的实体种类（change_log.kind 的取值）与标识的写法。
const (
	// ChangeObservation：一条感知数据新增、改变（图像、事后识别）或删除。标识是感知数据标识。
	ChangeObservation = "observation"
	// ChangeObservationPrivacy：内容块或上下文字段的等级变了，涉及的感知数据范围不定。标识为空。
	ChangeObservationPrivacy = "observation_privacy"
	ChangeActivity           = "activity"
	ChangeMemory             = "memory"
	ChangeNote               = "note"
	ChangePerson             = "person"
	// ChangePersonLink：人物与记忆的关联。标识是人物标识。
	ChangePersonLink = "person_link"
	// ChangePersonMerge：合并建议与记录。标识是合并记录的编号。
	ChangePersonMerge = "person_merge"
	// ChangeGrant：授权表。标识是 "<主体>|<范围>"。
	ChangeGrant = "grant"
	// ChangeSettings：Host 的设置。标识为空。
	ChangeSettings = "settings"
	// ChangeDevice：设备的登记、吊销与墓碑确认（不含"最近联系时间"的更新）。标识是设备标识。
	ChangeDevice = "device"
	// ChangeTombstone：用户删除时间段。标识是墓碑编号。
	ChangeTombstone = "tombstone"
	// ChangeGap：数据缺口。标识是缺口编号。
	ChangeGap = "gap"
	// ChangeEvidence：来源关联。标识是 "activity:<标识>"、"memory:<标识>" 或 "person:<标识>"。
	ChangeEvidence = "evidence"
)

// Change 是变更日志里的一条：只有种类与标识。
type Change struct {
	Seq      int64
	Kind     string
	EntityID string
	// Deleted：最后一次变更是删除。
	Deleted bool
}

// ChangePage 是 ChangesSince 的结果。
type ChangePage struct {
	Changes []Change
	// Next 是下次调用用的序号。
	Next int64
	// HasMore：还有更多的变更没有返回。
	HasMore bool
	// ResetRequired：after 早于日志的保留范围（或晚于当前序号：数据库是从更早的快照恢复的）。
	// 读者应整体重读，然后从 Next 继续。此时 Changes 为空。
	ResetRequired bool
}

// ChangeSeq 返回当前的变更序号。只有数字，不带访问主体。
func (s *Store) ChangeSeq(ctx context.Context) (int64, error) {
	var seq int64
	err := s.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRow("SELECT seq FROM change_state WHERE id = 1").Scan(&seq)
	})
	if err != nil {
		return 0, fmt.Errorf("store: change seq: %w", err)
	}
	return seq, nil
}

// ChangesSince 返回序号大于 after 的变更，按序号，至多 limit 条（limit ≤ 0 时取 500）。
// 只有种类与标识，不带访问主体：内容由读者按自己的主体重读。
func (s *Store) ChangesSince(ctx context.Context, after int64, limit int) (ChangePage, error) {
	if limit <= 0 {
		limit = 500
	}
	var page ChangePage
	err := s.read(ctx, func(tx *sql.Tx) error {
		var seq, floor int64
		if err := tx.QueryRow("SELECT seq, floor FROM change_state WHERE id = 1").Scan(&seq, &floor); err != nil {
			return err
		}
		if after < floor || after > seq {
			page = ChangePage{Next: seq, ResetRequired: true}
			return nil
		}
		rows, err := tx.Query(
			"SELECT seq, kind, entity_id, deleted FROM change_log WHERE seq > ? ORDER BY seq LIMIT ?", after, limit+1)
		if err != nil {
			return err
		}
		defer rows.Close()
		page = ChangePage{Next: after}
		for rows.Next() {
			var c Change
			if err := rows.Scan(&c.Seq, &c.Kind, &c.EntityID, &c.Deleted); err != nil {
				return err
			}
			if len(page.Changes) == limit {
				page.HasMore = true
				break
			}
			page.Changes = append(page.Changes, c)
			page.Next = c.Seq
		}
		if err := rows.Err(); err != nil {
			return err
		}
		if !page.HasMore {
			// 读完了：游标直接推到当前序号（被同一实体的后续变更替换掉的序号不会再出现）。
			page.Next = seq
		}
		return nil
	})
	if err != nil {
		return ChangePage{}, fmt.Errorf("store: changes: %w", err)
	}
	return page, nil
}

// applyChangesSettings 是第五条迁移：变更序号与日志、Host 的设置表，以及推进序号的触发器。
func applyChangesSettings(tx *sql.Tx, _ float64) error {
	for _, st := range splitSchema(changesSettingsSQL) {
		if _, err := tx.Exec(st.sql); err != nil {
			return fmt.Errorf("changes-settings statement %q: %w", firstLine(st.sql), err)
		}
	}
	return nil
}
