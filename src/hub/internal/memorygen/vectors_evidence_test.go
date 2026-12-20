package memorygen

import "testing"

// TestVectorsEvidence：EvidenceRef(parsing:)?.label（Go：ParseEvidenceRef 与 Label），testdata/spec/memorygen/evidence.jsonl。
// 解析失败时 out 为 null。
func TestVectorsEvidence(t *testing.T) {
	type row struct {
		In  string  `json:"in"`
		Out *string `json:"out"`
	}
	failures := vecFailures{t: t}
	lines := vecLines(t, "evidence.jsonl")
	accepted := 0
	for _, line := range lines {
		var r row
		vecDecode(t, line, &r)
		var got *string
		if ref, ok := ParseEvidenceRef(r.In); ok {
			label := ref.Label()
			got = &label
			accepted++
		}
		if (got == nil) != (r.Out == nil) || (got != nil && *got != *r.Out) {
			failures.add("ParseEvidenceRef(%q) = %v, want %v", r.In, vecOr(got, "<nil>"), vecOr(r.Out, "<nil>"))
		}
	}
	failures.done(len(lines))
	t.Logf("evidence: %d inputs, %d accepted", len(lines), accepted)
}
