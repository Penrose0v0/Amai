package store

import (
	"context"
	"crypto/sha256"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 每个事务边界的崩溃安全：在写事务的中途注入错误，事务回滚之后数据库的**全部**内容与之前逐行相同。
// （进程在事务中途崩溃时 SQLite 的日志给出同样的结果：未提交的事务不留任何改动。）

// fingerprint 是数据库全部表内容的摘要：每张表的每一行、每一列。全文索引按它能回答的查询来比较（行数）。
func fingerprint(t *testing.T, s *Store) string {
	t.Helper()
	rows, err := s.readDB.Query(
		`SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '%_fts_%' ORDER BY name`)
	noError(t, err)
	var tables []string
	for rows.Next() {
		var name string
		noError(t, rows.Scan(&name))
		tables = append(tables, name)
	}
	noError(t, rows.Close())
	h := sha256.New()
	for _, table := range tables {
		query := "SELECT * FROM " + table
		if strings.HasSuffix(table, "_fts") {
			query = "SELECT COUNT(*) FROM " + table
		}
		data, err := s.readDB.Query(query)
		noError(t, err)
		columns, err := data.Columns()
		noError(t, err)
		fmt.Fprintf(h, "## %s %v\n", table, columns)
		var lines []string
		for data.Next() {
			values := make([]any, len(columns))
			pointers := make([]any, len(columns))
			for i := range values {
				pointers[i] = &values[i]
			}
			noError(t, data.Scan(pointers...))
			lines = append(lines, fmt.Sprintf("%#v", values))
		}
		noError(t, data.Close())
		// 行的顺序不属于内容：排好序再摘要。
		slices.Sort(lines)
		for _, line := range lines {
			fmt.Fprintln(h, line)
		}
	}
	return fmt.Sprintf("%x", h.Sum(nil))
}

// crashStore：有两个上下文、一条待识别的感知数据、一个授权、一个设备与一个流。
func crashStore(t *testing.T) *Store {
	t.Helper()
	s := openStore(t)
	registerPhone(t, s)
	mustWrite(t, s, capture(0, withText("第一行\n第二行"), withTitle("文档")))
	mustWrite(t, s, onStream(capture(100, withText("别的内容"), withApp("Notes", "com.apple.Notes")), 1))
	mustWrite(t, s, deferredCapture(200))
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	noError(t, s.SyncAssistantGrants(ctxBg, domain.DefaultAssistantAccess(), at(0)))
	noError(t, s.SetCursor(ctxBg, MemoryGenerationCursor, at(1000), at(1000)))
	return s
}

func TestCrashSafety_AFailureInsideAnyWriteTransactionLeavesTheDatabaseUnchanged(t *testing.T) {
	cases := []struct {
		name      string
		failpoint string
		operation func(s *Store) error
	}{
		{"write: after the capture row", "write.after-capture", func(s *Store) error {
			_, err := s.Write(ctxBg, onStream(capture(300, withText("新的内容\n又一行"), withTitle("新标题")), 2))
			return err
		}},
		{"write: after contexts, blocks, index and observations", "write.after-observations", func(s *Store) error {
			_, err := s.Write(ctxBg, onStream(capture(300, withText("新的内容\n又一行"), withTitle("新标题")), 2))
			return err
		}},
		{"write: late data recorded but the stream not yet acknowledged", "write.before-ack", func(s *Store) error {
			_, err := s.Write(ctxBg, onStream(capture(300, withText("晚到的内容")), 2))
			return err
		}},
		{"write: a duplicate whose acknowledgement fails", "write.before-ack", func(s *Store) error {
			_, err := s.Write(ctxBg, onStream(capture(0, withText("第一行\n第二行"), withTitle("文档")), 5))
			return err
		}},
		{"gap: watermark advanced but the gap not yet saved", "gap.after-ack", func(s *Store) error {
			_, err := s.DeclareGap(ctxBg, GapDeclaration{Stream: StreamRef{DeviceID: "phone", StreamID: "s1"}, FirstSeq: 2, LastSeq: 9, Reason: "capacity"}, at(5))
			return err
		}},
		{"deferred completion: text attached but the wait not yet ended", "deferred.after-fill", func(s *Store) error {
			_, err := s.CompleteDeferredRecognition(ctxBg, []DeferredTextWrite{deferredText("o-200.0", "补上的文字")}, StreamRef{}, at(5))
			return err
		}},
		{"block privacy: levels written but not yet propagated", "privacy.before-propagate", func(s *Store) error {
			_, err := s.SetBlockPrivacy(ctxBg, []int64{1, 2, 3}, l2, domain.BasisUser, noOpts)
			return err
		}},
		{"observation privacy: blocks changed but not the context", "privacy.observation-after-blocks", func(s *Store) error {
			return s.SetObservationPrivacy(ctxBg, "o-c-0.0", l3, domain.BasisUser, noOpts)
		}},
		{"cloud check: flagged applied but not cleared", "cloud-check.after-flagged", func(s *Store) error {
			_, err := s.ApplyCloudCheck(ctxBg, []int64{1}, []int64{2}, "rules-9")
			return err
		}},
		{"assistant grants: old scopes revoked but new ones not yet written", "assistant-grants.after-revoke", func(s *Store) error {
			return s.SyncAssistantGrants(ctxBg, domain.NewAssistantAccess(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("health"): domain.Sensitive}), at(5))
		}},
		{"erase: captures deleted but content not yet cleaned up", "erase.after-captures", func(s *Store) error {
			_, err := s.Erase(ctxBg, at(-1), at(150), at(1000))
			return err
		}},
		{"erase: everything done but not committed", "erase.before-commit", func(s *Store) error {
			_, err := s.Erase(ctxBg, at(-1), at(150), at(1000))
			return err
		}},
		{"index rebuild: rebuilt but not committed", "fts.before-commit", func(s *Store) error {
			return s.RebuildFullTextIndexes(ctxBg)
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s := crashStore(t)
			before := fingerprint(t, s)
			hitsBefore := len(search(t, s, owner, keywords("第二行")))
			reached := false
			s.failpoint = func(point string) error {
				if point == c.failpoint {
					reached = true
					return errInjected
				}
				return nil
			}
			err := c.operation(s)
			expectError(t, err, errInjected)
			if !reached {
				t.Fatalf("failpoint %s was never reached", c.failpoint)
			}
			if after := fingerprint(t, s); after != before {
				t.Fatal("the database changed although the transaction failed")
			}
			equal(t, "search still works", len(search(t, s, owner, keywords("第二行"))), hitsBefore)
			// 同一个操作在故障排除之后照常成功：失败没有留下挡路的半成品。
			s.failpoint = nil
			noError(t, c.operation(s))
			problems, err := s.IntegrityProblems(ctxBg)
			noError(t, err)
			if len(problems) != 0 {
				t.Fatalf("integrity problems: %v", problems)
			}
		})
	}
}

// 写入与同一个事务里的确认状态、待补做一起提交：成功之后三者都在。
func TestCrashSafety_WriteAcknowledgementAndLateRangeCommitTogether(t *testing.T) {
	s := crashStore(t)
	outcome := mustWrite(t, s, onStream(capture(300, withText("晚到的内容")), 2))
	equal(t, "late", outcome.Late, true)
	equal(t, "acked", outcome.AckedSeq, int64(2))
	equal(t, "pending rows", count(t, s, "SELECT COUNT(*) FROM pending_regeneration WHERE device_id = 'phone'"), 1)
	equal(t, "capture", count(t, s, "SELECT COUNT(*) FROM capture WHERE id = 'c-300.0'"), 1)
}

// 写操作的 ctx 已经取消：什么都不写。
func TestCrashSafety_ACancelledContextWritesNothing(t *testing.T) {
	s := crashStore(t)
	before := fingerprint(t, s)
	cancelled, cancel := context.WithCancel(ctxBg)
	cancel()
	if _, err := s.Write(cancelled, capture(900)); err == nil {
		t.Fatal("a write with a cancelled context succeeded")
	}
	equal(t, "unchanged", fingerprint(t, s), before)
}
