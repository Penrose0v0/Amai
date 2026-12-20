package store

import (
	"context"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 摄入层（internal/ingest）与宿主（internal/app）需要的几项辅助：按内容哈希沿用已有内容、
// 感知数据的摄入状态、全部发件流的确认状态、数据目录的来历。这里的读取只返回标识、状态、序号与时间，不带访问主体；
// 按引用解析出来的文字不离开存储层。

// MARK: 沿用已有内容（TextContent.content_hash / AccessibilityContent.content_hash）
//
// 引用键就是 content.hash：各内容块哈希序列的哈希（extractionHash，16 字节，算法由 testdata/spec/hashes/dedup.jsonl 固定）。
// 它只依赖脱敏后的块（种类、文字、量化后的位置、角色）与它们的顺序，不依赖所在的上下文，所以设备可以自己算出来，
// 也因此同一个哈希在不同上下文里可能各有一行 content——它们的块序列逐块相同，取哪一行都一样。
//
// 解析的语义是"等同于设备把同样的块内联重发一次"：解析出的块连同它们已有的块哈希走与内联相同的写入路径
// （按上下文去重、L4 复检、全文索引）。标题变了（上下文不同）时引用照样成立，在新的上下文里建出同样的块。
//
// 范围限定在**同一台设备**上报过的内容：设备身份由连接的认证得出，一台设备不能把别的设备的内容挂到自己的感知数据上。

// ContentRefLength 是内容引用（content.hash）的字节数。
const ContentRefLength = 16

// UnknownContentError：批次以哈希引用的内容在 Host 上找不到（没有上报过、已被删除或到期清理）。
// 什么都没有写入；设备改为内联重发。
type UnknownContentError struct {
	// Hashes：找不到的引用（小写十六进制），按出现的顺序，不重复。
	Hashes []string
}

func (e *UnknownContentError) Error() string {
	return fmt.Sprintf("store: %d referenced content hash(es) are unknown", len(e.Hashes))
}

// resolvedContent 是按引用找到的一份内容。
type resolvedContent struct {
	blocks         []BlockWrite
	truncated      bool
	redactionCount int
}

// resolveContent 找到这台设备上报过的、哈希为 hash 的一份内容（kind：ocr 或 ax）；找不到时返回 nil。
func (s *Store) resolveContent(ctx context.Context, deviceID, kind string, hash []byte) (*resolvedContent, error) {
	column := "text_content_id"
	if kind == "ax" {
		column = "ax_content_id"
	}
	var out *resolvedContent
	err := s.read(ctx, func(tx *sql.Tx) error {
		var contentID int64
		content := resolvedContent{}
		err := tx.QueryRow(
			`SELECT c.id, c.truncated, c.redaction_count FROM content c
			 WHERE c.kind = ? AND c.hash = ?
			   AND EXISTS (SELECT 1 FROM observation o WHERE o.`+column+` = c.id AND o.device_id = ?)
			 ORDER BY c.id DESC LIMIT 1`, kind, hash, deviceID,
		).Scan(&contentID, &content.truncated, &content.redactionCount)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		rows, err := tx.Query(
			`SELECT b.kind, b.hash, b.text, b.x, b.y, b.w, b.h, b.confidence, b.privacy_level, b.cloud_check, b.role
			 FROM content_block cb JOIN block b ON b.id = cb.block_id
			 WHERE cb.content_id = ? ORDER BY cb.ordinal`, contentID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var (
				b          BlockWrite
				x, y, w, h sql.NullInt64
				confidence sql.NullInt64
				level      sql.NullInt64
				check      string
				role       sql.NullString
			)
			if err := rows.Scan(&b.Kind, &b.storedHash, &b.Text, &x, &y, &w, &h, &confidence, &level, &check, &role); err != nil {
				return err
			}
			if x.Valid && y.Valid && w.Valid && h.Valid {
				b.Box = &Box{
					X: float64(x.Int64) / coordinateScale, Y: float64(y.Int64) / coordinateScale,
					Width: float64(w.Int64) / coordinateScale, Height: float64(h.Int64) / coordinateScale,
				}
			}
			if confidence.Valid {
				c := float32(confidence.Int64) / 100
				b.Confidence = &c
			}
			b.Role = stringPointer(role)
			// 没检测过的仍然没检测过（按 L4 保存）；其余沿用当时的检测版本。
			if check != uncheckedMarker {
				b.CloudCheck = check
				// 已经是 L4 的（无论由来）在新的上下文里仍按 L4 写入：沿用不放开。
				// 同一个上下文里块本身被复用，等级原样不动；L0–L3 的分类不随引用带到别的上下文（与内联重发相同）。
				if level.Valid && level.Int64 == int64(domain.CloudProhibited) {
					b.Privacy = domain.Verdict(domain.CloudProhibited, domain.BasisCloudCheck(check))
				}
			}
			content.blocks = append(content.blocks, b)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		out = &content
		return nil
	})
	return out, err
}

// resolveContentRefs 把一条感知数据里以哈希引用的内容换成块。只在没有内联的块时才看引用。
// 找不到的引用记进 unknown。
func (s *Store) resolveContentRefs(ctx context.Context, deviceID string, o *ObservationWrite, unknown *[]string) error {
	note := func(hash []byte) {
		h := hex.EncodeToString(hash)
		for _, seen := range *unknown {
			if seen == h {
				return
			}
		}
		*unknown = append(*unknown, h)
	}
	if len(o.Blocks) == 0 && len(o.ContentRef) > 0 {
		if len(o.ContentRef) != ContentRefLength {
			return domain.InvalidWrite("content reference has the wrong length")
		}
		found, err := s.resolveContent(ctx, deviceID, "ocr", o.ContentRef)
		if err != nil {
			return err
		}
		if found == nil {
			note(o.ContentRef)
		} else {
			o.Blocks, o.Truncated, o.RedactionCount = found.blocks, found.truncated, found.redactionCount
		}
	}
	if len(o.AXBlocks) == 0 && len(o.AXContentRef) > 0 {
		if len(o.AXContentRef) != ContentRefLength {
			return domain.InvalidWrite("content reference has the wrong length")
		}
		found, err := s.resolveContent(ctx, deviceID, "ax", o.AXContentRef)
		if err != nil {
			return err
		}
		if found == nil {
			note(o.AXContentRef)
		} else {
			o.AXBlocks, o.AXTruncated, o.AXRedactionCount = found.blocks, found.truncated, found.redactionCount
		}
	}
	return nil
}

// MARK: 感知数据的摄入状态

// ObservationIngestState 是一条感知数据在摄入上的状态。只有标识、状态与时间。
type ObservationIngestState struct {
	CaptureID string
	DeviceID  string
	WallTime  time.Time
	// OCRState、ImageState：observation.ocr_state 与 image_state（none | stored | withheld | expired）。
	OCRState   string
	ImageState string
	// AwaitingRecognition：还在等事后识别的结果（deferred_ocr 里有它的行）。
	AwaitingRecognition bool
}

// ObservationIngestStates 返回这些感知数据里已经存在的那些的摄入状态（键是规范化后的标识）。
// 摄入层用它判断：面的标识是否已被别的批次占用、重发的批次还差哪些图像、事后识别的补写指向的面还在不在。
func (s *Store) ObservationIngestStates(ctx context.Context, ids []string) (map[string]ObservationIngestState, error) {
	out := make(map[string]ObservationIngestState, len(ids))
	if len(ids) == 0 {
		return out, nil
	}
	canonical := make([]string, len(ids))
	for i, id := range ids {
		canonical[i] = canonicalID(id)
	}
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query(
			`SELECT o.id, o.capture_id, o.device_id, o.wall_time, o.ocr_state, o.image_state,
			        EXISTS (SELECT 1 FROM deferred_ocr d WHERE d.observation_id = o.id)
			 FROM observation o WHERE o.id IN (`+placeholders(len(canonical))+`)`, anySlice(canonical)...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id string
			var state ObservationIngestState
			var wallTime float64
			if err := rows.Scan(&id, &state.CaptureID, &state.DeviceID, &wallTime, &state.OCRState, &state.ImageState, &state.AwaitingRecognition); err != nil {
				return err
			}
			state.WallTime = fromUnix(wallTime)
			out[id] = state
		}
		return rows.Err()
	})
	return out, err
}

// CanonicalID 把 UUID 形式的标识规范化成存储用的写法（大写）；其余原样。摄入层用它对照 ObservationIngestStates 的键。
func CanonicalID(id string) string { return canonicalID(id) }

// MARK: 全部发件流

// StreamStates 返回全部发件流的确认状态，按设备与流标识。供诊断使用。
func (s *Store) StreamStates(ctx context.Context) ([]StreamState, error) {
	var out []StreamState
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query("SELECT id, device_id, acked_seq FROM ingest_stream ORDER BY device_id, id")
		if err != nil {
			return err
		}
		for rows.Next() {
			var state StreamState
			if err := rows.Scan(&state.StreamID, &state.DeviceID, &state.AckedSeq); err != nil {
				rows.Close()
				return err
			}
			out = append(out, state)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		for i := range out {
			arrivals, err := tx.Query("SELECT first_seq, last_seq FROM ingest_stream_arrival WHERE stream_id = ? ORDER BY first_seq", out[i].StreamID)
			if err != nil {
				return err
			}
			for arrivals.Next() {
				var r SeqRange
				if err := arrivals.Scan(&r.First, &r.Last); err != nil {
					arrivals.Close()
					return err
				}
				out[i].ArrivedAbove = append(out[i].ArrivedAbove, r)
			}
			if err := errors.Join(arrivals.Err(), arrivals.Close()); err != nil {
				return err
			}
		}
		return nil
	})
	return out, err
}

// LatestTombstoneSeq 返回最大的墓碑编号；没有墓碑时为 0。
func (s *Store) LatestTombstoneSeq(ctx context.Context) (int64, error) {
	var latest sql.NullInt64
	err := s.read(ctx, func(tx *sql.Tx) error {
		return tx.QueryRow("SELECT MAX(id) FROM tombstone").Scan(&latest)
	})
	return latest.Int64, err
}

// MARK: 数据目录的来历

// Lineage 是一个数据目录里主数据库的来历。
type Lineage int

const (
	// LineageAbsent：没有数据库文件（或是空文件）。
	LineageAbsent Lineage = iota
	// LineageHost：Host 建的，或已经被 Host 接管过的数据库。
	LineageHost
	// LineageSwift：Swift 应用的数据库，还没有被 Host 接管。打开它就会原地接管（执行追加的迁移）。
	LineageSwift
	// LineageUnknown：有文件，但认不出来（不是数据库、打不开，或是不认识的 schema）。
	LineageUnknown
)

// InspectLineage 只读地查看 dir 下的主数据库是谁建的，不做任何改动（不建目录、不迁移、不重放墓碑日志）。
// 宿主在打开之前用它决定要不要拒绝启动：没有显式要求接管时，不碰 Swift 应用的数据库。
func InspectLineage(ctx context.Context, dir string) (Lineage, error) {
	file := filepath.Join(dir, DatabaseFileName)
	info, err := os.Stat(file)
	if errors.Is(err, os.ErrNotExist) {
		return LineageAbsent, nil
	}
	if err != nil {
		return LineageUnknown, err
	}
	if info.IsDir() {
		return LineageUnknown, nil
	}
	if info.Size() == 0 {
		return LineageAbsent, nil
	}
	abs, err := filepath.Abs(file)
	if err != nil {
		return LineageUnknown, err
	}
	u := url.URL{Scheme: "file", Path: abs}
	db, err := sql.Open("sqlite", u.String()+"?mode=ro&_pragma=query_only(ON)&_pragma=busy_timeout(2000)")
	if err != nil {
		return LineageUnknown, nil
	}
	defer db.Close()
	rows, err := db.QueryContext(ctx, "SELECT name FROM sqlite_master WHERE type = 'table'")
	if err != nil {
		// 不是数据库的文件在这里报错。
		return LineageUnknown, nil
	}
	defer rows.Close()
	tables := map[string]bool{}
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return LineageUnknown, nil
		}
		tables[strings.ToLower(name)] = true
	}
	if rows.Err() != nil {
		return LineageUnknown, nil
	}
	switch {
	case tables[migrationTable]:
		return LineageHost, nil
	case tables["grdb_migrations"]:
		return LineageSwift, nil
	case len(tables) == 0:
		return LineageAbsent, nil
	default:
		return LineageUnknown, nil
	}
}
