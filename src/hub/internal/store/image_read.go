package store

import (
	"context"
	"database/sql"
	"errors"
	"math"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// imagesAllowed：图像的独立授权（默认关闭）。用户本人与本机引擎恒真；云端引擎看引擎授权行的 allows_images；
// 下游 Agent 看 observation 范围那一行的 allows_images（别的范围的不算数）。
// 对应 AmaiDatabase+Access.swift 的 imagesAllowed。
func imagesAllowed(q querier, principal domain.Principal) (bool, error) {
	var scope domain.AccessScope
	switch principal.Kind() {
	case domain.PrincipalOwner, domain.PrincipalOnDevice:
		return true, nil
	case domain.PrincipalCloudEngine:
		scope = domain.ScopeEngine
	case domain.PrincipalExternal, domain.PrincipalAssistant:
		scope = domain.ScopeObservation
	default:
		return false, nil
	}
	grant, err := fetchGrant(q, principal, scope)
	if err != nil || grant == nil {
		return false, err
	}
	return grant.allowsImages, nil
}

// ObservationImage 读取一条感知数据的图像，按访问主体的权限遮挡。落盘的文件不被修改。
// 对应 AmaiDatabase+Images.swift 的 observationImage(id:as:maxHeight:)。
//
// 判断的顺序（与 Swift 完全一致）：
//  1. 主体在感知数据范围的可见性。下游 Agent 没有授权、云端引擎没有被选为引擎时返回 domain.ErrAccessDenied。
//  2. 图像的独立授权。没有时返回 Denied(imagesNotAuthorized)——不管这条感知数据存不存在。
//  3. 这条感知数据不存在，或主体看不到其中任何内容（与 Observation 同一个条件）：返回 nil，两者不可区分。
//  4. 权限遮挡：图像整体的等级取所在上下文的应用等级与窗口标题等级中较高的一个（imageBaseLevel）；
//     内容块按各自的等级与坐标处理。主体看不到的块涂黑；涂不了（没有坐标、坐标不完整、文字被截断）或整体等级不允许时拒绝整张。
//     用户本人之外的主体取不到没有文字识别结果的图像：不知道上面有什么。
//  5. 图像是否还在：没有、未保存、已过期、文件缺失。
//
// 先判权限、后报有无：被拒绝的主体不会知道这张图在不在（不变式 31）。
func (s *Store) ObservationImage(
	ctx context.Context, principal domain.Principal, id string, opts ImageReadOptions,
) (*ObservationImage, error) {
	var (
		result     *ObservationImage
		load       bool
		path       string
		format     string
		boxes      []blob.Box
		disclosure Disclosure
	)
	denied := func(reason ImageDenial) { result = &ObservationImage{Status: ImageDenied, Denial: reason} }
	unavailable := func(reason ImageUnavailableReason) {
		result = &ObservationImage{Status: ImageUnavailable, Unavailable: reason}
	}
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, domain.ScopeObservation)
		if err != nil {
			return err
		}
		allowed, err := imagesAllowed(tx, principal)
		if err != nil {
			return err
		}
		if !allowed {
			denied(ImageDenialNotAuthorized)
			return nil
		}
		full, ok, err := resolveObservationID(tx, id)
		if err != nil || !ok {
			return err
		}
		var (
			imageState, ocrState     string
			textContent, axContent   sql.NullInt64
			title                    sql.NullString
			appLevel, titleLevel     sql.NullInt64
			layoutComplete           sql.NullBool
			truncated                sql.NullBool
			storedPath, storedFormat sql.NullString
		)
		err = tx.QueryRow(
			`SELECT o.image_state, o.ocr_state, o.text_content_id, o.ax_content_id,
			        x.window_title, x.app_level, x.title_level,
			        t.layout_complete, t.truncated, b.path, b.format
			 FROM observation o
			 JOIN context x ON x.id = o.context_id
			 LEFT JOIN content t ON t.id = o.text_content_id
			 LEFT JOIN blob b ON b.id = o.image_blob_id
			 WHERE o.id = ?`, full,
		).Scan(&imageState, &ocrState, &textContent, &axContent, &title, &appLevel, &titleLevel,
			&layoutComplete, &truncated, &storedPath, &storedFormat)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		var blocks, axBlocks []ObservationBlock
		if textContent.Valid {
			if blocks, err = blocksOf(tx, textContent.Int64); err != nil {
				return err
			}
		}
		// 辅助功能的内容块：坐标相对窗口的完整范围，而图像只覆盖窗口在截图上可见的部分，两者对不上。
		// 所以它们在图上不能定位——主体看不到的辅助功能内容块按"没有坐标"处理，整张图因此被拒绝。
		if axContent.Valid {
			if axBlocks, err = blocksOf(tx, axContent.Int64); err != nil {
				return err
			}
		}
		hasTitle := title.Valid
		// 与 Observation 相同的"有没有任何可见内容"。
		anyVisible := vis.allows(appLevel) || (hasTitle && vis.allows(titleLevel))
		for _, b := range blocks {
			anyVisible = anyVisible || vis.allowsLevel(b.PrivacyLevel)
		}
		for _, b := range axBlocks {
			anyVisible = anyVisible || vis.allowsLevel(b.PrivacyLevel)
		}
		if !anyVisible {
			return nil
		}

		if vis.kind != visibleEverything {
			// 文字识别没有做成（失败、被跳过）：图上的内容没有经过任何检查。
			if ocrState != "fresh" && ocrState != "reused" && ocrState != "empty" {
				denied(ImageDenialTextUnavailable)
				return nil
			}
			candidates := make([]maskBlock, 0, len(blocks)+len(axBlocks))
			for _, b := range blocks {
				candidates = append(candidates, maskBlock{box: b.Box, level: b.PrivacyLevel})
			}
			for _, b := range axBlocks {
				candidates = append(candidates, maskBlock{box: nil, level: b.PrivacyLevel})
			}
			decision := decideMask(
				candidates, imageBaseLevel(appLevel, titleLevel, hasTitle),
				// 被截断的文字：图上有一部分文字不在内容块里。
				(!layoutComplete.Valid || layoutComplete.Bool) && !(truncated.Valid && truncated.Bool),
				vis.allowsLevel,
			)
			if decision.denial != "" {
				denied(decision.denial)
				return nil
			}
			boxes = decision.hidden
		}

		switch imageState {
		case "stored":
			if !storedPath.Valid || !storedFormat.Valid {
				unavailable(ImageUnavailableFileMissing)
				return nil
			}
			// 走到这里，图像整体对主体是可见的：应用与标题的等级、没被涂黑的内容块的等级都算披露。
			disclosure.Include(levelPointer(appLevel))
			if hasTitle {
				disclosure.Include(levelPointer(titleLevel))
			}
			for _, b := range blocks {
				if vis.allowsLevel(b.PrivacyLevel) {
					disclosure.Include(b.PrivacyLevel)
				}
			}
			load, path, format = true, storedPath.String, storedFormat.String
		case "withheld":
			// 没保存的原因是"这屏上有处理不了的凭据"：与脱敏处数一样，只告诉用户本人（不变式 24）。
			if principal.IsOwner() {
				unavailable(ImageUnavailableWithheld)
			} else {
				unavailable(ImageUnavailableNone)
			}
		case "expired":
			unavailable(ImageUnavailableExpired)
		default:
			unavailable(ImageUnavailableNone)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	if !load {
		return result, nil
	}

	images := s.images()
	data, err := images.dir.Read(path)
	if errors.Is(err, blob.ErrTooLarge) {
		return &ObservationImage{Status: ImageUnavailable, Unavailable: ImageUnavailableUnreadable}, nil
	}
	if err != nil {
		return &ObservationImage{Status: ImageUnavailable, Unavailable: ImageUnavailableFileMissing}, nil
	}
	rendered, err := images.codec.Render(ctx, data, blob.Format(format), boxes, opts.MaxHeight)
	switch {
	case err == nil:
	case errors.Is(err, blob.ErrMaskingFailed):
		// 遮挡失败时不退回原图。
		return &ObservationImage{Status: ImageDenied, Denial: ImageDenialMaskingFailed}, nil
	case errors.Is(err, blob.ErrScalingFailed):
		return nil, ErrImageScalingFailed
	case errors.Is(err, context.Canceled), errors.Is(err, context.DeadlineExceeded):
		return nil, err
	default:
		// 记录的格式与文件内容对不上、解不出来、超过解析的上限或时限。
		return &ObservationImage{Status: ImageUnavailable, Unavailable: ImageUnavailableUnreadable}, nil
	}
	return &ObservationImage{
		Status: ImageAvailable, Data: rendered.Data, Format: rendered.Format, Width: rendered.Width, Height: rendered.Height,
		Masked: len(boxes), Disclosure: disclosure,
	}, nil
}

// imageBaseLevel 是图像整体的等级（内容块之外的像素）：应用等级与窗口标题等级中较高的一个；没有标题时只看应用。
//
// 任一未分类则未分类（nil）——**除非另一个是 L4**：未分类对引擎是放行的，L4 不是，
// 所以 L4 必须压过未分类，否则"应用未分类、标题是 L4"的画面会以图像的形式交给引擎。
// 这样对每一种主体都有：整体可见 ⇔ 应用与标题各自都可见。
// 数据库里出现认不得的等级值时按 L4 处理，而不是当成未分类。对应 AmaiDatabase.imageBaseLevel。
func imageBaseLevel(appLevel, titleLevel sql.NullInt64, hasTitle bool) *domain.PrivacyLevel {
	levels := []sql.NullInt64{appLevel}
	if hasTitle {
		levels = append(levels, titleLevel)
	}
	var highest *domain.PrivacyLevel
	known := 0
	for _, raw := range levels {
		if !raw.Valid {
			continue
		}
		level, ok := domain.LevelFromInt(raw.Int64)
		if !ok {
			level = domain.CloudProhibited
		}
		known++
		if highest == nil || level > *highest {
			l := level
			highest = &l
		}
	}
	if highest != nil && *highest == domain.CloudProhibited {
		return highest
	}
	if known != len(levels) {
		return nil
	}
	return highest
}

// maskBlock 是图像上的一个内容块：位置（没有时为 nil）与等级（未分类为 nil）。对应 PermissionMask.Block。
type maskBlock struct {
	box   *Box
	level *domain.PrivacyLevel
}

// maskDecision 是权限遮挡的判定：denial 为空时可以提供，hidden 是要涂黑的区域（为空表示整张可见）。
type maskDecision struct {
	hidden []blob.Box
	denial ImageDenial
}

// decideMask 给定一张图像上的全部内容块与访问主体的可见范围，决定原样提供、遮挡后提供，还是拒绝。
//
// 图像与文本共用同一份分级数据：遮哪里由内容块的坐标与等级决定。
// 没有被任何内容块覆盖的像素（图片、图表、没认出来的文字）按 baseLevel 处理——它是这张图整体的等级。
// 对应 ImageMasking.swift 的 PermissionMask.decide，判断的先后也相同：
// 整体等级 → 有没有要遮的 → 坐标是否完整 → 每个要遮的块是否有坐标。
func decideMask(
	blocks []maskBlock, baseLevel *domain.PrivacyLevel, layoutComplete bool, allows func(*domain.PrivacyLevel) bool,
) maskDecision {
	if !allows(baseLevel) {
		return maskDecision{denial: ImageDenialImageLevel}
	}
	var hidden []maskBlock
	for _, b := range blocks {
		if !allows(b.level) {
			hidden = append(hidden, b)
		}
	}
	if len(hidden) == 0 {
		return maskDecision{}
	}
	if !layoutComplete {
		return maskDecision{denial: ImageDenialIncompleteLayout}
	}
	boxes := make([]blob.Box, 0, len(hidden))
	for _, b := range hidden {
		// 有需要遮挡的内容块没有坐标：遮不掉，也不能假定它安全。
		if b.box == nil {
			return maskDecision{denial: ImageDenialUnlocatedContent}
		}
		boxes = append(boxes, blob.Box{X: b.box.X, Y: b.box.Y, Width: b.box.Width, Height: b.box.Height})
	}
	return maskDecision{hidden: boxes}
}

// MARK: 按时间段列出图像

// ObservationFrames 返回这段时间里保存了图像的感知数据，按时间排序，均匀抽取至多 limit 条。
// 有焦点窗口的画面时只取它们（那是用户在看的东西），没有时才取其他窗口与整屏。
// 只列出主体至少能看到应用或标题的；能不能真的取到图像（涂黑、拒绝）仍由 ObservationImage 决定。
// 对应 AmaiDatabase+Images.swift 的 observationFrames。
func (s *Store) ObservationFrames(
	ctx context.Context, principal domain.Principal, from, to time.Time, limit int,
) ([]ObservationFrame, error) {
	if limit <= 0 || to.Before(from) {
		return nil, nil
	}
	var frames []ObservationFrame
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, err := visibilityFor(tx, principal, domain.ScopeObservation)
		if err != nil {
			return err
		}
		// 没有图像授权的主体连"哪些时刻有图"也不告诉。
		allowed, err := imagesAllowed(tx, principal)
		if err != nil || !allowed {
			return err
		}
		app, appArgs := vis.condition("x.app_level")
		title, titleArgs := vis.condition("x.title_level")
		var args []any
		args = append(args, appArgs...)
		args = append(args, titleArgs...)
		args = append(args, toUnix(from), toUnix(to))
		args = append(args, appArgs...)
		args = append(args, titleArgs...)
		rows, err := tx.Query(
			`SELECT o.id, o.wall_time, o.is_focused,
			        CASE WHEN `+app+` THEN x.app_name END AS app_name,
			        CASE WHEN `+title+` THEN x.window_title END AS window_title
			 FROM observation o
			 JOIN context x ON x.id = o.context_id
			 WHERE o.image_blob_id IS NOT NULL AND o.wall_time >= ? AND o.wall_time <= ?
			   AND (`+app+` OR (x.window_title IS NOT NULL AND `+title+`))
			 ORDER BY o.wall_time`, args...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var (
				f              ObservationFrame
				wallTime       float64
				appName, title sql.NullString
			)
			if err := rows.Scan(&f.ID, &wallTime, &f.IsFocused, &appName, &title); err != nil {
				return err
			}
			f.Time = fromUnix(wallTime)
			f.AppName, f.WindowTitle = stringPointer(appName), stringPointer(title)
			frames = append(frames, f)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	var focused []ObservationFrame
	for _, f := range frames {
		if f.IsFocused {
			focused = append(focused, f)
		}
	}
	if len(focused) > 0 {
		frames = focused
	}
	return evenlySampled(frames, limit), nil
}

// evenlySampled 从 items 里均匀抽取至多 limit 个，保留首尾；limit 为 1 时取中间的一个。
func evenlySampled[T any](items []T, limit int) []T {
	if len(items) <= limit {
		return items
	}
	if limit == 1 {
		return []T{items[len(items)/2]}
	}
	step := float64(len(items)-1) / float64(limit-1)
	out := make([]T, limit)
	for i := range out {
		out[i] = items[int(math.Round(float64(i)*step))]
	}
	return out
}
