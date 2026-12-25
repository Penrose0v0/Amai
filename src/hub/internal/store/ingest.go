package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"math"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

const (
	// uncheckedMarker 是 cloud_check 里表示"没有做过本地 L4 检测"的取值。
	uncheckedMarker = "unchecked"
	// deferredState 是等待事后识别的 ocr_state。
	deferredState = "deferred"
	// MemoryGenerationCursor 是记忆生成已处理到的时刻（Swift 的 memory-generation.incremental）。
	// 批次时间早于它的是晚到的数据（ADR-0021 第 7 条）。
	MemoryGenerationCursor = "memory-generation.incremental"
	// lateCoalesceGap：同一台设备相隔不超过这么久的晚到批次记成同一个待补做范围（秒）。
	// 取与检索合并相同的 300 秒（采集的定时兜底最长 180 秒）：一段连续的补传记成一个范围，而不是每个批次一行。
	lateCoalesceGap = 300.0
)

// storedVerdict 是写进库里的等级与由来（都可空）。
type storedVerdict struct {
	level sql.NullInt64
	basis sql.NullString
}

func verdictColumns(v *domain.PrivacyVerdict) storedVerdict {
	var out storedVerdict
	if v == nil {
		return out
	}
	if v.Level != nil {
		out.level = sql.NullInt64{Int64: int64(*v.Level), Valid: true}
	}
	out.basis = sql.NullString{String: v.Basis.StorageValue(), Valid: true}
	return out
}

// uncheckedVerdict：没检测过的内容保存成的等级——L4，由来标成本地检测（之后的重新检查可以把它放开）。
var uncheckedVerdict = domain.Verdict(domain.CloudProhibited, domain.BasisCloudCheck(uncheckedMarker))

type preparedBlock struct {
	write   BlockWrite
	hash    []byte
	terms   string
	verdict storedVerdict
	// cloudCheck 是写进 block.cloud_check 的值。
	cloudCheck string
	// textKey 识别同一窗口里位置变了的同一句话；太短的文字没有。
	textKey sql.NullInt64
}

type preparedObservation struct {
	observation ObservationWrite
	contextHash []byte
	title       storedVerdict
	app         storedVerdict
	titleCheck  string
	blocks      []preparedBlock
	contentHash []byte
	axBlocks    []preparedBlock
	axHash      []byte
}

// sealVerdict 是摄入时的复检（不变式 3 与 Hub 侧的 L4 复检）：
//   - 没有声明经过本地 L4 检测的内容按 L4 保存：没检查过的内容不给任何模型；
//   - 声明检测过的，Hub 用自己的规则再判一次，Node 没标而 Hub 判为 L4 的按 L4 保存（只收紧，不放开）。
//
// bundleID 参与判定：前台是密码管理器时整屏按 L4 处理（与 RuleCloudProhibitionDetector 相同）。
func (s *Store) sealVerdict(text string, declared *domain.PrivacyVerdict, cloudCheck string, bundleID *string) (storedVerdict, string) {
	if cloudCheck == "" {
		return verdictColumns(uncheckedVerdict), uncheckedMarker
	}
	alreadyL4 := declared != nil && declared.Level != nil && *declared.Level == domain.CloudProhibited
	if !alreadyL4 && textrules.IsCloudProhibited(text, deref(bundleID), s.l4Apps) {
		return verdictColumns(domain.Verdict(domain.CloudProhibited, domain.BasisCloudCheck(textrules.L4RulesVersion))), cloudCheck
	}
	return verdictColumns(declared), cloudCheck
}

func (s *Store) prepareBlocks(blocks []BlockWrite, bundleID *string) ([]preparedBlock, error) {
	out := make([]preparedBlock, 0, len(blocks))
	for _, b := range blocks {
		// 空字符串的块不保存。
		if b.Text == "" {
			continue
		}
		if b.Kind == "" {
			b.Kind = "ocr_line"
		}
		if b.Box != nil {
			for _, v := range [4]float64{b.Box.X, b.Box.Y, b.Box.Width, b.Box.Height} {
				if math.IsNaN(v) || math.IsInf(v, 0) {
					return nil, domain.InvalidWrite("block box is not finite")
				}
			}
		}
		if err := validVerdict(b.Privacy); err != nil {
			return nil, err
		}
		verdict, check := s.sealVerdict(b.Text, b.Privacy, b.CloudCheck, bundleID)
		hash := b.storedHash
		if hash == nil {
			hash = blockHash(b.Kind, b.Text, b.Box, b.Role)
		}
		out = append(out, preparedBlock{
			write: b,
			hash:  hash,
			// 检索词在事务外算好，写锁只用来写。
			terms:      strings.Join(textrules.IndexTerms(b.Text), " "),
			verdict:    verdict,
			cloudCheck: check,
			textKey:    textKeyOf(b.Text),
		})
	}
	return out, nil
}

func validVerdict(v *domain.PrivacyVerdict) error {
	if v != nil && v.Level != nil && !v.Level.Valid() {
		return domain.InvalidWrite("privacy level out of range")
	}
	return nil
}

func hashesOf(blocks []preparedBlock) [][]byte {
	out := make([][]byte, len(blocks))
	for i := range blocks {
		out[i] = blocks[i].hash
	}
	return out
}

func (s *Store) prepareObservation(o ObservationWrite) (preparedObservation, error) {
	o.ID = canonicalID(o.ID)
	if o.AXState == "" {
		o.AXState = "none"
	}
	if o.Deferred != nil && o.Deferred.SameAs != nil {
		same := canonicalID(*o.Deferred.SameAs)
		deferred := *o.Deferred
		deferred.SameAs = &same
		o.Deferred = &deferred
	}
	c := o.Context
	p := preparedObservation{observation: o, contextHash: contextHash(c.BundleID, c.AppName, c.WindowTitle)}
	if err := errors.Join(validVerdict(c.AppPrivacy), validVerdict(c.TitlePrivacy)); err != nil {
		return p, err
	}
	// "用了哪个应用"不属于 L4 检测的对象；标题是内容。
	p.app = verdictColumns(c.AppPrivacy)
	p.titleCheck = c.CloudCheck
	if p.titleCheck == "" {
		p.titleCheck = uncheckedMarker
	}
	if c.WindowTitle != nil {
		p.title, _ = s.sealVerdict(*c.WindowTitle, c.TitlePrivacy, c.CloudCheck, c.BundleID)
	}
	var err error
	if p.blocks, err = s.prepareBlocks(o.Blocks, c.BundleID); err != nil {
		return p, err
	}
	if p.axBlocks, err = s.prepareBlocks(o.AXBlocks, c.BundleID); err != nil {
		return p, err
	}
	p.contentHash = extractionHash(hashesOf(p.blocks))
	p.axHash = extractionHash(hashesOf(p.axBlocks))
	return p, nil
}

// Write 写入一个已封装的批次。整个批次在一个事务里：要么全部写入，要么都不写。
// 对应 AmaiDatabase+Observations.swift 的 write。
//
// 事务内的顺序：墓碑检查 → 按 capture.id 幂等 → 上下文 / 内容块 / 一次提取的去重写入 → 全文索引 → observation、deferred_ocr
// → 晚到数据记入待补做 → 更新该流的确认状态。三种结论（Written / Duplicate / Tombstoned）都会推进确认状态：
// 它们对 Node 来说都是"这条记录已有结论，可以删除本地副本"（ADR-0021 第 2、3 条）。
//
// 返回错误时什么都没有写入，确认状态也没有变：校验失败（domain.ErrInvalidWrite）由摄入层决定是永久拒绝还是稍后重试。
func (s *Store) Write(ctx context.Context, batch SealedBatch) (WriteOutcome, error) {
	capture := batch.Capture
	capture.ID = canonicalID(capture.ID)
	if capture.ID == "" {
		return WriteOutcome{}, domain.InvalidWrite("capture id is empty")
	}
	// 以哈希引用的内容先换成块（只读；范围是这台设备上报过的内容）。有找不到的就整批不写，由设备内联重发。
	refDevice := batch.Stream.DeviceID
	if refDevice == "" {
		refDevice = LocalDeviceID
	}
	var unknownRefs []string
	observations := make([]ObservationWrite, len(capture.Observations))
	copy(observations, capture.Observations)
	for i := range observations {
		if len(observations[i].ContentRef) == 0 && len(observations[i].AXContentRef) == 0 {
			continue
		}
		if err := s.resolveContentRefs(ctx, refDevice, &observations[i], &unknownRefs); err != nil {
			return WriteOutcome{}, err
		}
	}
	if len(unknownRefs) > 0 {
		return WriteOutcome{}, &UnknownContentError{Hashes: unknownRefs}
	}
	capture.Observations = observations
	prepared := make([]preparedObservation, 0, len(capture.Observations))
	for _, o := range capture.Observations {
		p, err := s.prepareObservation(o)
		if err != nil {
			return WriteOutcome{}, err
		}
		prepared = append(prepared, p)
	}
	ref := batch.Stream
	if ref.DeviceID == "" {
		ref.DeviceID = LocalDeviceID
	}
	received := batch.ReceivedAt
	if received.IsZero() {
		received = s.now()
	}
	receivedAt := toUnix(received)
	t := toUnix(capture.WallTime)

	var outcome WriteOutcome
	err := s.write(ctx, func(tx *sql.Tx) error {
		outcome = WriteOutcome{}
		if err := requireUsableDevice(tx, ref.DeviceID); err != nil {
			return err
		}
		result, err := s.writeCapture(tx, capture, prepared, ref, batch.DeviceTimeZone, t, receivedAt, &outcome)
		if err != nil {
			return err
		}
		outcome.Result = result
		if err := s.fail("write.before-ack"); err != nil {
			return err
		}
		if batch.DeferAck {
			return nil
		}
		outcome.AckedSeq, err = acknowledge(tx, ref, ref.Seq, ref.Seq, receivedAt)
		return err
	})
	if err != nil {
		return WriteOutcome{}, err
	}
	return outcome, nil
}

func (s *Store) writeCapture(
	tx *sql.Tx, capture CaptureWrite, prepared []preparedObservation, ref StreamRef, timeZone string, t, receivedAt float64,
	outcome *WriteOutcome,
) (WriteResult, error) {
	// 墓碑与批次的时间比较用同一个时间值：批次里记录的设备时间，也就是界面上向用户显示的时间（ADR-0021 第 6 条）。
	erased, err := inTombstone(tx, ref.DeviceID, t)
	if err != nil {
		return 0, err
	}
	if erased {
		return Tombstoned, nil
	}
	var exists bool
	if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM capture WHERE id = ?)", capture.ID).Scan(&exists); err != nil {
		return 0, err
	}
	if exists {
		return Duplicate, nil
	}
	var streamID, streamSeq, tz any
	if ref.StreamID != "" {
		streamID, streamSeq = ref.StreamID, ref.Seq
	}
	if timeZone != "" {
		tz = timeZone
	}
	if _, err := tx.Exec(
		`INSERT INTO capture (id, wall_time, mono_time, trigger_kind, trigger_detail, idle_seconds, key_idle_seconds, skip_reason, origin,
		                      device_id, stream_id, stream_seq, device_tz, received_at)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		capture.ID, t, int64(capture.MonoTime), capture.TriggerKind, capture.TriggerDetail,
		capture.IdleSeconds, capture.KeyIdleSeconds, capture.SkipReason, capture.Origin,
		ref.DeviceID, streamID, streamSeq, tz, receivedAt,
	); err != nil {
		return 0, err
	}
	if err := s.fail("write.after-capture"); err != nil {
		return 0, err
	}
	newBlocks := 0
	// 与已有的块对应上、需要重算生效等级的块（ADR-0024：同一信息取最高等级）。
	var touched []int64
	for _, item := range prepared {
		contextID, err := contextIDFor(tx, item)
		if err != nil {
			return 0, err
		}
		o := item.observation
		contentID, err := contentIDFor(tx, "ocr", item.blocks, item.contentHash, contextID, o.Truncated, o.RedactionCount, t, &newBlocks, &touched)
		if err != nil {
			return 0, err
		}
		axContentID, err := contentIDFor(tx, "ax", item.axBlocks, item.axHash, contextID, o.AXTruncated, o.AXRedactionCount, t, &newBlocks, &touched)
		if err != nil {
			return 0, err
		}
		linked, err := linkObservation(tx, contentID, axContentID)
		if err != nil {
			return 0, err
		}
		touched = append(touched, linked...)
		var displayID, windowID, x, y, w, h, focusRole, focusOrdinal any
		if o.DisplayID != nil {
			displayID = int64(*o.DisplayID)
		}
		if o.WindowID != nil {
			windowID = int64(*o.WindowID)
		}
		if o.Frame != nil {
			x, y, w, h = o.Frame.X, o.Frame.Y, o.Frame.Width, o.Frame.Height
		}
		if o.AXFocus != nil {
			focusRole = o.AXFocus.Role
			// 焦点的位置指向 ax 内容里的块：没有 ax 内容时不保存位置。
			if axContentID.Valid && o.AXFocus.BlockOrdinal != nil {
				focusOrdinal = *o.AXFocus.BlockOrdinal
			}
		}
		if _, err := tx.Exec(
			`INSERT INTO observation (
			     id, capture_id, wall_time, scope, context_id, display_id, window_id,
			     is_focused, text_content_id, ocr_state, raw_ref, redaction_version,
			     x, y, w, h, z_order, layer, visible_fraction, ax_content_id, ax_state, ax_focus_role, ax_focus_ordinal, device_id
			 ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			o.ID, capture.ID, t, o.Scope, contextID, displayID, windowID,
			o.IsFocused, contentID, storedOCRState(o), o.RawRef, o.RedactionVersion,
			x, y, w, h, o.ZOrder, o.Layer, o.VisibleFraction, axContentID, o.AXState, focusRole, focusOrdinal, ref.DeviceID,
		); err != nil {
			return 0, err
		}
		if o.OCRState == deferredState && o.Deferred != nil {
			if err := insertDeferred(tx, *o.Deferred, o.ID, t); err != nil {
				return 0, err
			}
		}
	}
	if err := s.settleBlockLevels(tx, touched); err != nil {
		return 0, err
	}
	if err := s.fail("write.after-observations"); err != nil {
		return 0, err
	}
	late, err := recordLateRange(tx, ref.DeviceID, t, receivedAt)
	if err != nil {
		return 0, err
	}
	outcome.Observations = len(prepared)
	outcome.NewBlocks = newBlocks
	outcome.Late = late
	return Written, nil
}

// storedOCRState：声明待事后识别却没有给出补做信息的，按跳过保存——不留一条永远等不到的"待识别"（不变式 6）。
// 对应 AmaiDatabase+DeferredRecognition.swift 的 storedOCRState。
func storedOCRState(o ObservationWrite) string {
	if o.OCRState == deferredState && o.Deferred == nil {
		return "skipped:deferred"
	}
	return o.OCRState
}

// inTombstone 报告这台设备在时刻 t 的数据是否已被删除：对全部设备生效的墓碑，或只对它生效的。
func inTombstone(tx *sql.Tx, deviceID string, t float64) (bool, error) {
	var hit bool
	err := tx.QueryRow(
		"SELECT EXISTS(SELECT 1 FROM tombstone WHERE start_time <= ? AND end_time >= ? AND (device_id IS NULL OR device_id = ?))", t, t, deviceID,
	).Scan(&hit)
	return hit, err
}

// contextIDFor 取得（或新建）这组窗口元数据。已存在时保留它原有的等级：那可能是用户设定的（不变式 4）。
func contextIDFor(tx *sql.Tx, item preparedObservation) (int64, error) {
	var id int64
	err := tx.QueryRow("SELECT id FROM context WHERE hash = ?", item.contextHash).Scan(&id)
	if err == nil {
		return id, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return 0, err
	}
	c := item.observation.Context
	res, err := tx.Exec(
		`INSERT INTO context (hash, app_name, bundle_id, window_title, app_level, app_basis, title_level, title_basis, cloud_check)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		item.contextHash, c.AppName, c.BundleID, c.WindowTitle,
		item.app.level, item.app.basis, item.title.level, item.title.basis, item.titleCheck,
	)
	if err != nil {
		return 0, err
	}
	return res.LastInsertId()
}

// contentIDFor 取得（或新建）一次提取的结果（kind：ocr 或 ax）。没有内容块时返回 NULL。
// 逐块去重：画面只变了几行时，其余的行复用已有的块，连同它们的等级。对应 Swift 的 contentId。
func contentIDFor(
	tx *sql.Tx, kind string, blocks []preparedBlock, hash []byte, contextID int64,
	truncated bool, redactionCount int, t float64, newBlocks *int, touched *[]int64,
) (sql.NullInt64, error) {
	if len(blocks) == 0 {
		return sql.NullInt64{}, nil
	}
	var existing int64
	err := tx.QueryRow("SELECT id FROM content WHERE context_id = ? AND kind = ? AND hash = ?", contextID, kind, hash).Scan(&existing)
	if err == nil {
		return sql.NullInt64{Int64: existing, Valid: true}, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return sql.NullInt64{}, err
	}
	blockIDs := make([]int64, 0, len(blocks))
	bytes, layoutComplete := 0, true
	for _, block := range blocks {
		b := block.write
		bytes += len(b.Text)
		layoutComplete = layoutComplete && b.Box != nil
		var id int64
		err := tx.QueryRow("SELECT id FROM block WHERE context_id = ? AND hash = ?", contextID, block.hash).Scan(&id)
		if err == nil {
			blockIDs = append(blockIDs, id)
			continue
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return sql.NullInt64{}, err
		}
		var x, y, w, h, confidence any
		if b.Box != nil {
			x, y, w, h = storedCoordinate(b.Box.X), storedCoordinate(b.Box.Y), storedCoordinate(b.Box.Width), storedCoordinate(b.Box.Height)
		}
		if b.Confidence != nil {
			// 置信度存成百分数。乘法用单精度做，与 Swift 的 Float 相同。
			confidence = int64(math.Round(float64(*b.Confidence * 100)))
		}
		res, err := tx.Exec(
			`INSERT INTO block (context_id, kind, hash, text, x, y, w, h, confidence, privacy_level, privacy_basis, own_level, own_basis,
			                    cloud_check, role, text_key)
			 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			contextID, b.Kind, block.hash, b.Text, x, y, w, h, confidence,
			block.verdict.level, block.verdict.basis, block.verdict.level, block.verdict.basis, block.cloudCheck, b.Role, block.textKey,
		)
		if err != nil {
			return sql.NullInt64{}, err
		}
		if id, err = res.LastInsertId(); err != nil {
			return sql.NullInt64{}, err
		}
		if _, err := tx.Exec("INSERT INTO block_fts (rowid, terms) VALUES (?, ?)", id, block.terms); err != nil {
			return sql.NullInt64{}, err
		}
		if block.textKey.Valid {
			linked, err := linkSameText(tx, contextID, id, block.textKey.Int64, block.verdict.level)
			if err != nil {
				return sql.NullInt64{}, err
			}
			*touched = append(*touched, linked...)
		}
		blockIDs = append(blockIDs, id)
		*newBlocks++
	}
	res, err := tx.Exec(
		`INSERT INTO content (context_id, kind, hash, block_count, bytes, layout_complete, truncated, redaction_count, first_seen)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		contextID, kind, hash, len(blockIDs), bytes, layoutComplete, truncated, redactionCount, t,
	)
	if err != nil {
		return sql.NullInt64{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return sql.NullInt64{}, err
	}
	for ordinal, blockID := range blockIDs {
		if _, err := tx.Exec("INSERT INTO content_block (content_id, ordinal, block_id) VALUES (?, ?, ?)", id, ordinal, blockID); err != nil {
			return sql.NullInt64{}, err
		}
	}
	return sql.NullInt64{Int64: id, Valid: true}, nil
}

// insertDeferred 记下一条待事后识别的感知数据。对应 AmaiDatabase+DeferredRecognition.swift 的 insertDeferred。
func insertDeferred(tx *sql.Tx, d DeferredOCRWrite, observationID string, wallTime float64) error {
	var parts any
	if len(d.VisibleParts) > 0 {
		values := make([][4]float64, len(d.VisibleParts))
		for i, p := range d.VisibleParts {
			values[i] = [4]float64{p.X, p.Y, p.Width, p.Height}
		}
		encoded, err := json.Marshal(values)
		if err != nil {
			return err
		}
		parts = string(encoded)
	}
	// 指向的那一条还在等待中才指向它（链只有一层：它自己若也指向别人，就指向那个）；否则自己排队。
	_, err := tx.Exec(
		`INSERT INTO deferred_ocr (
		     observation_id, wall_time, same_as, reason, raw_ref,
		     region_x, region_y, region_w, region_h, coverage_x, coverage_y, coverage_w, coverage_h, visible_parts
		 ) VALUES (?, ?, (SELECT COALESCE(same_as, observation_id) FROM deferred_ocr WHERE observation_id = ?),
		           ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		observationID, wallTime, d.SameAs, d.Reason, d.RawRef,
		d.Region.X, d.Region.Y, d.Region.Width, d.Region.Height,
		d.Coverage.X, d.Coverage.Y, d.Coverage.Width, d.Coverage.Height, parts,
	)
	return err
}

// recordLateRange：批次时间早于记忆生成已经处理到的位置时，把它的时间记入待补做（与写入同一个事务）。
// 晚到的数据照常保存，但不允许永久停留在只入库的状态（ADR-0021 第 7 条）。
func recordLateRange(tx *sql.Tx, deviceID string, t, now float64) (bool, error) {
	var position float64
	err := tx.QueryRow("SELECT position FROM cursor WHERE name = ?", MemoryGenerationCursor).Scan(&position)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if t >= position {
		return false, nil
	}
	var id int64
	var start, end float64
	err = tx.QueryRow(
		`SELECT id, start_time, end_time FROM pending_regeneration
		 WHERE device_id = ? AND start_time <= ? AND end_time >= ? ORDER BY start_time LIMIT 1`,
		deviceID, t+lateCoalesceGap, t-lateCoalesceGap,
	).Scan(&id, &start, &end)
	if errors.Is(err, sql.ErrNoRows) {
		_, err = tx.Exec(
			"INSERT INTO pending_regeneration (device_id, start_time, end_time, reason, created_at, updated_at) VALUES (?, ?, ?, 'late-capture', ?, ?)",
			deviceID, t, t, now, now,
		)
		return true, err
	}
	if err != nil {
		return false, err
	}
	if t < start || t > end {
		_, err = tx.Exec(
			"UPDATE pending_regeneration SET start_time = ?, end_time = ?, updated_at = ? WHERE id = ?",
			math.Min(start, t), math.Max(end, t), now, id,
		)
	}
	return true, err
}
