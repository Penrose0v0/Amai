package store

import (
	"context"
	"database/sql"
	"errors"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 记忆迁移台账里**导入**留下的部分：import_file（每个导入过的文件的版式）与 import_record（文件里的条目、
// 用户内容、旧片段各对应数据库里的哪一行）。这两张表随基线存在，由 Swift 时代的导入写入；Host 不再导入，
// 这里只读——导出靠它把导入来的笔记放回原来的位置，并取回活动记录表里没有的 provider。
// 对应 AmaiMemoryMigration/MemoryMigrationLedger.swift 的 files() / file(_:) / records(path:) / activityDetails()。
//
// 台账里没有用户写下的内容：只有标识、哈希、系统骨架的字节（标题与空行）和小节名。导出是用户本人的操作，
// 读取只给用户本人（不变式 26）。

// ImportedFile 是 import_file 的一行里导出用得到的字段。
type ImportedFile struct {
	// Path：相对记忆目录。
	Path string
	// SourceSHA256：导入时读到的那个文件的哈希；没有 Markdown 文件（只有片段数据）时为 nil。
	SourceSHA256 *string
	// Complete：这个文件的导入是否完成。
	Complete bool
	// Layout：版式（Swift 的 MigrationFileLayout 的 JSON），原样返回，由导出解释。
	Layout []byte
}

// ImportRecord 是 import_record 的一行里导出用得到的字段。
type ImportRecord struct {
	Key string
	// Kind：memory | history | note | activity
	Kind     string
	TargetID string
}

func scanImportedFile(row rowScanner) (ImportedFile, error) {
	var f ImportedFile
	var source sql.NullString
	if err := row.Scan(&f.Path, &source, &f.Complete, &f.Layout); err != nil {
		return ImportedFile{}, err
	}
	f.SourceSHA256 = stringPointer(source)
	return f, nil
}

// ImportedFiles 返回全部导入过的文件，按路径排序。
func (s *Store) ImportedFiles(ctx context.Context, principal domain.Principal) ([]ImportedFile, error) {
	if err := requireOwner(principal, "import_file"); err != nil {
		return nil, err
	}
	var out []ImportedFile
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryRows(tx, func(rows *sql.Rows) (ImportedFile, error) { return scanImportedFile(rows) },
			"SELECT path, source_sha256, complete, layout FROM import_file ORDER BY path")
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// ImportedFile 返回一个导入过的文件；没有导入过时为 nil。
func (s *Store) ImportedFile(ctx context.Context, principal domain.Principal, path string) (*ImportedFile, error) {
	if err := requireOwner(principal, "import_file"); err != nil {
		return nil, err
	}
	var out *ImportedFile
	err := s.read(ctx, func(tx *sql.Tx) error {
		f, err := scanImportedFile(tx.QueryRow("SELECT path, source_sha256, complete, layout FROM import_file WHERE path = ?", path))
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		out = &f
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// ImportRecords 返回一个文件的全部对应关系，按键排序。
func (s *Store) ImportRecords(ctx context.Context, principal domain.Principal, path string) ([]ImportRecord, error) {
	if err := requireOwner(principal, "import_record"); err != nil {
		return nil, err
	}
	var out []ImportRecord
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryRows(tx, func(rows *sql.Rows) (ImportRecord, error) {
			var r ImportRecord
			err := rows.Scan(&r.Key, &r.Kind, &r.TargetID)
			return r, err
		}, "SELECT key, kind, target_id FROM import_record WHERE path = ? ORDER BY key", path)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// ImportedActivityProviders 返回全部导入的旧片段的 provider（活动记录表里没有这个字段），按活动的标识。
func (s *Store) ImportedActivityProviders(ctx context.Context, principal domain.Principal) (map[string]string, error) {
	if err := requireOwner(principal, "import_record"); err != nil {
		return nil, err
	}
	out := map[string]string{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query("SELECT target_id, detail FROM import_record WHERE kind = 'activity' AND detail IS NOT NULL")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id, detail string
			if err := rows.Scan(&id, &detail); err != nil {
				return err
			}
			out[id] = detail
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}
