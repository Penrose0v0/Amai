package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"math"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
)

// 感知概览的取数层：从主数据库读出一段时间的采集，投影成访问主体看得到的样子，交给 overview 包的算法。
// 对应 Sources/AmaiStore/AmaiDatabase+Overview.swift；SQL 与 Swift 相同，输出与 Swift 逐字节一致
// （testdata/overview 下的差分核对：同一份数据库，Swift 与 Go 各生成一次）。
//
// 这里直接填 overview.Timeline，而不是先填 overview.Source 再调 overview.Assemble：Source 要求把时间范围内全部可见块的文字
// 与全部辅助功能内容同时放在内存里，而 Swift 是流式读的（块的文字只在算指纹与长度时经过内存；辅助功能内容逐对读、
// 算完标注就丢）。两条路径的结果相同，由测试逐字段核对（TestOverview_FetchMatchesAssemble）。

// overviewDiagnostics 是一次概览计算的开销，供日志与测试使用。只有数量与耗时。对应 Swift 的 `OverviewDiagnostics`。
type overviewDiagnostics struct {
	Queries         int
	Captures        int
	VisibleCaptures int
	Contents        int
	Blocks          int
	BlockReferences int
	Load            time.Duration
	Build           time.Duration
}

// PerceptionOverview 是感知概览：[from, to) 这段时间里屏幕上发生了什么，渲染后的长度不超过 budget。
// 不调用任何模型，结果确定；记忆生成每次运行看到的主要输入就是它的 Render。
//
// 访问控制与检索一致（ADR-0015），并且在**读取时**完成：算法只拿到这个主体看得到的东西——看不到的内容块不取出来，
// 看不到的应用与标题在分组之前就置空。所以摘录、标题、统计里不会有它看不到的内容，切分的位置也不会因为它看不到的变化而不同。
// 没有任何可见内容的采集，对这个主体当作不存在：它占的时间落在"无可见数据"的空档里，与真正没有采集的时间不可区分。
// 被隐私策略跳过的采集没有等级，按未分类处理：用户本人与 Amai 的引擎看得到（只有原因），下游主体看不到。
//
// 没有授权的主体（没有授权记录的云端引擎与下游 Agent、零值主体）得到 domain.ErrAccessDenied，而不是一份空的概览。
// 整个计算在一个读事务里：时间线、短标识与最后取回的摘录文字来自同一个快照。
func (s *Store) PerceptionOverview(
	ctx context.Context, principal domain.Principal, from, to time.Time, budget overview.Budget,
) (overview.Overview, error) {
	result, _, err := s.perceptionOverview(ctx, principal, toUnix(from), toUnix(to), budget, overview.DefaultParameters())
	return result, err
}

// perceptionOverview 是带参数的形式：from、to 是 Unix 秒（与 Swift 的 `Date.timeIntervalSince1970` 逐位相同，
// 差分核对用它避开 time.Time 的纳秒取整），parameters 是算法参数（实验与测试用；正式路径只用默认值）。
func (s *Store) perceptionOverview(
	ctx context.Context, principal domain.Principal, from, to float64, budget overview.Budget, parameters overview.Parameters,
) (overview.Overview, overviewDiagnostics, error) {
	var result overview.Overview
	var d overviewDiagnostics
	err := s.read(ctx, func(tx *sql.Tx) error {
		started := time.Now()
		vis, err := visibilityFor(tx, principal, domain.ScopeObservation)
		if err != nil {
			return err
		}
		if !principal.IsOwner() {
			d.Queries++
		}
		timelines, err := s.overviewTimelines(tx, from, to, vis, budget, parameters, &d)
		if err != nil {
			return err
		}
		loaded := time.Now()
		if err := s.fail("overview.after-timeline"); err != nil {
			return err
		}

		// 短标识按需取（只取算法实际考虑写出的那些），同一个标识只查一次。
		labels := map[string]string{}
		var labelErr error
		label := func(id string) string {
			if known, ok := labels[id]; ok {
				return known
			}
			short, err := shortObservationID(tx, id)
			if err != nil {
				// 完整标识只是长一些，不会错；但读事务里的查询失败说明这次读取不可信，错误在 Build 之后返回。
				labelErr = err
				short = id
			}
			labels[id] = short
			return short
		}
		condition, conditionArgs := vis.condition("privacy_level", "topics")
		texts := func(blockIDs []int64) (map[int64]string, error) {
			if len(blockIDs) == 0 {
				return map[int64]string{}, nil
			}
			if err := s.fail("overview.texts"); err != nil {
				return nil, err
			}
			d.Queries++
			// 这些块在读取时已经按权限筛过；这里再带一次条件，不依赖前面的步骤没有出错。
			rows, err := tx.Query(
				"SELECT id, text FROM block WHERE id IN (SELECT value FROM json_each(?)) AND "+condition,
				append([]any{jsonIDArray(blockIDs)}, conditionArgs...)...,
			)
			if err != nil {
				return nil, err
			}
			defer rows.Close()
			found := make(map[int64]string, len(blockIDs))
			for rows.Next() {
				var id int64
				var text string
				if err := rows.Scan(&id, &text); err != nil {
					return nil, err
				}
				found[id] = text
			}
			return found, rows.Err()
		}
		result, err = overview.BuildDevices(timelines, from, to, budget, vis.kind != visibleEverything, parameters, label, texts)
		if err != nil {
			return err
		}
		if labelErr != nil {
			return labelErr
		}
		// 取消之后读事务随时会被收回：即使每条查询都没有报错，也不把这次的结果交出去。
		if err := ctx.Err(); err != nil {
			return err
		}
		d.Load = loaded.Sub(started)
		d.Build = time.Since(loaded)
		return nil
	})
	if err != nil {
		// 上下文取消时读事务被数据库层收回，正在进行的查询报的是各种"已关闭"的错误：把原因放在前面，调用方按它判断。
		if cause := ctx.Err(); cause != nil && !errors.Is(err, cause) {
			err = errors.Join(cause, err)
		}
		return overview.Overview{}, overviewDiagnostics{}, err
	}
	// 只有数量与耗时：日志里不出现任何内容、标题、应用名或标识。
	s.log.Info("overview",
		"captures", d.Captures, "visible", d.VisibleCaptures, "contents", d.Contents, "blocks", d.Blocks,
		"segments", len(result.Segments), "excerpts", result.Statistics.ExcerptCount, "queries", d.Queries,
		"loadMs", d.Load.Milliseconds(), "buildMs", d.Build.Milliseconds(),
	)
	return result, d, nil
}

// overviewTimelines 读出各设备的时间线，按设备登记的先后（Hub 所在的设备在最前）。
//
// 每台设备的采集各自成一条时间线：停留时长、窗口切换与空闲都由相邻两次采集算出来，把几台设备的采集交错在一起算出来的
// 切换与时长都是假的（eval/experiments/E25-multi-device-memory）。对这个主体没有任何可见采集的设备当作不存在。
// 只有一台设备有数据时，结果与不分设备时逐字节相同。
func (s *Store) overviewTimelines(
	tx *sql.Tx, from, to float64, vis visibility, budget overview.Budget, p overview.Parameters, d *overviewDiagnostics,
) ([]overview.DeviceTimeline, error) {
	var ids []string
	if from < to {
		err := eachRow(tx, "SELECT DISTINCT device_id FROM capture WHERE wall_time >= ? AND wall_time < ?", []any{from, to},
			func(rows *sql.Rows) error {
				var id string
				if err := rows.Scan(&id); err != nil {
					return err
				}
				ids = append(ids, id)
				return nil
			})
		if err != nil {
			return nil, err
		}
	}
	if len(ids) < 2 {
		timeline, err := s.overviewTimeline(tx, from, to, "", vis, budget, p, d)
		if err != nil {
			return nil, err
		}
		return []overview.DeviceTimeline{{Number: 1, Timeline: timeline}}, nil
	}
	// 编号取自登记的先后，与这段时间里有哪些设备的数据无关：同一台设备在每次运行里都是同一个编号。
	numbers := map[string]int{}
	err := eachRow(tx, "SELECT id FROM device ORDER BY id <> ?, created_at, id", []any{LocalDeviceID}, func(rows *sql.Rows) error {
		var id string
		if err := rows.Scan(&id); err != nil {
			return err
		}
		numbers[id] = len(numbers) + 1
		return nil
	})
	if err != nil {
		return nil, err
	}
	slices.SortFunc(ids, func(a, b string) int { return numbers[a] - numbers[b] })
	var timelines []overview.DeviceTimeline
	for _, id := range ids {
		timeline, err := s.overviewTimeline(tx, from, to, id, vis, budget, p, d)
		if err != nil {
			return nil, err
		}
		if len(timeline.Steps) > 0 {
			timelines = append(timelines, overview.DeviceTimeline{ID: id, Number: numbers[id], Timeline: timeline})
		}
	}
	if len(timelines) == 0 {
		timelines = []overview.DeviceTimeline{{Number: 1, Timeline: &overview.Timeline{}}}
	}
	return timelines, nil
}

// overviewRawStep 是一次采集与代表它的面（查询 1 的一行）。
type overviewRawStep struct {
	time          float64
	idleSeconds   sql.NullFloat64
	skipReason    sql.NullString
	observationID sql.NullString
	contextID     sql.NullInt64
	contentID     sql.NullInt64
}

// overviewRawBackground 是同一次采集里没有焦点、有文字的窗口面。step 是 raw 的下标。
type overviewRawBackground struct {
	step          int
	observationID string
	contextID     int64
	contentID     int64
}

// overviewContextKey 是窗口元数据里可见的部分：只有不可见字段不同的两个窗口是同一个。
type overviewContextKey struct {
	app, bundle, title sql.NullString
}

// overviewTimeline 读出时间范围内的采集，并投影成访问主体看得到的样子。四条查询，行数分别与采集数、窗口数、内容块数、
// 内容到块的引用数成正比；内容块的文字只在计算指纹与长度时经过内存，不保留。
// 对应 `AmaiDatabase.overviewTimeline`（AmaiDatabase+Overview.swift:87-295），逐步照搬。
// device 不为空时只读这台设备的采集。
func (s *Store) overviewTimeline(
	tx *sql.Tx, from, to float64, device string, vis visibility, budget overview.Budget, p overview.Parameters, d *overviewDiagnostics,
) (*overview.Timeline, error) {
	timeline := &overview.Timeline{}
	if !(from < to) {
		return timeline, nil
	}

	// 1. 采集与它的主感知数据：有焦点的优先，窗口先于显示器，只有应用信息的排最后。
	var raw []overviewRawStep
	var rawBackground []overviewRawBackground
	d.Queries++
	onDevice, captureArgs := "", []any{from, to}
	if device != "" {
		onDevice, captureArgs = " AND c.device_id = ?", append(captureArgs, device)
	}
	err := eachRow(tx, `
		SELECT c.id, c.wall_time, c.idle_seconds, c.skip_reason, o.id, o.context_id, o.text_content_id,
		       o.scope, o.is_focused
		FROM capture c LEFT JOIN observation o ON o.capture_id = c.id
		WHERE c.wall_time >= ? AND c.wall_time < ?`+onDevice+`
		ORDER BY c.wall_time, c.id, o.is_focused DESC,
		         CASE o.scope WHEN 'window' THEN 0 WHEN 'display' THEN 1 ELSE 2 END, o.id`,
		captureArgs,
		func() func(rows *sql.Rows) error {
			var previous string
			first := true
			return func(rows *sql.Rows) error {
				var captureID string
				var step overviewRawStep
				var scope sql.NullString
				var focused sql.NullInt64
				if err := rows.Scan(
					&captureID, &step.time, &step.idleSeconds, &step.skipReason, &step.observationID, &step.contextID,
					&step.contentID, &scope, &focused,
				); err != nil {
					return err
				}
				if !first && captureID == previous {
					if p.BackgroundShare > 0 && scope.Valid && scope.String == "window" && focused.Valid && focused.Int64 == 0 &&
						step.observationID.Valid && step.contextID.Valid && step.contentID.Valid {
						rawBackground = append(rawBackground, overviewRawBackground{
							step: len(raw) - 1, observationID: step.observationID.String,
							contextID: step.contextID.Int64, contentID: step.contentID.Int64,
						})
					}
					return nil
				}
				first, previous = false, captureID
				raw = append(raw, step)
				return nil
			}
		}(),
	)
	if err != nil {
		return nil, err
	}
	d.Captures += len(raw)
	if err := s.fail("overview.after-captures"); err != nil {
		return nil, err
	}

	// 2. 窗口元数据。看不到的字段在这里置空，之后的分组与切分只认可见的部分。
	type contextInfo struct {
		index                    int
		appVisible, titleVisible bool
	}
	contexts := map[int64]contextInfo{}
	contextSet := map[int64]struct{}{}
	contentSet := map[int64]struct{}{}
	for i := range raw {
		if raw[i].contextID.Valid {
			contextSet[raw[i].contextID.Int64] = struct{}{}
		}
		if raw[i].contentID.Valid {
			contentSet[raw[i].contentID.Int64] = struct{}{}
		}
	}
	for i := range rawBackground {
		contextSet[rawBackground[i].contextID] = struct{}{}
		contentSet[rawBackground[i].contentID] = struct{}{}
	}
	if len(contextSet) > 0 {
		d.Queries++
		indexes := map[overviewContextKey]int{}
		err := eachRow(tx, `
			SELECT id, app_name, bundle_id, window_title, app_level, title_level, app_topics, title_topics FROM context
			WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id`,
			[]any{jsonIDArray(sortedIDs(contextSet))},
			func(rows *sql.Rows) error {
				var id int64
				var app, bundle, title sql.NullString
				var appLevel, titleLevel, appTopics, titleTopics sql.NullInt64
				if err := rows.Scan(&id, &app, &bundle, &title, &appLevel, &titleLevel, &appTopics, &titleTopics); err != nil {
					return err
				}
				appVisible := vis.allows(appLevel, appTopics)
				titleVisible := title.Valid && vis.allows(titleLevel, titleTopics)
				var key overviewContextKey
				if appVisible {
					key.app, key.bundle = app, bundle
				}
				if titleVisible {
					key.title = title
				}
				index, ok := indexes[key]
				if !ok {
					timeline.Contexts = append(timeline.Contexts, overview.Context{
						AppName: stringPointer(key.app), BundleID: stringPointer(key.bundle), WindowTitle: stringPointer(key.title),
					})
					index = len(timeline.Contexts) - 1
					indexes[key] = index
				}
				contexts[id] = contextInfo{index: index, appVisible: appVisible, titleVisible: titleVisible}
				return nil
			},
		)
		if err != nil {
			return nil, err
		}
	}

	// 3. 可见的内容块：指纹、长度、写成摘录的开销。看不到的块不取出来。
	blockIndex := map[int64]int{}
	contentIndex := map[int64]int{}
	if len(contentSet) > 0 {
		contentList := jsonIDArray(sortedIDs(contentSet))
		condition, conditionArgs := vis.condition("b.privacy_level", "b.topics")
		d.Queries += 2
		// 同一行文字（滚动、换了位置）是不同的块、相同的指纹：线索只按指纹算一次。
		cues := map[uint64]int{}
		err := eachRow(tx, `
			SELECT b.id, b.text FROM block b
			WHERE b.id IN (SELECT cb.block_id FROM content_block cb
			               WHERE cb.content_id IN (SELECT value FROM json_each(?)))
			  AND `+condition+`
			ORDER BY b.id`,
			append([]any{contentList}, conditionArgs...),
			func(rows *sql.Rows) error {
				var id int64
				// 文字只在这一轮循环里用：算完指纹、长度与线索就不再引用，不随时间线留在内存里。
				var text string
				if err := rows.Scan(&id, &text); err != nil {
					return err
				}
				scalars, units := overview.Measure(text, p.MaxLineScalars, budget)
				key := overview.Fingerprint(text)
				cue := 0
				if p.CueBonus > 0 {
					cached, ok := cues[key]
					if !ok {
						cached = overview.CueCount(text)
						cues[key] = cached
					}
					cue = cached
				}
				blockIndex[id] = len(timeline.Blocks)
				timeline.Blocks = append(timeline.Blocks, overview.Block{
					ID: id, Key: key, Scalars: clampToInt32(scalars), Units: clampToInt32(units), Cues: cue,
				})
				return nil
			},
		)
		if err != nil {
			return nil, err
		}
		if err := s.fail("overview.after-blocks"); err != nil {
			return nil, err
		}

		// 4. 每份内容由哪些块组成。只留可见的块；同一行文字在一份内容里出现多次时留第一次。
		currentID := int64(-1)
		var current []int
		keys := map[uint64]struct{}{}
		closeContent := func() {
			if currentID < 0 || len(current) == 0 {
				return
			}
			contentIndex[currentID] = len(timeline.Contents)
			timeline.Contents = append(timeline.Contents, current)
		}
		err = eachRow(tx, `
			SELECT content_id, block_id FROM content_block
			WHERE content_id IN (SELECT value FROM json_each(?)) ORDER BY content_id, ordinal`,
			[]any{contentList},
			func(rows *sql.Rows) error {
				var contentID, blockID int64
				if err := rows.Scan(&contentID, &blockID); err != nil {
					return err
				}
				if contentID != currentID {
					closeContent()
					currentID = contentID
					current = nil
					clear(keys)
				}
				d.BlockReferences++
				if index, ok := blockIndex[blockID]; ok {
					key := timeline.Blocks[index].Key
					if _, seen := keys[key]; !seen {
						keys[key] = struct{}{}
						current = append(current, index)
					}
				}
				return nil
			},
		)
		if err != nil {
			return nil, err
		}
		closeContent()
	}
	d.Blocks += len(timeline.Blocks)
	d.Contents += len(timeline.Contents)

	// 5. 逐次采集判断可见性。规则与 Observation 相同：有可见的内容块、或应用可见、或标题可见。
	//    没有等级的记录（被跳过的采集、没有任何面的采集）按未分类处理。
	unclassifiedVisible := vis.allows(sql.NullInt64{}, sql.NullInt64{})
	reasonIndex := map[string]int{}
	timeline.Steps = make([]overview.Step, 0, len(raw))
	visibleStep := func(item *overviewRawStep) (overview.Step, bool) {
		step := overview.NewStep(item.time)
		// `(item.idleSeconds ?? 0) >= parameters.idleSeconds`：NullFloat64 无效时 Float64 是 0。
		idle := item.idleSeconds.Float64 >= p.IdleSeconds
		var info contextInfo
		hasContext := false
		if item.observationID.Valid && item.contextID.Valid {
			info, hasContext = contexts[item.contextID.Int64]
		}
		switch {
		case item.skipReason.Valid:
			if !unclassifiedVisible {
				return step, false
			}
			index, ok := reasonIndex[item.skipReason.String]
			if !ok {
				timeline.SkipReasons = append(timeline.SkipReasons, item.skipReason.String)
				index = len(timeline.SkipReasons) - 1
				reasonIndex[item.skipReason.String] = index
			}
			step.SkipReason = index
		case hasContext:
			content, hasContent := overview.None, false
			if item.contentID.Valid {
				content, hasContent = contentIndex[item.contentID.Int64]
			}
			if !hasContent && !info.appVisible && !info.titleVisible {
				return step, false
			}
			observation := item.observationID.String
			step.ObservationID = &observation
			step.Context = info.index
			if hasContent {
				step.Content = content
			}
			step.IsIdle = idle
		default:
			if !unclassifiedVisible {
				return step, false
			}
			step.IsIdle = idle
		}
		return step, true
	}
	var shown []string
	nextBackground := 0
	for rawIndex := range raw {
		step, exists := visibleStep(&raw[rawIndex])
		if exists {
			timeline.Steps = append(timeline.Steps, step)
			if step.ObservationID != nil {
				shown = append(shown, *step.ObservationID)
			}
		}
		// 后台窗口跟着它所在的采集：采集对这个主体不存在时它们也不存在；没有可见文字的后台窗口不列。
		for nextBackground < len(rawBackground) && rawBackground[nextBackground].step == rawIndex {
			side := &rawBackground[nextBackground]
			nextBackground++
			if !exists {
				continue
			}
			info, ok := contexts[side.contextID]
			if !ok {
				continue
			}
			content, ok := contentIndex[side.contentID]
			if !ok {
				continue
			}
			timeline.Background = append(timeline.Background, overview.Background{
				Step: len(timeline.Steps) - 1, Context: info.index, Content: content, ObservationID: side.observationID,
			})
			shown = append(shown, side.observationID)
		}
	}
	d.VisibleCaptures += len(timeline.Steps)
	if err := s.overviewAnnotations(tx, timeline, shown, vis, budget, p); err != nil {
		return nil, err
	}
	return timeline, nil
}

// overviewAnnotations 算概览里的行需要的两种标注（草稿与界面元素标签），都来自辅助功能内容，一起算。
// 只看访问主体能看到的块：输入框的范围、标签都只取可见的辅助功能块，与 Observation 给同一个主体看到的一致。
// 只有读到辅助功能内容的感知数据可能有标注，其余不查。对应 `AmaiDatabase.overviewAnnotations`（AmaiDatabase+Overview.swift:306-357）。
//
// 画面不变时每次感知都是同一对（辅助功能内容，文字内容），同一对的结果相同：按这一对缓存结果，每份内容只读一次，
// 读出来的块算完就丢。
func (s *Store) overviewAnnotations(
	tx *sql.Tx, timeline *overview.Timeline, observations []string, vis visibility, budget overview.Budget, p overview.Parameters,
) error {
	if len(observations) == 0 {
		return nil
	}
	unique := slices.Clone(observations)
	slices.Sort(unique)
	unique = slices.Compact(unique)
	encoded, err := json.Marshal(unique)
	if err != nil {
		return err
	}
	type pair struct {
		ax   int64
		text sql.NullInt64
	}
	type annotated struct {
		observation string
		pair        pair
	}
	var rows []annotated
	err = eachRow(tx, `
		SELECT id, text_content_id, ax_content_id FROM observation
		WHERE ax_content_id IS NOT NULL AND id IN (SELECT value FROM json_each(?))
		ORDER BY id`,
		[]any{string(encoded)},
		func(r *sql.Rows) error {
			var row annotated
			if err := r.Scan(&row.observation, &row.pair.text, &row.pair.ax); err != nil {
				return err
			}
			rows = append(rows, row)
			return nil
		},
	)
	if err != nil {
		return err
	}
	if err := s.fail("overview.after-annotation-rows"); err != nil {
		return err
	}
	computed := map[pair]overview.Annotation{}
	for i := range rows {
		row := &rows[i]
		entry, ok := computed[row.pair]
		if !ok {
			all, err := blocksOf(tx, row.pair.ax)
			if err != nil {
				return err
			}
			ax := overviewElements(filterBlocks(all, vis))
			wantsLabels := p.LabelExtraScalars > 0 && row.pair.text.Valid && len(ax) > 0
			hasInput := false
			for j := range ax {
				if ax[j].IsEditable() {
					hasInput = true
					break
				}
			}
			if hasInput || wantsLabels {
				var text []overview.ElementBlock
				if row.pair.text.Valid {
					all, err := blocksOf(tx, row.pair.text.Int64)
					if err != nil {
						return err
					}
					text = overviewElements(filterBlocks(all, vis))
				}
				entry = overview.Annotate(ax, text, budget, p)
			}
			computed[row.pair] = entry
		}
		if len(entry.Drafts) > 0 {
			if timeline.Drafts == nil {
				timeline.Drafts = map[string]map[int64]struct{}{}
			}
			ids := timeline.Drafts[row.observation]
			if ids == nil {
				ids = make(map[int64]struct{}, len(entry.Drafts))
				timeline.Drafts[row.observation] = ids
			}
			for id := range entry.Drafts {
				ids[id] = struct{}{}
			}
		}
		if len(entry.Labels) > 0 {
			if timeline.Labels == nil {
				timeline.Labels = map[string]map[int64]overview.Label{}
			}
			timeline.Labels[row.observation] = entry.Labels
		}
	}
	return nil
}

// overviewElements 把内容块变成算标注用的形式：标识、文字、角色与位置。
func overviewElements(blocks []ObservationBlock) []overview.ElementBlock {
	out := make([]overview.ElementBlock, len(blocks))
	for i := range blocks {
		b := &blocks[i]
		out[i] = overview.ElementBlock{ID: b.ID, Text: b.Text, Role: b.Role}
		if b.Box != nil {
			out[i].Box = &overview.Box{X: b.Box.X, Y: b.Box.Y, Width: b.Box.Width, Height: b.Box.Height}
		}
	}
	return out
}

// eachRow 执行一条查询并逐行交给 scan：一次只有一行在内存里（Swift 的 `Row.fetchCursor`）。
func eachRow(q querier, query string, args []any, scan func(rows *sql.Rows) error) error {
	rows, err := q.Query(query, args...)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		if err := scan(rows); err != nil {
			return err
		}
	}
	return rows.Err()
}

// jsonIDArray 把一组标识写成 JSON 数组，作为 `json_each(?)` 的参数：标识的个数不受 SQLite 绑定参数上限的限制。
func jsonIDArray(ids []int64) string {
	var b strings.Builder
	b.Grow(len(ids)*8 + 2)
	b.WriteByte('[')
	for i, id := range ids {
		if i > 0 {
			b.WriteByte(',')
		}
		b.WriteString(strconv.FormatInt(id, 10))
	}
	b.WriteByte(']')
	return b.String()
}

func sortedIDs(set map[int64]struct{}) []int64 {
	ids := make([]int64, 0, len(set))
	for id := range set {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	return ids
}

// clampToInt32 对应 Swift 的 `Int32(clamping:)`：时间线里的长度与开销在 Swift 里是 Int32。
func clampToInt32(value int) int {
	return min(max(value, math.MinInt32), math.MaxInt32)
}
