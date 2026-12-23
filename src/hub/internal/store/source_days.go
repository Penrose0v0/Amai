package store

import (
	"context"
	"database/sql"
	"slices"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 长期记忆的来源日期，由证据推出。
//
// memory.source_days 只有导入的与调用方给出日期的记忆才有；记忆生成只写来源关联。日期在读取时从关联推出，
// 所以已有的记忆不需要迁移，证据被删除之后它的日期也随之消失。

// EvidenceDays 返回每条记忆的关键证据所在的日期（yyyy-MM-dd，升序、不重复）；没有的记忆不在结果里。
//
// 谁读得到一条记忆，谁就读得到它的来源日期：日期是记忆的一部分，与导入的记忆自带的日期相同，不需要活动或屏幕记录的授权
// （docs/mcp.md；证据本身仍由 Evidence 按授权过滤）。两条限制使日期不透露读不到的内容（ADR-0024 决定三）：
//   - 只算关键证据：记忆的内容与等级都来自它们；覆盖范围（coverage）不算；
//   - 已知等级超过这个主体在记忆所在分区的上限的证据不算。记忆的等级不低于关键证据，所以只有用户把记忆调低时才会遇到。
//
// 不可见的记忆与不存在的一样，不在结果里。活动用它自己的 day；感知数据按 location 换算（与活动的 day 同一个时区，
// 由调用方给出）；内容块可能反复出现，取引用它时最近的一次。
func (s *Store) EvidenceDays(
	ctx context.Context, principal domain.Principal, memoryIDs []string, location *time.Location,
) (map[string][]string, error) {
	out := map[string][]string{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		for _, id := range memoryIDs {
			source, ok, err := visibleSource(tx, MemoryRef(id), principal)
			if err != nil {
				return err
			}
			if !ok {
				continue
			}
			days, err := evidenceDays(tx, source, principal, location)
			if err != nil {
				return err
			}
			if len(days) > 0 {
				out[id] = days
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func evidenceDays(q querier, memory DerivedRef, principal domain.Principal, location *time.Location) ([]string, error) {
	var category string
	if err := q.QueryRow("SELECT category FROM memory WHERE id = ?", memory.id).Scan(&category); err != nil {
		return nil, err
	}
	vis, err := visibilityFor(q, principal, domain.ScopeMemory(category))
	if err != nil {
		return nil, err
	}
	type datedEvidence struct {
		keyEvidence
		day  sql.NullString
		time sql.NullFloat64
	}
	rows, err := queryRows(q, func(rows *sql.Rows) (datedEvidence, error) {
		var row datedEvidence
		err := rows.Scan(&row.kind, &row.id, &row.located, &row.day, &row.time)
		return row, err
	},
		`SELECT l.to_kind, l.to_id, l.located,
		        CASE l.to_kind WHEN 'activity' THEN (SELECT day FROM activity WHERE id = l.to_id) END,
		        CASE l.to_kind
		        WHEN 'observation' THEN (SELECT wall_time FROM observation WHERE id = l.to_id)
		        WHEN 'block' THEN (
		            SELECT COALESCE(MAX(CASE WHEN t.wall_time <= l.created_at THEN t.wall_time END), MIN(t.wall_time)) FROM (
		                SELECT o.wall_time FROM content_block cb JOIN observation o ON o.text_content_id = cb.content_id
		                WHERE cb.block_id = CAST(l.to_id AS INTEGER)
		                UNION ALL
		                SELECT o.wall_time FROM content_block cb JOIN observation o ON o.ax_content_id = cb.content_id
		                WHERE cb.block_id = CAST(l.to_id AS INTEGER)) t)
		        END
		 FROM link l WHERE l.from_kind = 'memory' AND l.from_id = ? AND l.role = 'key' AND l.state = 'valid'`, memory.id)
	if err != nil {
		return nil, err
	}
	var days []string
	var terms scopeTerms
	for _, row := range rows {
		mix, ok, err := linkMix(q, memory, row.kind, row.id, row.located, &terms)
		if err != nil {
			return nil, err
		}
		// 没有等级的证据与计算记忆的等级时一样，不参与判断。
		if !ok || (mix.highest.Valid && !vis.allows(mix.highest, sql.NullInt64{})) {
			continue
		}
		switch {
		case row.day.Valid:
			days = append(days, row.day.String)
		case row.time.Valid:
			days = append(days, fromUnix(row.time.Float64).In(location).Format("2006-01-02"))
		}
	}
	slices.Sort(days)
	return slices.Compact(days), nil
}
