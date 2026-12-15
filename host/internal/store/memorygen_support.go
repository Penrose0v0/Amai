package store

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/host/internal/domain"
)

// 记忆生成的调度（host/internal/memorygen 的 Scheduler）需要的几项存储层支持。Swift 里没有对应物：
// 单进程时入库是实时的、没有晚到的数据、退避只在内存里。这里只有标识、序号、时间与数量，不带访问主体。
//
//   - 入库水位：各设备"已确认到的时间"（DeviceIngestStates）。
//   - 待补做的范围：按运行实际覆盖的部分移除（CoverPendingRegenerations），以及"这一天要重新做日终"的行。
//   - 失败退避：存进游标表，进程重启后仍然有效（GenerationBackoff）。

// MARK: 入库水位

// DeviceIngestState 是一台设备的入库进度：它的发件流已经连续确认到的设备时间，以及最近一次有记录被确认是什么时候。
type DeviceIngestState struct {
	DeviceID string
	// Revoked：设备已被吊销，不会再有写入。
	Revoked bool
	// Streams：这台设备有几个发件流。0 表示它的写入不经发件流（Swift 时代的行、同进程直接写入的 local 设备），
	// 或者它登记之后从未上报过。
	Streams int
	// ConfirmedThrough：各发件流**连续确认水位以内**最新一条记录的设备时间——水位以内的采集的 wall_time，
	// 以及水位以内的缺口声明的结束时间（那一段已经确定不会再来）。水位以内还没有带时间的记录时为 nil。
	//
	// 它回答的是"这台设备的数据已经完整到了哪个时刻"：序号不大于水位的记录全部已有结论（ADR-0021 第 3 条），
	// 发件流的序号按封装的先后分配，所以水位处的记录时间之前不会再有这个流的新数据（乱序到达的记录在水位之上，不计入）。
	ConfirmedThrough *time.Time
	// LastConfirmedAt：最近一次有新记录在这台设备的发件流里得到结论的 Host 时间（ingest_stream.updated_at 的最大值）；
	// 没有发件流时为 nil。重复重发已有结论的记录不更新它。
	LastConfirmedAt *time.Time
}

// confirmedLookback：取"水位以内最新一条记录的时间"时往回看多少条。序号按封装的先后分配，时间基本随序号递增；
// 往回看一小段再取最大值，容忍相邻几条之间时间的小幅乱序（事后识别的补写也占序号，但不对应采集行）。
// 不扫描整个流：这个查询每个调度周期执行一次，流可能有几十万条记录。
const confirmedLookback = 32

// DeviceIngestStates 返回全部设备（含已吊销的）的入库进度，按登记时间。
func (s *Store) DeviceIngestStates(ctx context.Context) ([]DeviceIngestState, error) {
	var out []DeviceIngestState
	err := s.read(ctx, func(tx *sql.Tx) error {
		out = nil
		type deviceRow struct {
			id      string
			revoked bool
		}
		devices, err := queryRows(tx, func(rows *sql.Rows) (deviceRow, error) {
			var d deviceRow
			var revoked sql.NullFloat64
			err := rows.Scan(&d.id, &revoked)
			d.revoked = revoked.Valid
			return d, err
		}, "SELECT id, revoked_at FROM device ORDER BY created_at, id")
		if err != nil {
			return err
		}
		type streamRow struct {
			id      string
			acked   int64
			updated float64
		}
		for _, device := range devices {
			state := DeviceIngestState{DeviceID: device.id, Revoked: device.revoked}
			streams, err := queryRows(tx, func(rows *sql.Rows) (streamRow, error) {
				var r streamRow
				err := rows.Scan(&r.id, &r.acked, &r.updated)
				return r, err
			}, "SELECT id, acked_seq, updated_at FROM ingest_stream WHERE device_id = ? ORDER BY id", device.id)
			if err != nil {
				return err
			}
			state.Streams = len(streams)
			var confirmed, heard sql.NullFloat64
			for _, stream := range streams {
				if !heard.Valid || stream.updated > heard.Float64 {
					heard = sql.NullFloat64{Float64: stream.updated, Valid: true}
				}
				if stream.acked <= 0 {
					continue
				}
				for _, query := range []string{
					`SELECT MAX(wall_time) FROM (
					     SELECT wall_time FROM capture WHERE stream_id = ? AND stream_seq <= ?
					     ORDER BY stream_seq DESC LIMIT ?)`,
					`SELECT MAX(end_time) FROM (
					     SELECT end_time FROM gap WHERE stream_id = ? AND last_seq <= ? AND end_time IS NOT NULL
					     ORDER BY last_seq DESC LIMIT ?)`,
				} {
					var t sql.NullFloat64
					if err := tx.QueryRow(query, stream.id, stream.acked, confirmedLookback).Scan(&t); err != nil {
						return err
					}
					if t.Valid && (!confirmed.Valid || t.Float64 > confirmed.Float64) {
						confirmed = t
					}
				}
			}
			state.ConfirmedThrough = nullTime(confirmed)
			state.LastConfirmedAt = nullTime(heard)
			out = append(out, state)
		}
		return nil
	})
	return out, err
}

// MARK: 待补做的范围

const (
	// PendingReasonLateCapture：晚到的批次或事后识别的补写（摄入时记下，见 recordLateRange）。
	PendingReasonLateCapture = "late-capture"
	// PendingReasonDayClose：这一天的日终整理在晚到的数据补做之前已经做过，要重新做一次。
	// 由调度器在补做的增量运行成功之后记下（CoverPendingRegenerations 的 followUp），范围是那一天 [当天开始, 次日开始]。
	// 这种行的 device_id 为空：设备标识不允许为空，所以摄入时的合并（按设备找相邻的范围）不会碰到它。
	PendingReasonDayClose = "day-close"
)

// PendingDayClose 是一天的范围：[Start, End) 是调度器所用时区里的那一天。
type PendingDayClose struct {
	Start time.Time
	End   time.Time
}

// PendingCoverage 是 CoverPendingRegenerations 的结果。
type PendingCoverage struct {
	// Removed：完全被覆盖、移除的范围数。Trimmed：只被覆盖了一部分、缩短（或拆成两段）的范围数。
	Removed int
	Trimmed int
	// CoveredUntil：这次实际算作覆盖到的时刻（不含）。运行期间有落在范围里的新数据到达时，它早于运行的结束时间。
	CoveredUntil time.Time
	// FollowUpAdded：新记下了一条"重新做日终"的行（同一天已有时不重复记）。
	FollowUpAdded bool
}

// CoverPendingRegenerations 在一次覆盖 [from, to) 的补做运行**成功之后**调用：把晚到数据的待补做范围里被覆盖的部分移除。
// 运行没有成功（失败、取消、没做完、被系统睡眠打断）时不要调用，范围原样保留（ADR-0021 第 7 条）。
//
// 与 ResolvePendingRegenerations 的差别：
//
//   - **按实际覆盖的部分移除**。一次运行有上限（不跨天、最长两小时），范围可能更长：完全落在 [from, to) 里的移除；
//     只有一头在里面的缩短；两头都在外面的拆成两段。没有被覆盖的部分留着，由后面的运行继续。
//   - **运行开始之后才到达的数据不算被覆盖**。startedAt 是那次运行开始的 Host 时间；[from, to) 里 Host 接收时间
//     （capture.received_at）不早于它的最早一条采集之后的部分，这次运行可能没有读到，仍然留着。
//     事后识别的补写没有自己的接收时间，这里看不出来；调度器不在还有待事后识别的时间上启动补做（入库水位已经挡住）。
//   - 只处理晚到数据的行；"重新做日终"的行由 ResolvePendingDayClose 移除。
//
// followUp 非 nil、并且这次确实覆盖了一段时间时，在同一个事务里记下"这一天要重新做日终"。
func (s *Store) CoverPendingRegenerations(
	ctx context.Context, from, to, startedAt time.Time, followUp *PendingDayClose, now time.Time,
) (PendingCoverage, error) {
	if to.Before(from) {
		return PendingCoverage{}, domain.InvalidWrite("pending regeneration coverage runs backwards")
	}
	var outcome PendingCoverage
	err := s.write(ctx, func(tx *sql.Tx) error {
		outcome = PendingCoverage{}
		lower, upper := toUnix(from), toUnix(to)
		var unseen sql.NullFloat64
		if err := tx.QueryRow(
			"SELECT MIN(wall_time) FROM capture WHERE wall_time >= ? AND wall_time < ? AND received_at >= ?",
			lower, upper, toUnix(startedAt),
		).Scan(&unseen); err != nil {
			return err
		}
		if unseen.Valid && unseen.Float64 < upper {
			upper = unseen.Float64
		}
		outcome.CoveredUntil = fromUnix(upper)
		if upper <= lower {
			return nil
		}
		type pendingRow struct {
			id         int64
			device     string
			start, end float64
			reason     string
			created    float64
		}
		rows, err := queryRows(tx, func(rows *sql.Rows) (pendingRow, error) {
			var r pendingRow
			err := rows.Scan(&r.id, &r.device, &r.start, &r.end, &r.reason, &r.created)
			return r, err
		},
			`SELECT id, device_id, start_time, end_time, reason, created_at FROM pending_regeneration
			 WHERE reason <> ? AND end_time >= ? AND start_time < ? ORDER BY start_time, id`,
			PendingReasonDayClose, lower, upper)
		if err != nil {
			return err
		}
		stamp := toUnix(now)
		for _, row := range rows {
			startInside, endInside := row.start >= lower, row.end < upper
			switch {
			case startInside && endInside:
				if _, err := tx.Exec("DELETE FROM pending_regeneration WHERE id = ?", row.id); err != nil {
					return err
				}
				outcome.Removed++
				continue
			case startInside:
				_, err = tx.Exec("UPDATE pending_regeneration SET start_time = ?, updated_at = ? WHERE id = ?", upper, stamp, row.id)
			case endInside:
				_, err = tx.Exec("UPDATE pending_regeneration SET end_time = ?, updated_at = ? WHERE id = ?", lower, stamp, row.id)
			default:
				if _, err = tx.Exec("UPDATE pending_regeneration SET end_time = ?, updated_at = ? WHERE id = ?", lower, stamp, row.id); err != nil {
					return err
				}
				_, err = tx.Exec(
					"INSERT INTO pending_regeneration (device_id, start_time, end_time, reason, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)",
					row.device, upper, row.end, row.reason, row.created, stamp)
			}
			if err != nil {
				return err
			}
			outcome.Trimmed++
		}
		if err := s.fail("pending.after-cover"); err != nil {
			return err
		}
		if followUp == nil {
			return nil
		}
		dayStart, dayEnd := toUnix(followUp.Start), toUnix(followUp.End)
		var exists bool
		if err := tx.QueryRow(
			"SELECT EXISTS(SELECT 1 FROM pending_regeneration WHERE reason = ? AND start_time = ?)", PendingReasonDayClose, dayStart,
		).Scan(&exists); err != nil {
			return err
		}
		if exists {
			return nil
		}
		if _, err := tx.Exec(
			"INSERT INTO pending_regeneration (device_id, start_time, end_time, reason, created_at, updated_at) VALUES ('', ?, ?, ?, ?, ?)",
			dayStart, dayEnd, PendingReasonDayClose, stamp, stamp,
		); err != nil {
			return err
		}
		outcome.FollowUpAdded = true
		return nil
	})
	if err != nil {
		return PendingCoverage{}, err
	}
	return outcome, nil
}

// ResolvePendingDayClose 在重新做的日终运行**成功之后**调用：移除从 dayStart 开始的"重新做日终"的行。返回移除的个数。
func (s *Store) ResolvePendingDayClose(ctx context.Context, dayStart time.Time) (int, error) {
	removed := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec(
			"DELETE FROM pending_regeneration WHERE reason = ? AND start_time = ?", PendingReasonDayClose, toUnix(dayStart))
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		removed = int(n)
		return err
	})
	return removed, err
}

// MARK: 失败退避

const (
	// generationBackoffUntilCursor：退避到什么时候。是一个真正的时间点，存在游标表里。
	generationBackoffUntilCursor = "memory-generation.backoff.until"
	// generationBackoffFailuresPrefix：连续失败的次数与最近一次失败的种类。游标表只有（名字，数值）两列可用，
	// 没有文本列：种类写在名字里（`…failures:<种类>`），次数写在 position 里。同一时间至多一行。
	// 这两行只经下面三个方法读写；以后有了专门的设置 / 状态表可以搬过去。
	generationBackoffFailuresPrefix = "memory-generation.backoff.failures:"
)

// GenerationBackoff 是记忆生成失败之后的退避状态。Swift 里它只在内存里（MemoryGenerationScheduler 的
// backoffUntil 与 status.consecutiveFailures / lastFailureKind），进程重启就清零；Host 把它存进数据库。
type GenerationBackoff struct {
	// Until：在这之前不再调用引擎。已经过去的时刻表示退避期满了，但还没有一次成功的运行（连续失败的计数仍在）。
	Until time.Time
	// ConsecutiveFailures：连续计入失败的运行次数。
	ConsecutiveFailures int
	// LastFailureKind：最近一次失败的种类（固定的短代码，只用于日志与状态显示）。
	LastFailureKind string
}

// GenerationBackoff 读出退避状态；没有（从未失败，或上一次运行成功了）时为 nil。
func (s *Store) GenerationBackoff(ctx context.Context) (*GenerationBackoff, error) {
	var out *GenerationBackoff
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = readGenerationBackoff(tx)
		return err
	})
	return out, err
}

func readGenerationBackoff(tx *sql.Tx) (*GenerationBackoff, error) {
	var until float64
	err := tx.QueryRow("SELECT position FROM cursor WHERE name = ?", generationBackoffUntilCursor).Scan(&until)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	state := &GenerationBackoff{Until: fromUnix(until)}
	var name string
	var count float64
	err = tx.QueryRow(
		"SELECT name, position FROM cursor WHERE substr(name, 1, ?) = ? ORDER BY updated_at DESC, name LIMIT 1",
		len(generationBackoffFailuresPrefix), generationBackoffFailuresPrefix,
	).Scan(&name, &count)
	if errors.Is(err, sql.ErrNoRows) {
		return state, nil
	}
	if err != nil {
		return nil, err
	}
	state.ConsecutiveFailures = int(count)
	state.LastFailureKind = strings.TrimPrefix(name, generationBackoffFailuresPrefix)
	return state, nil
}

// RecordGenerationFailure 记下一次计入失败的运行：连续失败次数加一，退避到 until，种类记为 kind。一个事务。
// kind 只能是固定的短代码（写进游标的名字里），不得带任何内容。返回记下之后的状态。
func (s *Store) RecordGenerationFailure(ctx context.Context, until time.Time, kind string, now time.Time) (GenerationBackoff, error) {
	if kind == "" || len(kind) > 64 || strings.ContainsAny(kind, " \t\r\n\x00") {
		return GenerationBackoff{}, domain.InvalidWrite("generation failure kind must be a short code")
	}
	var state GenerationBackoff
	err := s.write(ctx, func(tx *sql.Tx) error {
		previous, err := readGenerationBackoff(tx)
		if err != nil {
			return err
		}
		state = GenerationBackoff{Until: fromUnix(toUnix(until)), ConsecutiveFailures: 1, LastFailureKind: kind}
		if previous != nil {
			state.ConsecutiveFailures = previous.ConsecutiveFailures + 1
		}
		if err := deleteGenerationBackoffFailures(tx); err != nil {
			return err
		}
		stamp := toUnix(now)
		if _, err := tx.Exec(
			"INSERT INTO cursor (name, position, updated_at) VALUES (?, ?, ?)",
			generationBackoffFailuresPrefix+kind, float64(state.ConsecutiveFailures), stamp,
		); err != nil {
			return err
		}
		_, err = tx.Exec(
			`INSERT INTO cursor (name, position, updated_at) VALUES (?, ?, ?)
			 ON CONFLICT(name) DO UPDATE SET position = excluded.position, updated_at = excluded.updated_at`,
			generationBackoffUntilCursor, toUnix(until), stamp,
		)
		return err
	})
	if err != nil {
		return GenerationBackoff{}, err
	}
	return state, nil
}

// ClearGenerationBackoff 在一次成功的运行之后调用：清掉退避与连续失败的计数。没有状态时什么都不做。
func (s *Store) ClearGenerationBackoff(ctx context.Context) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		if _, err := tx.Exec("DELETE FROM cursor WHERE name = ?", generationBackoffUntilCursor); err != nil {
			return err
		}
		return deleteGenerationBackoffFailures(tx)
	})
}

func deleteGenerationBackoffFailures(tx *sql.Tx) error {
	_, err := tx.Exec(
		"DELETE FROM cursor WHERE substr(name, 1, ?) = ?", len(generationBackoffFailuresPrefix), generationBackoffFailuresPrefix)
	return err
}
