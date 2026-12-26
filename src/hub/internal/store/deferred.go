package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"slices"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 事后识别（对应 AmaiDatabase+DeferredRecognition.swift）。
//
// 窗口级采集在不能做文字识别时，感知数据照常入库（应用、标题、窗口几何、辅助功能内容都在），ocr_state = deferred，
// 并在 deferred_ocr 里记下补做所需的位置与几何。补做在设备上进行，经与正常批次相同的脱敏与 L4 检测之后，
// 用 CompleteDeferredRecognition 把文字挂到已有的感知数据上。
//
// 不变量（不变式 7）：
//   - 只有还在等待中的（deferred_ocr 里还有它的行）才会被填上。用户删除时间段时这一行随感知数据级联删除，
//     之后完成的识别找不到它就不写——删掉的数据不会因为补做而复活；墓碑范围内的同样不写。
//   - 这里不保存任何图像与未脱敏的文字。

// PendingDeferredRecognitions 返回现在可以做的事后识别任务，按时间从早到晚。还在重试等待期的不返回。
//
// 任务里有原始缓冲的引用，以及各条感知数据的应用与窗口标题（全部等级）：只给用户本人。
// Swift 里它是包内接口（不经访问主体，只给本机的补做流程）；原始缓冲的引用本来就只给用户本人（不变式 24）。
func (s *Store) PendingDeferredRecognitions(ctx context.Context, principal domain.Principal, now time.Time, limit int) ([]DeferredRecognitionTask, error) {
	if err := requireOwner(principal, "deferred_recognition"); err != nil {
		return nil, err
	}
	var tasks []DeferredRecognitionTask
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis := visibility{kind: visibleEverything}
		if limit <= 0 {
			return nil
		}
		rows, err := tx.Query(
			`SELECT d.observation_id, d.wall_time, d.reason, d.raw_ref, d.region_x, d.region_y, d.region_w, d.region_h,
			        d.coverage_x, d.coverage_y, d.coverage_w, d.coverage_h, d.visible_parts, d.attempts, o.x, o.y, o.w, o.h
			 FROM deferred_ocr d JOIN observation o ON o.id = d.observation_id
			 WHERE d.same_as IS NULL AND (d.retry_after IS NULL OR d.retry_after <= ?)
			 ORDER BY d.wall_time, d.observation_id
			 LIMIT ?`, toUnix(now), limit)
		if err != nil {
			return err
		}
		for rows.Next() {
			var task DeferredRecognitionTask
			var wallTime float64
			var parts sql.NullString
			var x, y, w, h sql.NullFloat64
			if err := rows.Scan(
				&task.ObservationID, &wallTime, &task.Reason, &task.RawRef,
				&task.Region.X, &task.Region.Y, &task.Region.Width, &task.Region.Height,
				&task.Coverage.X, &task.Coverage.Y, &task.Coverage.Width, &task.Coverage.Height,
				&parts, &task.Attempts, &x, &y, &w, &h,
			); err != nil {
				rows.Close()
				return err
			}
			task.WallTime = fromUnix(wallTime)
			task.Frame = task.Coverage
			if x.Valid && y.Valid && w.Valid && h.Valid && w.Float64 > 0 && h.Float64 > 0 {
				task.Frame = Rect{X: x.Float64, Y: y.Float64, Width: w.Float64, Height: h.Float64}
			}
			if parts.Valid {
				var values [][]float64
				if json.Unmarshal([]byte(parts.String), &values) == nil {
					for _, v := range values {
						if len(v) == 4 {
							task.VisibleParts = append(task.VisibleParts, Box{X: v[0], Y: v[1], Width: v[2], Height: v[3]})
						}
					}
				}
			}
			tasks = append(tasks, task)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		for i := range tasks {
			id := tasks[i].ObservationID
			rows, err := tx.Query(
				`SELECT o.id, o.wall_time, o.scope, x.app_name, x.bundle_id, x.window_title, x.app_level, x.title_level, x.app_topics, x.title_topics
				 FROM deferred_ocr d
				 JOIN observation o ON o.id = d.observation_id
				 JOIN context x ON x.id = o.context_id
				 WHERE d.observation_id = ? OR d.same_as = ?
				 ORDER BY (d.observation_id = ?) DESC, d.wall_time, d.observation_id`, id, id, id)
			if err != nil {
				return err
			}
			for rows.Next() {
				var target DeferredTarget
				var wallTime float64
				var scope string
				var app, bundle, title sql.NullString
				var appLevel, titleLevel, appTopics, titleTopics sql.NullInt64
				if err := rows.Scan(&target.ObservationID, &wallTime, &scope, &app, &bundle, &title, &appLevel, &titleLevel, &appTopics, &titleTopics); err != nil {
					rows.Close()
					return err
				}
				target.WallTime = fromUnix(wallTime)
				target.ContentBelongsToApp = scope == "window"
				if vis.allows(appLevel, appTopics) {
					target.AppName, target.BundleID = stringPointer(app), stringPointer(bundle)
				}
				if vis.allows(titleLevel, titleTopics) {
					target.WindowTitle = stringPointer(title)
				}
				tasks[i].Targets = append(tasks[i].Targets, target)
			}
			if err := errors.Join(rows.Err(), rows.Close()); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return tasks, nil
}

// CompleteDeferredRecognition 把事后识别的结果挂到已有的感知数据上，ocr_state 改成结果，并结束它们的等待。一个事务。
//
// 只写还在等待中的：用户已经删除的（deferred_ocr 里没有它的行）、落在墓碑里的、已经被填过的，一律跳过并计入 Gone。
// 内容的去重、L4 复检与新增内容块的规则与正常写入相同。补写的感知数据早于记忆生成已处理到的位置时，
// 时间范围记入待补做。ref 是这条补写在设备发件流里的位置（零值表示不属于任何流）。
func (s *Store) CompleteDeferredRecognition(ctx context.Context, results []DeferredTextWrite, ref StreamRef, now time.Time) (DeferredCompletionOutcome, error) {
	if ref.DeviceID == "" {
		ref.DeviceID = LocalDeviceID
	}
	if len(results) == 0 && ref.StreamID == "" {
		return DeferredCompletionOutcome{}, nil
	}
	results = slices.Clone(results)
	for i := range results {
		results[i].ObservationID = canonicalID(results[i].ObservationID)
	}
	var outcome DeferredCompletionOutcome
	err := s.write(ctx, func(tx *sql.Tx) error {
		outcome = DeferredCompletionOutcome{}
		if err := requireUsableDevice(tx, ref.DeviceID); err != nil {
			return err
		}
		// 指向别人的先结束等待，被指向的最后：否则被指向的那一行先删，其余各条会被置空、改为自己排队。
		ordered := make([]DeferredTextWrite, 0, len(results))
		if len(results) > 0 {
			ids := make([]string, len(results))
			for i, r := range results {
				ids[i] = r.ObservationID
			}
			followerIDs, err := queryStrings(tx,
				"SELECT observation_id FROM deferred_ocr WHERE same_as IS NOT NULL AND observation_id IN ("+placeholders(len(ids))+")",
				anySlice(ids)...)
			if err != nil {
				return err
			}
			followers := make(map[string]bool, len(followerIDs))
			for _, id := range followerIDs {
				followers[id] = true
			}
			for _, r := range results {
				if followers[r.ObservationID] {
					ordered = append(ordered, r)
				}
			}
			for _, r := range results {
				if !followers[r.ObservationID] {
					ordered = append(ordered, r)
				}
			}
		}
		for _, result := range ordered {
			var t float64
			var contextID int64
			var bundleID sql.NullString
			var deviceID string
			var axContentID sql.NullInt64
			err := tx.QueryRow(
				`SELECT o.wall_time, o.context_id, x.bundle_id, o.device_id, o.ax_content_id FROM observation o
				 JOIN deferred_ocr d ON d.observation_id = o.id
				 JOIN context x ON x.id = o.context_id
				 WHERE o.id = ? AND o.ocr_state = ?`, result.ObservationID, deferredState,
			).Scan(&t, &contextID, &bundleID, &deviceID, &axContentID)
			if errors.Is(err, sql.ErrNoRows) {
				outcome.Gone++
				continue
			}
			if err != nil {
				return err
			}
			erased, err := inTombstone(tx, deviceID, t)
			if err != nil {
				return err
			}
			if erased {
				// 正常情况下墓碑范围内的感知数据已经随删除一起没了；这里再挡一次。
				if _, err := tx.Exec("DELETE FROM deferred_ocr WHERE observation_id = ?", result.ObservationID); err != nil {
					return err
				}
				outcome.Gone++
				continue
			}
			blocks, err := s.prepareBlocks(result.Blocks, stringPointer(bundleID))
			if err != nil {
				return err
			}
			newBlocks := 0
			var touched []int64
			contentID, err := contentIDFor(tx, "ocr", blocks, extractionHash(hashesOf(blocks)), contextID,
				result.Truncated, result.RedactionCount, t, &newBlocks, &touched)
			if err != nil {
				return err
			}
			// 事后补上的文字与当时的辅助功能内容对应起来。
			linked, err := linkObservation(tx, contentID, axContentID)
			if err != nil {
				return err
			}
			if err := s.settleBlockLevels(tx, append(touched, linked...)); err != nil {
				return err
			}
			state := result.OCRState
			if state == deferredState {
				state = "failed"
			}
			if _, err := tx.Exec("UPDATE observation SET text_content_id = ?, ocr_state = ? WHERE id = ?", contentID, state, result.ObservationID); err != nil {
				return err
			}
			if err := s.fail("deferred.after-fill"); err != nil {
				return err
			}
			if _, err := tx.Exec("DELETE FROM deferred_ocr WHERE observation_id = ?", result.ObservationID); err != nil {
				return err
			}
			// 文字晚于记忆生成才补上：与晚到的批次一样记入待补做。
			if _, err := recordLateRange(tx, deviceID, t, toUnix(now)); err != nil {
				return err
			}
			outcome.Completed++
			outcome.NewBlocks += newBlocks
		}
		var err error
		outcome.AckedSeq, err = acknowledge(tx, ref, ref.Seq, ref.Seq, toUnix(now))
		return err
	})
	if err != nil {
		return DeferredCompletionOutcome{}, err
	}
	return outcome, nil
}

// PostponeDeferredRecognition 记下这次没做成、之后再试：失败次数与最早的重试时间。已经不在等待中的不做任何事。
func (s *Store) PostponeDeferredRecognition(ctx context.Context, observationID string, attempts int, retryAfter time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec(
			"UPDATE deferred_ocr SET attempts = ?, retry_after = ? WHERE observation_id = ?",
			attempts, toUnix(retryAfter), canonicalID(observationID),
		)
		return err
	})
}
