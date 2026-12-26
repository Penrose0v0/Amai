package store

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 多设备与同步的状态（ADR-0021）：设备、发件流的确认水位、缺口、设备确认到的墓碑、待补做的时间范围。
// Swift 里没有对应物。这里的读取只返回标识、序号、时间与数量，不带访问主体。

// Device 是一台设备。
type Device struct {
	ID       string
	Name     string
	Platform string
	// Roles：sensor（只能上报与读自己的同步状态）、owner（界面，可读写全部）。
	Roles []string
	// KeyFingerprint：公钥指纹；同机自动登记的设备为空。
	KeyFingerprint string
	// PublicKey：设备公钥（P-256，X9.63 未压缩格式）；同机自动登记的设备为空。
	PublicKey  []byte
	CreatedAt  time.Time
	LastSeenAt *time.Time
	RevokedAt  *time.Time
	// TombstoneAcked：这台设备确认处理到的墓碑编号；0 表示还没有确认过。
	TombstoneAcked int64
}

// RegisterDevice 登记一台设备，或更新已有设备的名称、平台、角色与指纹（配对与同机自动登记时调用）。
// 已吊销的设备不会因此恢复。
func (s *Store) RegisterDevice(ctx context.Context, d Device, now time.Time) error {
	if d.ID == "" {
		return domain.InvalidWrite("device id is empty")
	}
	var fingerprint any
	if d.KeyFingerprint != "" {
		fingerprint = d.KeyFingerprint
	}
	var publicKey any
	if len(d.PublicKey) > 0 {
		publicKey = d.PublicKey
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec(
			`INSERT INTO device (id, name, platform, roles, key_fingerprint, public_key, created_at, last_seen_at)
			 VALUES (?, ?, ?, ?, ?, ?, ?, ?)
			 ON CONFLICT(id) DO UPDATE SET name = excluded.name, platform = excluded.platform, roles = excluded.roles,
			     key_fingerprint = excluded.key_fingerprint, public_key = excluded.public_key, last_seen_at = excluded.last_seen_at`,
			d.ID, d.Name, d.Platform, strings.Join(d.Roles, ","), fingerprint, publicKey, toUnix(now), toUnix(now),
		)
		return err
	})
}

// TouchDevice 记下设备最近活跃的时间。
func (s *Store) TouchDevice(ctx context.Context, id string, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec("UPDATE device SET last_seen_at = ? WHERE id = ?", toUnix(now), id)
		return err
	})
}

// RevokeDevice 吊销一台设备：之后它的写入被拒绝，操控它的授权一并删除。吊销不删除该设备已上报的数据。
func (s *Store) RevokeDevice(ctx context.Context, id string, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec("UPDATE device SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL", toUnix(now), id)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			var exists bool
			if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM device WHERE id = ?)", id).Scan(&exists); err != nil {
				return err
			}
			if !exists {
				return domain.NotFound("device", id)
			}
		}
		_, err = tx.Exec("DELETE FROM device_grant WHERE device_id = ?", id)
		return err
	})
}

// SetDeviceRoles 改写一台未吊销设备的角色（本机 Node 补上配对时缺的角色，auth.Service.GrantRoles）。
// 设备不存在或已吊销时返回 NotFound：吊销的设备不因此恢复。
func (s *Store) SetDeviceRoles(ctx context.Context, id string, roles []string) error {
	if len(roles) == 0 {
		return domain.InvalidWrite("device roles are empty")
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec("UPDATE device SET roles = ? WHERE id = ? AND revoked_at IS NULL", strings.Join(roles, ","), id)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return domain.NotFound("device", id)
		}
		return nil
	})
}

// Devices 返回全部设备（含已吊销的），按登记时间。
func (s *Store) Devices(ctx context.Context) ([]Device, error) {
	var out []Device
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query(
			`SELECT id, name, platform, roles, key_fingerprint, public_key, created_at, last_seen_at, revoked_at, tombstone_acked
			 FROM device ORDER BY created_at, id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var d Device
			var roles string
			var fingerprint sql.NullString
			var created float64
			var seen, revoked sql.NullFloat64
			if err := rows.Scan(&d.ID, &d.Name, &d.Platform, &roles, &fingerprint, &d.PublicKey, &created, &seen, &revoked, &d.TombstoneAcked); err != nil {
				return err
			}
			if roles != "" {
				d.Roles = strings.Split(roles, ",")
			}
			d.KeyFingerprint = fingerprint.String
			d.CreatedAt = fromUnix(created)
			d.LastSeenAt = nullTime(seen)
			d.RevokedAt = nullTime(revoked)
			out = append(out, d)
		}
		return rows.Err()
	})
	return out, err
}

func nullTime(v sql.NullFloat64) *time.Time {
	if !v.Valid {
		return nil
	}
	t := fromUnix(v.Float64)
	return &t
}

// requireUsableDevice：写入必须来自已登记、未吊销的设备。capture.device_id 没有外键（见迁移的说明），在这里校验。
func requireUsableDevice(tx *sql.Tx, id string) error {
	var revoked sql.NullFloat64
	err := tx.QueryRow("SELECT revoked_at FROM device WHERE id = ?", id).Scan(&revoked)
	if errors.Is(err, sql.ErrNoRows) {
		return domain.InvalidWrite("unknown device")
	}
	if err != nil {
		return err
	}
	if revoked.Valid {
		return domain.InvalidWrite("device is revoked")
	}
	return nil
}

// acknowledge 把流里 [first, last] 的序号记为"已有结论"，并尽量推进连续确认水位。返回推进之后的水位。
// 不属于任何流（StreamID 为空）时什么都不做。
//
// 允许乱序：水位之上到达的区间单独记着，等前面的空洞被填上（记录到达或缺口声明）之后一并并入。
// 序号跳过而没有缺口声明时，水位停在跳过处（ADR-0021 第 3、4 条）。
func acknowledge(tx *sql.Tx, ref StreamRef, first, last int64, now float64) (int64, error) {
	if ref.StreamID == "" {
		return 0, nil
	}
	if first < 1 || last < first {
		return 0, domain.InvalidWrite("stream sequence must start at 1 and not run backwards")
	}
	var owner string
	var acked int64
	err := tx.QueryRow("SELECT device_id, acked_seq FROM ingest_stream WHERE id = ?", ref.StreamID).Scan(&owner, &acked)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		if _, err := tx.Exec(
			"INSERT INTO ingest_stream (id, device_id, acked_seq, created_at, updated_at) VALUES (?, ?, 0, ?, ?)",
			ref.StreamID, ref.DeviceID, now, now,
		); err != nil {
			return 0, err
		}
	case err != nil:
		return 0, err
	case owner != ref.DeviceID:
		// 设备身份由连接的认证得出：一个流只属于开始它的那台设备。
		return 0, domain.InvalidWrite("stream belongs to another device")
	}
	if last <= acked {
		return acked, nil
	}
	if first <= acked {
		first = acked + 1
	}
	if _, err := tx.Exec(
		`INSERT INTO ingest_stream_arrival (stream_id, first_seq, last_seq) VALUES (?, ?, ?)
		 ON CONFLICT(stream_id, first_seq) DO UPDATE SET last_seq = MAX(last_seq, excluded.last_seq)`,
		ref.StreamID, first, last,
	); err != nil {
		return 0, err
	}
	for {
		var next sql.NullInt64
		if err := tx.QueryRow(
			"SELECT MAX(last_seq) FROM ingest_stream_arrival WHERE stream_id = ? AND first_seq <= ?", ref.StreamID, acked+1,
		).Scan(&next); err != nil {
			return 0, err
		}
		if !next.Valid || next.Int64 <= acked {
			break
		}
		acked = next.Int64
	}
	if _, err := tx.Exec("DELETE FROM ingest_stream_arrival WHERE stream_id = ? AND last_seq <= ?", ref.StreamID, acked); err != nil {
		return 0, err
	}
	if _, err := tx.Exec("UPDATE ingest_stream SET acked_seq = ?, updated_at = ? WHERE id = ?", acked, now, ref.StreamID); err != nil {
		return 0, err
	}
	return acked, nil
}

// ConcludeRecord 把一条没有写入的记录记为"已有结论"：摄入层判定为永久拒绝（校验失败、版本不被接受）的记录。
// 它不阻塞后续记录，水位照常前进（ADR-0021 第 2 条）。返回推进之后的水位。
func (s *Store) ConcludeRecord(ctx context.Context, ref StreamRef, now time.Time) (int64, error) {
	if ref.DeviceID == "" {
		ref.DeviceID = LocalDeviceID
	}
	var acked int64
	err := s.write(ctx, func(tx *sql.Tx) error {
		if err := requireUsableDevice(tx, ref.DeviceID); err != nil {
			return err
		}
		var err error
		acked, err = acknowledge(tx, ref, ref.Seq, ref.Seq, toUnix(now))
		return err
	})
	return acked, err
}

// GapDeclaration 是一次缺口声明：Node 因容量上限、保留期限或故障无法上传的序号区间。
type GapDeclaration struct {
	// Stream.Seq 不使用；区间由 FirstSeq、LastSeq 给出。
	Stream   StreamRef
	FirstSeq int64
	LastSeq  int64
	// Start、End：这段记录的时间范围（设备时间）；不知道时为 nil。
	Start *time.Time
	End   *time.Time
	// Reason：capacity、retention、failure 等。Dropped：丢弃的记录数量。
	Reason  string
	Dropped int
	// DeclaredByHub：Hub 从备份恢复后，把水位低于 Node 已删除序号的那一段记为缺口。
	DeclaredByHub bool
}

// Gap 是保存下来的缺口。界面在时间线上显示。
type Gap struct {
	ID        int64
	StreamID  string
	DeviceID  string
	FirstSeq  int64
	LastSeq   int64
	Start     *time.Time
	End       *time.Time
	Reason    string
	Dropped   int
	ByHub     bool
	CreatedAt time.Time
}

// DeclareGap 保存一次缺口声明，并让它占用的序号区间有结论，水位得以前进。重复声明同一个区间是幂等的。
// 返回推进之后的水位。
func (s *Store) DeclareGap(ctx context.Context, g GapDeclaration, now time.Time) (int64, error) {
	ref := g.Stream
	if ref.DeviceID == "" {
		ref.DeviceID = LocalDeviceID
	}
	if ref.StreamID == "" {
		return 0, domain.InvalidWrite("a gap belongs to a stream")
	}
	if g.Start != nil && g.End != nil && g.End.Before(*g.Start) {
		return 0, domain.InvalidWrite("gap time range runs backwards")
	}
	declaredBy := "client"
	if g.DeclaredByHub {
		declaredBy = "host"
	}
	var start, end any
	if g.Start != nil {
		start = toUnix(*g.Start)
	}
	if g.End != nil {
		end = toUnix(*g.End)
	}
	var acked int64
	err := s.write(ctx, func(tx *sql.Tx) error {
		if err := requireUsableDevice(tx, ref.DeviceID); err != nil {
			return err
		}
		// 先确认流（必要时创建）并推进水位：gap 的外键要求流已经存在。
		var err error
		if acked, err = acknowledge(tx, ref, g.FirstSeq, g.LastSeq, toUnix(now)); err != nil {
			return err
		}
		if err := s.fail("gap.after-ack"); err != nil {
			return err
		}
		_, err = tx.Exec(
			`INSERT INTO gap (stream_id, device_id, first_seq, last_seq, start_time, end_time, reason, dropped, declared_by, created_at)
			 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			 ON CONFLICT(stream_id, first_seq, last_seq) DO NOTHING`,
			ref.StreamID, ref.DeviceID, g.FirstSeq, g.LastSeq, start, end, g.Reason, g.Dropped, declaredBy, toUnix(now),
		)
		return err
	})
	return acked, err
}

// Gaps 返回全部缺口，按设备与序号。
func (s *Store) Gaps(ctx context.Context) ([]Gap, error) {
	var out []Gap
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query(
			`SELECT id, stream_id, device_id, first_seq, last_seq, start_time, end_time, reason, dropped, declared_by, created_at
			 FROM gap ORDER BY device_id, stream_id, first_seq`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var g Gap
			var start, end sql.NullFloat64
			var declaredBy string
			var created float64
			if err := rows.Scan(&g.ID, &g.StreamID, &g.DeviceID, &g.FirstSeq, &g.LastSeq, &start, &end, &g.Reason, &g.Dropped, &declaredBy, &created); err != nil {
				return err
			}
			g.Start, g.End = nullTime(start), nullTime(end)
			g.ByHub = declaredBy == "host"
			g.CreatedAt = fromUnix(created)
			out = append(out, g)
		}
		return rows.Err()
	})
	return out, err
}

// SeqRange 是一段闭区间的序号。
type SeqRange struct {
	First, Last int64
}

// StreamState 是一个发件流的确认状态。Node 只能依据它删除本地记录：逐条确认，或序号不大于 AckedSeq。
type StreamState struct {
	StreamID string
	DeviceID string
	// AckedSeq：连续确认水位。
	AckedSeq int64
	// ArrivedAbove：水位之上已经有结论的序号区间，按序号。
	ArrivedAbove []SeqRange
}

// StreamState 返回一个流的确认状态；流不存在时返回 nil。
func (s *Store) StreamState(ctx context.Context, streamID string) (*StreamState, error) {
	var out *StreamState
	err := s.read(ctx, func(tx *sql.Tx) error {
		state := StreamState{StreamID: streamID}
		err := tx.QueryRow("SELECT device_id, acked_seq FROM ingest_stream WHERE id = ?", streamID).Scan(&state.DeviceID, &state.AckedSeq)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		rows, err := tx.Query("SELECT first_seq, last_seq FROM ingest_stream_arrival WHERE stream_id = ? ORDER BY first_seq", streamID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var r SeqRange
			if err := rows.Scan(&r.First, &r.Last); err != nil {
				return err
			}
			state.ArrivedAbove = append(state.ArrivedAbove, r)
		}
		out = &state
		return rows.Err()
	})
	return out, err
}

// PendingRegeneration 是一段待补做的时间范围：晚到的数据落在这里，还没有被一次记忆生成运行覆盖。
type PendingRegeneration struct {
	ID        int64
	DeviceID  string
	Start     time.Time
	End       time.Time
	Reason    string
	CreatedAt time.Time
}

// PendingRegenerations 返回全部待补做的时间范围，按开始时间。
func (s *Store) PendingRegenerations(ctx context.Context) ([]PendingRegeneration, error) {
	var out []PendingRegeneration
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query("SELECT id, device_id, start_time, end_time, reason, created_at FROM pending_regeneration ORDER BY start_time, id")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var p PendingRegeneration
			var start, end, created float64
			if err := rows.Scan(&p.ID, &p.DeviceID, &start, &end, &p.Reason, &created); err != nil {
				return err
			}
			p.Start, p.End, p.CreatedAt = fromUnix(start), fromUnix(end), fromUnix(created)
			out = append(out, p)
		}
		return rows.Err()
	})
	return out, err
}

// ResolvePendingRegenerations 在一次覆盖 [from, to] 的记忆生成运行**成功之后**调用：移除完全落在这个范围里的待补做范围。
// 只被部分覆盖的保留。返回移除的个数。
func (s *Store) ResolvePendingRegenerations(ctx context.Context, from, to time.Time) (int, error) {
	var removed int
	err := s.write(ctx, func(tx *sql.Tx) error {
		res, err := tx.Exec("DELETE FROM pending_regeneration WHERE start_time >= ? AND end_time <= ?", toUnix(from), toUnix(to))
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		removed = int(n)
		return err
	})
	return removed, err
}

// Tombstone 是一个已删除的时间段。Seq 是单调递增的编号（tombstone.id），Hub 按它把墓碑下发给设备。
type Tombstone struct {
	Seq int64
	// DeviceID：只对这台设备生效（ADR-0025）；为空时对全部设备生效。
	DeviceID  string
	Start     time.Time
	End       time.Time
	CreatedAt time.Time
}

// Tombstones 返回编号大于 afterSeq 的全部墓碑，按编号。
func (s *Store) Tombstones(ctx context.Context, afterSeq int64) ([]Tombstone, error) {
	return s.tombstones(ctx, "id > ?", afterSeq)
}

// DeviceTombstones 返回对一台设备生效的、编号大于 afterSeq 的墓碑，按编号。设备据此清除本机的原始缓冲、本地缓冲里的记录
// 与其他副本。只对别的设备生效的不在其中：下发了会让它清掉自己没有被删除的数据。
func (s *Store) DeviceTombstones(ctx context.Context, deviceID string, afterSeq int64) ([]Tombstone, error) {
	return s.tombstones(ctx, "id > ? AND (device_id IS NULL OR device_id = ?)", afterSeq, deviceID)
}

func (s *Store) tombstones(ctx context.Context, where string, args ...any) ([]Tombstone, error) {
	var out []Tombstone
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryTombstones(tx, where, args...)
		return err
	})
	return out, err
}

func queryTombstones(tx *sql.Tx, where string, args ...any) ([]Tombstone, error) {
	rows, err := tx.Query("SELECT id, COALESCE(device_id, ''), start_time, end_time, created_at FROM tombstone WHERE "+where+" ORDER BY id", args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Tombstone
	for rows.Next() {
		var t Tombstone
		var start, end, created float64
		if err := rows.Scan(&t.Seq, &t.DeviceID, &start, &end, &created); err != nil {
			return nil, err
		}
		t.Start, t.End, t.CreatedAt = fromUnix(start), fromUnix(end), fromUnix(created)
		out = append(out, t)
	}
	return out, rows.Err()
}

// AcknowledgeTombstones 记下一台设备已经处理到哪个墓碑编号。编号只前进，不后退；不能超过已有的最大编号。
func (s *Store) AcknowledgeTombstones(ctx context.Context, deviceID string, seq int64, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		var latest sql.NullInt64
		if err := tx.QueryRow("SELECT MAX(id) FROM tombstone").Scan(&latest); err != nil {
			return err
		}
		if seq < 0 || seq > latest.Int64 {
			return domain.InvalidWrite("tombstone sequence is out of range")
		}
		res, err := tx.Exec(
			"UPDATE device SET tombstone_acked = MAX(tombstone_acked, ?), last_seen_at = ? WHERE id = ?", seq, toUnix(now), deviceID,
		)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return domain.NotFound("device", deviceID)
		}
		return nil
	})
}

// UnconfirmedTombstones 返回每台未吊销的设备还有几个对它生效的墓碑没有确认；都确认了的设备不在其中。
// 界面如实显示哪些设备尚未确认。
func (s *Store) UnconfirmedTombstones(ctx context.Context) (map[string]int64, error) {
	out := map[string]int64{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query(
			`SELECT d.id, COUNT(*) FROM device d
			 JOIN tombstone t ON t.id > d.tombstone_acked AND (t.device_id IS NULL OR t.device_id = d.id)
			 WHERE d.revoked_at IS NULL GROUP BY d.id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id string
			var n int64
			if err := rows.Scan(&id, &n); err != nil {
				return err
			}
			out[id] = n
		}
		return rows.Err()
	})
	return out, err
}
