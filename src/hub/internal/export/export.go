// Package export 把主数据库里的长期记忆、活动与笔记导出为 Markdown 与 JSON。数据库是真相，导出是单向的。
//
// 对应 Swift 的 AmaiMemoryMigration/MemoryExporter.swift、MemoryJSONExporter.swift，以及它们复用的 AmaiMemory 格式代码
// （SystemBlock、TimelineBlock、MemoryItems、MemorySchema、Consolidator 的区块定义）。导出的字节与 Swift 的输出逐字节一致：
// testdata/ 下有同一批数据库由 Swift 导出的黄金文件，差分测试逐文件比较。
//
// 目录结构：general.md、work.md、goals.md、social.md、health.md、finance.md、daily/yyyy-MM-dd.md。
//
//   - 只导出有效（active）的记忆；条目注释里带稳定标识 id:m-…，来源日期写在 src:。
//   - "变更记录"里只有导入时带进来的旧记录（原样写回）。
//   - 活动沿用 seg:<UUID>；空闲与隐私跳过的活动不写。
//   - 笔记按原文写回：导入来的笔记按迁移台账里的版式放回原来的位置；之后新增的笔记接在文件末尾。
//   - 以用户本人的身份读取：导出的是用户自己的文件，包含全部等级的内容。
//
// 三种用法：
//
//	Exporter.Run           渲染并写到 Hub 本机的目录，带冲突处理（不覆盖用户的修改）；
//	Exporter.Render        只渲染，返回文件集合与哈希——Node 经 RPC 取走后自己落盘，冲突检测在 Node 做；
//	Exporter.WriteJSON / RenderJSON   JSON 导出（amai-memory-export v1）。
//
// RunScheduled 是定时导出的一轮（循环本身由 jobs 包调度）。
//
// 日志只有数量与错误的类别，不含路径之外的任何内容。
package export

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/files"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// Options 是导出的参数。
type Options struct {
	// Language：记忆语言。为空时用默认语言（简体中文）。
	Language Language
	// Location："哪一天""几点几分"用的时区：Hub 设置的主时区。为 nil 时用进程的本地时区（与 Swift 单机行为相同）。
	Location *time.Location
	// Logger 为 nil 时用 slog.Default()。只记录数量与错误的类别。
	Logger *slog.Logger
}

// Exporter 把一个主数据库导出为 Markdown / JSON。可以并发使用；同一个目录的两次 Run 不应同时进行。
type Exporter struct {
	store    *store.Store
	language Language
	location *time.Location
	logger   *slog.Logger
}

// New 创建导出器。
func New(s *store.Store, options Options) *Exporter {
	e := &Exporter{store: s, language: options.Language, location: options.Location, logger: options.Logger}
	if e.language == "" {
		e.language = DefaultLanguage
	}
	if e.location == nil {
		e.location = time.Local
	}
	if e.logger == nil {
		e.logger = slog.Default()
	}
	return e
}

// ConflictReason 是一个文件没有被覆盖的原因。取值与 Swift 的 ExportReport.Conflict.Reason 相同。
type ConflictReason string

const (
	// ConflictModifiedExternally：文件在上一次导出之后被外部改过。
	ConflictModifiedExternally ConflictReason = "modifiedExternally"
	// ConflictNotCreatedByExport：目标位置已有一个不是由导出生成的文件。
	ConflictNotCreatedByExport ConflictReason = "notCreatedByExport"
	// ConflictUnreadable：目标位置的文件读不出来。
	ConflictUnreadable ConflictReason = "unreadable"
)

// Conflict 是一个没有覆盖的文件。
type Conflict struct {
	// Path：相对导出目录。
	Path   string
	Reason ConflictReason
	// Pending：这次本来要写入的内容放在这里（.conflicts/ 下的绝对路径），供界面向用户展示两个版本的差别；
	// 读不出目标文件时为空。
	Pending string
}

// Replacement 是一个用户同意替换的文件。
type Replacement struct {
	Path string
	// UserCopy：被替换掉的用户版本另存在这里（.conflicts/ 下的绝对路径），不会被之后的导出覆盖或删除。
	UserCopy string
}

// Report 是一次导出的结果。只有路径与数量。对应 ExportReport。
type Report struct {
	// Written：新写入或内容有更新的文件。
	Written []string
	// Unchanged：内容与目标文件已经一致。
	Unchanged []string
	// Conflicts：没有覆盖的文件：用户的版本原样留在原处。
	Conflicts []Conflict
	// Replaced：用户同意替换的文件。
	Replaced []Replacement
	// SuppressedBlocks：没能加上系统区块的文件：原文件里没有这个区块，而它的用户内容里有区块标记或没有合上的代码块，
	// 在后面加一个区块会让整个文件被读成另一个样子。这些文件里只有用户内容，数据库里对应的记忆或活动没有写进去。
	SuppressedBlocks []string
	Memories         int
	Activities       int
	Notes            int
	Duration         time.Duration
}

// RunOptions 是一次落盘导出的参数。
type RunOptions struct {
	// Replacing：用户已经同意替换的文件（相对路径，来自上一次报告的 Conflicts）。
	Replacing []string
	// ReplacingImportedSources：目标文件与导入时读到的那个文件逐字节相同时直接替换，不算冲突。
	// 从 Markdown 切换到主数据库时第一次向记忆目录导出要用它；默认关闭。
	ReplacingImportedSources bool
	// Target：这个导出目标在导出台账里的标识（export_file.root）。为空时用解析过符号链接的目录路径
	// （与 Swift 相同，接管来的数据库里已有的记录因此继续有效）。
	Target string
	// Now 为零值时用当前时间。
	Now time.Time
}

// UserCopyError 表示另存用户版本失败：没有替换原文件。对应 MemoryExporter.ExportError.userCopyFailed。
type UserCopyError struct{ Path string }

func (e *UserCopyError) Error() string {
	return fmt.Sprintf("export: could not save the user's copy of %s; the file was not replaced", e.Path)
}

// 文件系统操作经这几个变量进行，测试用它们注入故障。
var (
	writeTemporary = func(file *os.File, data []byte) error { _, err := file.Write(data); return err }
	renameFile     = files.Replace
)

// writeAtomically 把 data 写到 path：先写同目录下的临时文件，再改名。中途失败不会留下写了一半的文件，
// 已有的文件保持原样。对应 Data.write(to:options: .atomic)。
func writeAtomically(path string, data []byte) (err error) {
	temporary, err := os.CreateTemp(filepath.Dir(path), ".amai-export-*.tmp")
	if err != nil {
		return err
	}
	name := temporary.Name()
	defer func() {
		if err != nil {
			_ = os.Remove(name)
		}
	}()
	if err = writeTemporary(temporary, data); err != nil {
		_ = temporary.Close()
		return err
	}
	if err = temporary.Chmod(0o644); err != nil && runtime.GOOS != "windows" {
		_ = temporary.Close()
		return err
	}
	if err = temporary.Sync(); err != nil {
		_ = temporary.Close()
		return err
	}
	if err = temporary.Close(); err != nil {
		return err
	}
	return renameFile(name, path)
}

// TargetKey 是目录 root 在导出台账里的默认标识：解析过符号链接的绝对路径。
// 对应 URL.resolvingSymlinksInPath().path；macOS 上 Foundation 会把 /private/var、/private/tmp、/private/etc
// 开头的结果去掉 /private（实测），这里照做，接管来的数据库里按 Swift 的写法记下的行才对得上。
func TargetKey(root string) string {
	absolute, err := filepath.Abs(root)
	if err != nil {
		absolute = root
	}
	resolved, err := filepath.EvalSymlinks(absolute)
	if err != nil {
		resolved = filepath.Clean(absolute)
	}
	if runtime.GOOS == "darwin" {
		for _, prefix := range []string{"/private/var", "/private/tmp", "/private/etc"} {
			if resolved == prefix || strings.HasPrefix(resolved, prefix+"/") {
				if _, err := os.Stat(strings.TrimPrefix(resolved, "/private")); err == nil {
					return strings.TrimPrefix(resolved, "/private")
				}
			}
		}
	}
	return resolved
}

// Run 导出到 Hub 本机的目录 root。对应 MemoryExporter.run。
//
// 不覆盖用户的修改：写入前比对目标文件与上一次导出写下的内容（哈希在 export_file 表）。文件被外部改过、
// 或目标位置已有一个不是导出生成的文件时，不动它，把这次要写的内容放到 <root>/.conflicts/<相对路径>，并在报告里列出。
// 用户同意替换之后（RunOptions.Replacing），先把用户的版本另存到 .conflicts/<文件名>.user-<时间>.md
// （核对内容，永不覆盖），再写入导出的内容。没有变化的文件不重写。
func (e *Exporter) Run(ctx context.Context, root string, options RunOptions) (*Report, error) {
	started := time.Now()
	now := options.Now
	if now.IsZero() {
		now = started
	}
	if err := os.MkdirAll(root, 0o755); err != nil {
		return nil, err
	}
	target := options.Target
	if target == "" {
		target = TargetKey(root)
	}
	rendered, err := e.Render(ctx, target)
	if err != nil {
		return nil, err
	}
	report := &Report{
		SuppressedBlocks: rendered.SuppressedBlocks,
		Memories:         rendered.Memories, Activities: rendered.Activities, Notes: rendered.Notes,
	}
	replacing := map[string]bool{}
	for _, path := range options.Replacing {
		replacing[path] = true
	}
	owner := domain.Owner()
	conflicts := filepath.Join(root, ConflictsDirectory)

	for _, file := range rendered.Files {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		destination := filepath.Join(root, filepath.FromSlash(file.Path))
		pending := filepath.Join(conflicts, filepath.FromSlash(file.Path))
		recorded, err := e.store.ExportHash(ctx, owner, target, file.Path)
		if err != nil {
			return nil, err
		}
		write := func() error {
			if err := os.MkdirAll(filepath.Dir(destination), 0o755); err != nil {
				return err
			}
			if err := writeAtomically(destination, file.Data); err != nil {
				return err
			}
			if err := e.store.SetExportHash(ctx, target, file.Path, file.SHA256, now); err != nil {
				return err
			}
			// 之前为这个文件留下的待处理内容已经没有意义。
			_ = os.Remove(pending)
			report.Written = append(report.Written, file.Path)
			return nil
		}

		// FileManager.fileExists 跟随符号链接：指向不存在的目标的链接按"没有文件"处理。
		if _, err := os.Stat(destination); err != nil {
			if err := write(); err != nil {
				return nil, err
			}
			continue
		}
		current, err := os.ReadFile(destination)
		if err != nil {
			report.Conflicts = append(report.Conflicts, Conflict{Path: file.Path, Reason: ConflictUnreadable})
			continue
		}
		currentHash := sha256Hex(current)
		if currentHash == file.SHA256 {
			// 内容逐字节相同：没有什么可覆盖的，记下哈希即可。
			if recorded == nil || *recorded != file.SHA256 {
				if err := e.store.SetExportHash(ctx, target, file.Path, file.SHA256, now); err != nil {
					return nil, err
				}
			}
			report.Unchanged = append(report.Unchanged, file.Path)
			continue
		}
		replaceable := recorded != nil && *recorded == currentHash
		if !replaceable && options.ReplacingImportedSources {
			source, err := e.store.ImportedFile(ctx, owner, file.Path)
			if err != nil {
				return nil, err
			}
			if source != nil && source.Complete {
				replaceable = source.SourceSHA256 != nil && *source.SourceSHA256 == currentHash
			}
		}
		switch {
		case replaceable:
			if err := write(); err != nil {
				return nil, err
			}
		case replacing[file.Path]:
			userCopy, err := saveUserCopy(current, file.Path, conflicts, now)
			if err != nil {
				return nil, err
			}
			if err := write(); err != nil {
				return nil, err
			}
			report.Replaced = append(report.Replaced, Replacement{Path: file.Path, UserCopy: userCopy})
		default:
			if err := os.MkdirAll(filepath.Dir(pending), 0o755); err != nil {
				return nil, err
			}
			if err := writeAtomically(pending, file.Data); err != nil {
				return nil, err
			}
			reason := ConflictModifiedExternally
			if recorded == nil {
				reason = ConflictNotCreatedByExport
			}
			report.Conflicts = append(report.Conflicts, Conflict{Path: file.Path, Reason: reason, Pending: pending})
		}
	}
	if err := e.writeMarker(ctx, root, target); err != nil {
		return nil, err
	}
	report.Duration = time.Since(started)
	e.logger.Info("export finished",
		"written", len(report.Written), "unchanged", len(report.Unchanged),
		"conflicts", len(report.Conflicts), "replaced", len(report.Replaced))
	return report, nil
}

// saveUserCopy 把用户的版本另存到 .conflicts/，核对副本的内容。已有同名文件时另起名字，不覆盖。
// 对应 MemoryExporter.saveUserCopy。
func saveUserCopy(data []byte, path, conflicts string, now time.Time) (string, error) {
	stamp := now.UTC().Format("20060102-150405")
	stem := strings.TrimSuffix(path, ".md")
	name := stem + ".user-" + stamp + ".md"
	for attempt := 2; ; attempt++ {
		if _, err := os.Stat(filepath.Join(conflicts, filepath.FromSlash(name))); err != nil {
			break
		}
		name = fmt.Sprintf("%s.user-%s-%d.md", stem, stamp, attempt)
	}
	destination := filepath.Join(conflicts, filepath.FromSlash(name))
	if err := os.MkdirAll(filepath.Dir(destination), 0o755); err != nil {
		return "", &UserCopyError{Path: path}
	}
	file, err := os.OpenFile(destination, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return "", &UserCopyError{Path: path}
	}
	_, writeErr := file.Write(data)
	closeErr := file.Close()
	if writeErr != nil || closeErr != nil {
		return "", &UserCopyError{Path: path}
	}
	saved, err := os.ReadFile(destination)
	if err != nil || !bytes.Equal(saved, data) {
		return "", &UserCopyError{Path: path}
	}
	return destination, nil
}

// ScheduledReport 是定时导出一轮的报告。只有数量。
type ScheduledReport struct {
	Written    int
	Unchanged  int
	Conflicts  int
	Suppressed int
	Memories   int
	Activities int
	Notes      int
	Duration   time.Duration
}

// ScheduledInterval 是定时导出两轮之间的间隔（Amai/AppModel.swift 的导出循环：启动后立即一轮，之后每 600 秒）。
// 循环由 jobs 包调度，这里只给出间隔与"执行一轮"。
const ScheduledInterval = 600 * time.Second

// RunScheduled 执行定时导出的一轮：向 root 导出，冲突不提示用户，只进报告与日志（数量）。
// 记忆语言由调用方每轮现取，随导出器一起传入。失败时返回错误，数据库里的内容不受影响，下一轮再导。
// 对应 Amai/AppModel.swift 的 startMemoryExport 循环体。
func (e *Exporter) RunScheduled(ctx context.Context, root string) (ScheduledReport, error) {
	report, err := e.Run(ctx, root, RunOptions{})
	if err != nil {
		if !errors.Is(err, context.Canceled) {
			e.logger.Error("memory export failed", "error_type", fmt.Sprintf("%T", err))
		}
		return ScheduledReport{}, err
	}
	if len(report.Written) > 0 || len(report.Conflicts) > 0 {
		e.logger.Info("memory export", "written", len(report.Written), "conflicts", len(report.Conflicts))
	}
	return ScheduledReport{
		Written: len(report.Written), Unchanged: len(report.Unchanged), Conflicts: len(report.Conflicts),
		Suppressed: len(report.SuppressedBlocks), Memories: report.Memories, Activities: report.Activities,
		Notes: report.Notes, Duration: report.Duration,
	}, nil
}
