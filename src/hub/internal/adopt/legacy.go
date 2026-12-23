package adopt

import (
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/export"
)

// legacyData 是 v0.2.x 留下的旧数据的数量。对应 Sources/AmaiUpgrade/InstallationState.swift 的 LegacyData.scan：
// 记忆目录里的 `.md` 文件（不含隐藏的，也不含 Amai 自己导出的，见 export.MarkerFileName），以及 `extracted/<日期>/segments.json` 的天数。
type legacyData struct {
	MemoryFiles   int
	ExtractedDays int
}

func (l legacyData) present() bool { return l.MemoryFiles > 0 || l.ExtractedDays > 0 }

// legacyData 扫描记忆目录与 Swift 根目录下的 extracted/。不知道在哪里的目录不扫（与 memoryDir 相同：不猜）。
func (r *run) legacyData() legacyData {
	var result legacyData
	if memory := r.memoryDir(); memory != "" {
		// 记忆目录本身可以是指到别处的符号链接。
		if resolved, err := filepath.EvalSymlinks(memory); err == nil {
			memory = resolved
		}
		exported := export.ReadMarker(memory)
		_ = filepath.WalkDir(memory, func(path string, entry fs.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			hidden := strings.HasPrefix(entry.Name(), ".") && path != memory
			if entry.IsDir() {
				if hidden {
					return filepath.SkipDir
				}
				return nil
			}
			if !hidden && entry.Type().IsRegular() && filepath.Ext(path) == ".md" && !exported.Contains(path) {
				result.MemoryFiles++
			}
			return nil
		})
	}
	if r.opts.SwiftRoot != "" {
		extracted := filepath.Join(r.opts.SwiftRoot, "extracted")
		days, _ := os.ReadDir(extracted)
		for _, day := range days {
			if strings.HasPrefix(day.Name(), ".") {
				continue
			}
			if _, err := os.Stat(filepath.Join(extracted, day.Name(), "segments.json")); err == nil {
				result.ExtractedDays++
			}
		}
	}
	return result
}
