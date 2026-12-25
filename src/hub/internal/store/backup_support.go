package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 备份与恢复用到的存储层支持（docs/host-client-architecture.md §11.4）。编排在 internal/backup；
// 这里只有必须直接读写数据库文件的部分：读一个快照（或停着的主数据库）的同步水位、补记待补做的时间范围、
// 复制对话记录。都只涉及序号、时间与标识，不涉及内容。

// DatabaseSummary 是一个数据库文件里与恢复有关的同步状态。只有序号、时间与标识。
type DatabaseSummary struct {
	// LatestTombstoneSeq：文件里最大的墓碑编号；没有墓碑时为 0。
	LatestTombstoneSeq int64
	// Streams：各发件流的确认水位。
	Streams []StreamWatermark
	// LatestCaptureTime：最晚的一次感知的时间；没有感知数据时为 nil。
	LatestCaptureTime *time.Time
	// RevokedDevices：已吊销的设备的标识。
	RevokedDevices []string
}

// StreamWatermark 是一个发件流的确认水位。
type StreamWatermark struct {
	StreamID string `json:"stream_id"`
	DeviceID string `json:"device_id"`
	AckedSeq int64  `json:"acked_seq"`
}

// InspectDatabase 只读地打开一个数据库文件，读出它的同步状态，不改动它。
//
// immutable 为 true 时按"不会再变的文件"打开（VACUUM INTO 生成的快照）：不加锁、不在旁边建出 -wal / -shm。
// 为 false 时按普通的只读连接打开（停着的主数据库，可能带着没有检查点的 WAL），读到的包含 WAL 里的内容。
// 文件不存在或不是可用的数据库时返回 domain.ErrUnusable。
func InspectDatabase(ctx context.Context, file string, immutable bool) (DatabaseSummary, error) {
	var out DatabaseSummary
	abs, err := filepath.Abs(file)
	if err != nil {
		return out, domain.Unusable("path", err)
	}
	if _, err := os.Stat(abs); err != nil {
		return out, domain.Unusable("open", err)
	}
	u := url.URL{Scheme: "file", Path: abs}
	query := "?mode=ro&_pragma=query_only(ON)&_pragma=busy_timeout(5000)"
	if immutable {
		query = "?mode=ro&immutable=1&_pragma=query_only(ON)"
	}
	db, err := sql.Open("sqlite", u.String()+query)
	if err != nil {
		return out, domain.Unusable("open", err)
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	var latest sql.NullInt64
	if err := db.QueryRowContext(ctx, "SELECT MAX(id) FROM tombstone").Scan(&latest); err != nil {
		return out, domain.Unusable("open", err)
	}
	out.LatestTombstoneSeq = latest.Int64
	rows, err := db.QueryContext(ctx, "SELECT id, device_id, acked_seq FROM ingest_stream ORDER BY device_id, id")
	if err != nil {
		return out, domain.Unusable("open", err)
	}
	for rows.Next() {
		var w StreamWatermark
		if err := rows.Scan(&w.StreamID, &w.DeviceID, &w.AckedSeq); err != nil {
			rows.Close()
			return out, domain.Unusable("open", err)
		}
		out.Streams = append(out.Streams, w)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return out, domain.Unusable("open", err)
	}
	if out.RevokedDevices, err = queryStringsQ(db, "SELECT id FROM device WHERE revoked_at IS NOT NULL ORDER BY id"); err != nil {
		return out, domain.Unusable("open", err)
	}
	var wall sql.NullFloat64
	if err := db.QueryRowContext(ctx, "SELECT MAX(wall_time) FROM capture").Scan(&wall); err != nil {
		return out, domain.Unusable("open", err)
	}
	if wall.Valid {
		t := fromUnix(wall.Float64)
		out.LatestCaptureTime = &t
	}
	return out, nil
}

// AddPendingRegeneration 记下一段待补做的时间范围（例如从备份恢复之后，备份时刻到恢复时刻之间生成的记忆不在快照里）。
// 与已有的、原因相同且完全覆盖它的范围重复时不再添加（重试恢复是幂等的）。返回是否新增了一行。
func (s *Store) AddPendingRegeneration(ctx context.Context, deviceID string, from, to time.Time, reason string, now time.Time) (bool, error) {
	if deviceID == "" || reason == "" {
		return false, domain.InvalidWrite("a pending regeneration needs a device and a reason")
	}
	if to.Before(from) {
		return false, domain.InvalidWrite("pending regeneration time range runs backwards")
	}
	start, end := toUnix(from), toUnix(to)
	added := false
	err := s.write(ctx, func(tx *sql.Tx) error {
		var covered bool
		if err := tx.QueryRow(
			`SELECT EXISTS(SELECT 1 FROM pending_regeneration
			 WHERE device_id = ? AND reason = ? AND start_time <= ? AND end_time >= ?)`,
			deviceID, reason, start, end,
		).Scan(&covered); err != nil {
			return err
		}
		if covered {
			return nil
		}
		if _, err := tx.Exec(
			"INSERT INTO pending_regeneration (device_id, start_time, end_time, reason, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)",
			deviceID, start, end, reason, toUnix(now), toUnix(now),
		); err != nil {
			return err
		}
		added = true
		return nil
	})
	return added, err
}

// Backup 把对话记录复制成一个独立的文件（VACUUM INTO）。目标已存在时拒绝。
// 对话记录不可重建（见本文件开头的说明），所以与主数据库一起备份。
func (c *ChatSessions) Backup(ctx context.Context, file string) error {
	if _, err := os.Lstat(file); err == nil {
		return domain.InvalidWrite("backup target exists")
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if _, err := c.db.ExecContext(ctx, "VACUUM INTO ?", file); err != nil {
		return fmt.Errorf("store: chat sessions backup: %w", err)
	}
	return nil
}
