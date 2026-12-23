package export

import (
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 导出目录里的标记文件：列出由导出写下的文件与它们的哈希。
//
// 主数据库被删掉（`brew uninstall --zap`）之后，导出留在记忆目录里，格式与 v0.2 的记忆文件相同。接管靠这个文件认出它们
// （internal/adopt 的 legacyData）：路径与内容都对得上的才算导出；别的 `.md`（v0.2 的记忆、用户改过的导出）照旧当作旧数据，
// 不会被忽略。内容取自导出台账（export_file），所以旧版本导出过的文件在升级后的第一轮导出之后也列在里面。

// MarkerFileName 是标记文件的名字（隐藏文件，不是记忆）。
const MarkerFileName = ".amai-export.json"

const (
	markerFormat     = "amai-export"
	maxMarkerBytes   = 16 << 20
	maxExportedBytes = 64 << 20
)

type marker struct {
	Format  string            `json:"format"`
	Version int               `json:"version"`
	Files   map[string]string `json:"files"`
}

// writeMarker 按台账重写标记文件；内容没有变化、或什么都没有导出过时不写。
func (e *Exporter) writeMarker(ctx context.Context, root, target string) error {
	files, err := e.store.ExportedFiles(ctx, domain.Owner(), target)
	if err != nil {
		return err
	}
	if len(files) == 0 {
		return nil
	}
	data, err := json.MarshalIndent(marker{Format: markerFormat, Version: 1, Files: files}, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	path := filepath.Join(root, MarkerFileName)
	if current, err := readRegular(path, maxMarkerBytes); err == nil && string(current) == string(data) {
		return nil
	}
	return writeAtomically(path, data)
}

// ExportedFiles 是一个目录的标记文件里的内容。零值（没有标记、读不出来、不认识的版本）不认任何文件。
type ExportedFiles struct {
	root   string
	hashes map[string]string
}

// ReadMarker 读取目录里的标记文件。
func ReadMarker(root string) ExportedFiles {
	data, err := readRegular(filepath.Join(root, MarkerFileName), maxMarkerBytes)
	if err != nil {
		return ExportedFiles{}
	}
	var m marker
	if json.Unmarshal(data, &m) != nil || m.Format != markerFormat || m.Version != 1 {
		return ExportedFiles{}
	}
	return ExportedFiles{root: root, hashes: m.Files}
}

// Contains 报告目录里的一个文件（绝对路径）是不是导出写下的、之后没有改过的。
func (f ExportedFiles) Contains(path string) bool {
	relative, err := filepath.Rel(f.root, path)
	if err != nil {
		return false
	}
	hash, ok := f.hashes[filepath.ToSlash(relative)]
	if !ok {
		return false
	}
	data, err := readRegular(path, maxExportedBytes)
	return err == nil && sha256Hex(data) == hash
}

func readRegular(path string, limit int64) ([]byte, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() > limit {
		return nil, &fs.PathError{Op: "read", Path: path, Err: errors.New("not a regular file of an acceptable size")}
	}
	return os.ReadFile(path)
}
