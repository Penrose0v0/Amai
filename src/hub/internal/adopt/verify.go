package adopt

import (
	"context"
	"fmt"
	"slices"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// Verification 是"接管前后逐表等价、全文索引重建后检索结果一致"的核对结果。只有表名、数量与哈希。
type Verification struct {
	// Tables：参与比较的基线表的数量；Rows：它们的总行数（接管前）。
	Tables int   `json:"tables"`
	Rows   int64 `json:"rows"`
	// Mismatched：行数或摘要不同的表，以及等级不合规则的列。
	Mismatched []string `json:"mismatched,omitempty"`
	// Problems：完整性检查与外键检查发现的问题（只有表名与类别）。
	Problems []string `json:"problems,omitempty"`
	// Probes：全文检索的探测次数；ProbeMismatches：结果不同的探测（索引表与检索词的哈希）。
	Probes          int      `json:"probes"`
	ProbeMismatches []string `json:"probe_mismatches,omitempty"`
}

// OK 报告核对是否全部通过。
func (v Verification) OK() bool {
	return len(v.Mismatched) == 0 && len(v.Problems) == 0 && len(v.ProbeMismatches) == 0
}

func (v Verification) err(stage string) error {
	if v.OK() {
		return nil
	}
	return fmt.Errorf("adopt: %s verification failed: %d tables differ, %d integrity problems, %d search probes differ",
		stage, len(v.Mismatched), len(v.Problems), len(v.ProbeMismatches))
}

// probesPerIndex：每张全文索引表取多少个检索词做探测。
const probesPerIndex = 40

// Compare 比较接管前的快照（Swift 建的全文索引）与接管后的数据库（Go 重建的全文索引）：
// 基线表逐表的行数与内容摘要相同，隐私等级只升不降（store.CompareLevels）；接管后的库完整性与外键检查通过；同一组检索词在两边命中相同的行。
// expected 是快照的指纹（备份时算好的；为 nil 时现算）。
func Compare(ctx context.Context, snapshot string, expected map[string]store.TableFingerprint, adopted string) (Verification, error) {
	var v Verification
	if expected == nil {
		var err error
		if expected, err = store.BaselineFingerprints(ctx, snapshot, true); err != nil {
			return v, err
		}
	}
	actual, err := store.BaselineFingerprints(ctx, adopted, false)
	if err != nil {
		return v, err
	}
	// 隐私等级由接管时的迁移按规则改变：有等级列的表比较其余的列，等级另外核对。
	contentBefore, err := store.ContentFingerprints(ctx, snapshot, true)
	if err != nil {
		return v, err
	}
	contentAfter, err := store.ContentFingerprints(ctx, adopted, false)
	if err != nil {
		return v, err
	}
	v.Tables = len(expected)
	for table, want := range expected {
		v.Rows += want.Rows
		got, ok := actual[table]
		if content, hasLevels := contentBefore[table]; hasLevels {
			want, got = content, contentAfter[table]
		}
		if !ok || got != want {
			v.Mismatched = append(v.Mismatched, table)
		}
	}
	levels, err := store.CompareLevels(ctx, snapshot, adopted)
	if err != nil {
		return v, err
	}
	v.Mismatched = append(v.Mismatched, levels...)
	slices.Sort(v.Mismatched)
	if v.Problems, err = store.CheckFile(ctx, adopted, false); err != nil {
		return v, err
	}
	probes, err := store.FullTextProbes(ctx, snapshot, true, probesPerIndex)
	if err != nil {
		return v, err
	}
	v.Probes = len(probes)
	before, err := store.FullTextMatches(ctx, snapshot, true, probes)
	if err != nil {
		return v, err
	}
	after, err := store.FullTextMatches(ctx, adopted, false, probes)
	if err != nil {
		return v, err
	}
	for i := range probes {
		if !slices.Equal(before[i], after[i]) {
			v.ProbeMismatches = append(v.ProbeMismatches, probes[i].Table+":"+probes[i].Hash)
		}
	}
	return v, nil
}
