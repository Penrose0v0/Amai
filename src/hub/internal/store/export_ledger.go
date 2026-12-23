package store

import (
	"context"
	"database/sql"
	"errors"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 记忆迁移台账里**导出**需要的部分：export_file 表——导出器记下"上次往这个目标的这个路径写了什么"（内容的哈希），
// 下一次导出前用它判断目标文件有没有被外部改过（不覆盖用户的修改）。
// 对应 AmaiMemoryMigration/MemoryMigrationLedger.swift 的"导出的哈希"一节。
//
// 导出目标可以不止一个（ADR-0021）：表的主键是 (root, path)，root 就是"目标"这一维——Swift 时代它是本机的导出目录，
// 这里把它当作导出器自己选定的不透明的目标标识，不解释它的含义。所以不需要追加迁移。
// import_file / import_record 只保留表（随基线存在），这里不实现写入。
//
// 台账里没有内容：只有目标标识、相对路径与哈希。导出是用户本人的操作，读取只给用户本人（不变式 26）。

// ExportHash 返回上一次往 root 的 path 导出的内容哈希；没有导出过时为 nil。
func (s *Store) ExportHash(ctx context.Context, principal domain.Principal, root, path string) (*string, error) {
	if err := requireOwner(principal, "export_file"); err != nil {
		return nil, err
	}
	var out *string
	err := s.read(ctx, func(tx *sql.Tx) error {
		var hash string
		err := tx.QueryRow("SELECT sha256 FROM export_file WHERE root = ? AND path = ?", root, path).Scan(&hash)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		out = &hash
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// ExportedPaths 返回往 root 导出过的全部路径，按路径排序。
func (s *Store) ExportedPaths(ctx context.Context, principal domain.Principal, root string) ([]string, error) {
	if err := requireOwner(principal, "export_file"); err != nil {
		return nil, err
	}
	var out []string
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryStrings(tx, "SELECT path FROM export_file WHERE root = ? ORDER BY path", root)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// ExportedFiles 返回往 root 导出过的全部路径与最近一次写下的内容哈希。
func (s *Store) ExportedFiles(ctx context.Context, principal domain.Principal, root string) (map[string]string, error) {
	if err := requireOwner(principal, "export_file"); err != nil {
		return nil, err
	}
	out := map[string]string{}
	err := s.read(ctx, func(tx *sql.Tx) error {
		clear(out)
		rows, err := queryRows(tx, func(rows *sql.Rows) ([2]string, error) {
			var row [2]string
			err := rows.Scan(&row[0], &row[1])
			return row, err
		}, "SELECT path, sha256 FROM export_file WHERE root = ?", root)
		for _, row := range rows {
			out[row[0]] = row[1]
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// SetExportHash 记下这一次往 root 的 path 导出的内容哈希（已有的行被替换）。
func (s *Store) SetExportHash(ctx context.Context, root, path, sha256Hex string, now time.Time) error {
	return s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec(
			`INSERT INTO export_file (root, path, sha256, exported_at) VALUES (?, ?, ?, ?)
			 ON CONFLICT(root, path) DO UPDATE SET sha256 = excluded.sha256, exported_at = excluded.exported_at`,
			root, path, sha256Hex, toUnix(now))
		return err
	})
}
