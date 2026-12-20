package store

import (
	"database/sql"
	"errors"
	"reflect"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 导入台账的只读接口。表里的行由 Swift 时代的导入写下；这里按同样的列直接插入合成的行。

func seedImportLedger(t *testing.T, s *Store) {
	t.Helper()
	err := s.write(ctxBg, func(tx *sql.Tx) error {
		statements := []struct {
			query string
			args  []any
		}{
			{"INSERT INTO import_file (path, fingerprint, source_sha256, complete, layout, issues, imported_at) VALUES (?, ?, ?, ?, ?, NULL, ?)",
				[]any{"work.md", "f1", "abc", 1, []byte(`{"parts":[]}`), 1.0}},
			{"INSERT INTO import_file (path, fingerprint, source_sha256, complete, layout, issues, imported_at) VALUES (?, ?, ?, ?, ?, NULL, ?)",
				[]any{"daily/2026-10-20.md", "f2", nil, 0, []byte(`{"parts":[{"missing":{}}]}`), 2.0}},
			{"INSERT INTO import_record (path, key, kind, target_id, adopted, detail) VALUES (?, ?, ?, ?, 0, ?)",
				[]any{"work.md", "n:2", "note", "n-00000002", nil}},
			{"INSERT INTO import_record (path, key, kind, target_id, adopted, detail) VALUES (?, ?, ?, ?, 0, ?)",
				[]any{"work.md", "m:1", "memory", "m-00000001", nil}},
			{"INSERT INTO import_record (path, key, kind, target_id, adopted, detail) VALUES (?, ?, ?, ?, 1, ?)",
				[]any{"daily/2026-10-20.md", "A", "activity", "11111111-1111-4111-8111-111111111111", "mlx:test"}},
			{"INSERT INTO import_record (path, key, kind, target_id, adopted, detail) VALUES (?, ?, ?, ?, 0, ?)",
				[]any{"daily/2026-10-20.md", "B", "activity", "22222222-2222-4222-8222-222222222222", nil}},
		}
		for _, statement := range statements {
			if _, err := tx.Exec(statement.query, statement.args...); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestImportLedger_ReadsWhatTheSwiftImporterWrote(t *testing.T) {
	s := openStore(t)
	seedImportLedger(t, s)

	files, err := s.ImportedFiles(ctxBg, owner)
	if err != nil {
		t.Fatal(err)
	}
	if len(files) != 2 || files[0].Path != "daily/2026-10-20.md" || files[1].Path != "work.md" {
		t.Fatalf("files are ordered by path: %+v", files)
	}
	if files[0].SourceSHA256 != nil || files[0].Complete || string(files[0].Layout) != `{"parts":[{"missing":{}}]}` {
		t.Errorf("daily file: %+v", files[0])
	}
	if files[1].SourceSHA256 == nil || *files[1].SourceSHA256 != "abc" || !files[1].Complete {
		t.Errorf("work file: %+v", files[1])
	}
	one, err := s.ImportedFile(ctxBg, owner, "work.md")
	if err != nil || one == nil || !reflect.DeepEqual(*one, files[1]) {
		t.Errorf("ImportedFile: %+v %v", one, err)
	}
	if missing, err := s.ImportedFile(ctxBg, owner, "goals.md"); err != nil || missing != nil {
		t.Errorf("a file that was never imported: %+v %v", missing, err)
	}

	records, err := s.ImportRecords(ctxBg, owner, "work.md")
	want := []ImportRecord{{Key: "m:1", Kind: "memory", TargetID: "m-00000001"}, {Key: "n:2", Kind: "note", TargetID: "n-00000002"}}
	if err != nil || !reflect.DeepEqual(records, want) {
		t.Errorf("records are ordered by key: %+v %v", records, err)
	}
	if none, err := s.ImportRecords(ctxBg, owner, "goals.md"); err != nil || len(none) != 0 {
		t.Errorf("no records: %+v %v", none, err)
	}

	providers, err := s.ImportedActivityProviders(ctxBg, owner)
	if err != nil || !reflect.DeepEqual(providers, map[string]string{"11111111-1111-4111-8111-111111111111": "mlx:test"}) {
		t.Errorf("providers: %+v %v", providers, err)
	}
}

func TestImportLedger_IsOwnerOnly(t *testing.T) {
	s := openStore(t)
	seedImportLedger(t, s)
	for _, principal := range []domain.Principal{cloud, local, domain.Assistant(), {}} {
		if _, err := s.ImportedFiles(ctxBg, principal); !errors.Is(err, domain.ErrAccessDenied) {
			t.Errorf("%s ImportedFiles: %v", principal.Identifier(), err)
		}
		if _, err := s.ImportedFile(ctxBg, principal, "work.md"); !errors.Is(err, domain.ErrAccessDenied) {
			t.Errorf("%s ImportedFile: %v", principal.Identifier(), err)
		}
		if _, err := s.ImportRecords(ctxBg, principal, "work.md"); !errors.Is(err, domain.ErrAccessDenied) {
			t.Errorf("%s ImportRecords: %v", principal.Identifier(), err)
		}
		if _, err := s.ImportedActivityProviders(ctxBg, principal); !errors.Is(err, domain.ErrAccessDenied) {
			t.Errorf("%s ImportedActivityProviders: %v", principal.Identifier(), err)
		}
	}
}
