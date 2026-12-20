package adopt

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// FileEntry 是备份清单里的一个文件：相对备份目录的路径、SHA-256 与字节数。
type FileEntry struct {
	Path   string `json:"path"`
	SHA256 string `json:"sha256"`
	Size   int64  `json:"size"`
}

// hashFile 计算一个文件的 SHA-256 与大小。
func hashFile(path string) (string, int64, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", 0, err
	}
	defer file.Close()
	h := sha256.New()
	n, err := io.Copy(h, file)
	if err != nil {
		return "", 0, err
	}
	return hex.EncodeToString(h.Sum(nil)), n, nil
}

// copyFile 复制一个文件：先在同一个文件系统上尝试写时复制（APFS 的 clonefile，几乎不占空间、瞬间完成），
// 不支持时逐字节复制。目标已存在时报错。复制完成后同步到磁盘。
func copyFile(src, dst string, mode os.FileMode) error {
	if _, err := os.Lstat(dst); err == nil {
		return fmt.Errorf("adopt: %s already exists", dst)
	}
	if cloneFile(src, dst) == nil {
		return nil
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		_ = out.Close()
		_ = os.Remove(dst)
		return err
	}
	if err := out.Sync(); err != nil {
		_ = out.Close()
		_ = os.Remove(dst)
		return err
	}
	return out.Close()
}

// copyTree 把 src 目录下的普通文件复制到 dst（保持相对路径），返回清单（路径相对 rel 的前缀）。
// 符号链接与其他特殊文件跳过（数据目录与记忆目录里不应该有；不跟随链接，避免复制到目录之外的东西）。
// src 不存在时返回空清单。
func copyTree(src, dst, rel string) ([]FileEntry, error) {
	var entries []FileEntry
	if _, err := os.Stat(src); errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	err := filepath.WalkDir(src, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		relative, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		target := filepath.Join(dst, relative)
		switch {
		case d.IsDir():
			return os.MkdirAll(target, 0o700)
		case d.Type().IsRegular():
			if err := copyFile(path, target, 0o600); err != nil {
				return err
			}
			sum, size, err := hashFile(target)
			if err != nil {
				return err
			}
			entries = append(entries, FileEntry{Path: filepath.ToSlash(filepath.Join(rel, relative)), SHA256: sum, Size: size})
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Path < entries[j].Path })
	return entries, nil
}

// treeSize 是一个目录下普通文件的总字节数（不存在时为 0）。
func treeSize(root string) (int64, error) {
	var total int64
	if _, err := os.Stat(root); errors.Is(err, os.ErrNotExist) {
		return 0, nil
	}
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.Type().IsRegular() {
			info, err := d.Info()
			if err != nil {
				return err
			}
			total += info.Size()
		}
		return nil
	})
	return total, err
}

// verifyEntry 校验备份里的一个文件存在且哈希相符。
func verifyEntry(root string, entry FileEntry) error {
	if !validEntryPath(entry.Path) {
		return fmt.Errorf("adopt: the backup lists an invalid path")
	}
	sum, size, err := hashFile(filepath.Join(root, filepath.FromSlash(entry.Path)))
	if err != nil {
		return fmt.Errorf("adopt: backup file %s: %w", entry.Path, err)
	}
	if sum != entry.SHA256 || size != entry.Size {
		return fmt.Errorf("adopt: backup file %s does not match the manifest", entry.Path)
	}
	return nil
}

// validEntryPath：清单里的路径必须是备份目录之内的相对路径。
func validEntryPath(path string) bool {
	if path == "" || filepath.IsAbs(path) || strings.Contains(path, "\\") {
		return false
	}
	clean := filepath.ToSlash(filepath.Clean(filepath.FromSlash(path)))
	return clean == path && clean != ".." && !strings.HasPrefix(clean, "../")
}

// topLevelEntries 列出目录顶层的条目名（排序）。
func topLevelEntries(dir string) ([]string, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		names = append(names, e.Name())
	}
	sort.Strings(names)
	return names, nil
}
