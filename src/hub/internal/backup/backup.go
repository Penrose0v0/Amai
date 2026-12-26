// Package backup 是 Hub 的备份与恢复（docs/host-client-architecture.md §11.4）。
//
// 一份备份是一个目录，三样东西相互一致：
//
//	amai.sqlite        主数据库的快照（VACUUM INTO：一个事务一致的视图）
//	assistant.sqlite   0.5.0 及之前内置助手的对话记录的快照（不可重建，所以一起备份）
//	blobs/<路径>       快照引用的图像文件：快照生成**之后**放进来，期间暂停处理待删清单
//	manifest.json      清单：快照与每个图像文件的哈希、备份时刻的墓碑编号、各发件流的确认水位
//
// 图像怎么放进来（placeImage）：先 clone（APFS 的 clonefile，写时复制），不支持时（非 APFS）硬链接，跨卷时逐字节复制。
// clone 与硬链接都不占额外空间，几秒钟完成（逐个复制在 7 万张、5.3 GB 的规模上要 7 分多钟、每份 6.4 GB）。
// 硬链接安全的前提：图像文件按内容落盘后从不原地修改（写入是"临时文件 → 同步 → 改名"，删除是 unlink），
// 数据目录里的文件被删除时备份里的链接仍保有内容——这正是备份要的，内容随备份按保留期限轮换才消失（B7）。
// 与硬链接相比 clone 是独立的文件（权限与扩展属性不共享，原地修改也不会波及备份），所以优先。
// 同一个卷上的 clone 与硬链接防的是误删与逻辑损坏，不防磁盘损坏；要防后者，把备份目录放到另一个卷上（那时逐个复制）。
//
// 不在备份里的：凭据（Hub 的私钥、本地令牌、API Key 在系统凭据存储里）、墓碑日志（恢复时用**当前的**日志，
// 不随备份回退）、可重建的索引（全文索引在恢复后重建，检索索引与向量删掉后按需重建）。
//
// 恢复（Restore）要求 Hub 已停止，由调用方保证（app 包加数据目录的锁）。步骤见 restore.go。
//
// 日志只有数量、字节数、耗时与错误的类型，不含任何内容。
package backup

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

const (
	// FormatVersion 是清单的格式版本。
	FormatVersion = 1
	// ManifestFileName 是备份目录里清单的文件名。
	ManifestFileName = "manifest.json"
	// DatabaseFileName、ChatFileName 是备份目录里两个快照的文件名。
	DatabaseFileName = store.DatabaseFileName
	ChatFileName     = "assistant.sqlite"
	// ImagesDirectory 是备份目录里图像的目录名（与数据目录里相同）。
	ImagesDirectory = blob.DirectoryName
	// namePrefix 是备份目录名的前缀；partialPrefix 是生成中的目录名前缀（被打断留下的在 Hub 启动与下一次备份时清掉）。
	namePrefix    = "amai-backup-"
	partialPrefix = ".partial-"
	nameLayout    = "20060102T150405.000000000Z"
)

// FileEntry 是清单里的一个文件：相对备份目录的路径、SHA-256 与字节数。
type FileEntry struct {
	Path   string `json:"path"`
	SHA256 string `json:"sha256"`
	Bytes  int64  `json:"bytes"`
}

// Manifest 是一份备份的清单。只有路径、哈希、序号与时间，没有内容。
type Manifest struct {
	Format      int       `json:"format"`
	CreatedAt   time.Time `json:"created_at"`
	HostVersion string    `json:"host_version"`
	Database    FileEntry `json:"database"`
	// Chat：对话记录的快照；Hub 没有对话记录时为 nil。
	Chat   *FileEntry  `json:"chat,omitempty"`
	Images []FileEntry `json:"images"`
	// MissingImages：快照引用、但复制时已经不在磁盘上的图像文件数（记录还在、文件丢了）。恢复后由清扫把它们置为已过期。
	MissingImages int `json:"missing_images"`
	// TombstoneSeq：快照里最大的墓碑编号。之后的墓碑在恢复时从当前的墓碑日志重放。
	TombstoneSeq int64 `json:"tombstone_seq"`
	// Streams：快照里各发件流的确认水位。
	Streams []store.StreamWatermark `json:"streams"`
	// LatestCaptureTime：快照里最晚的一次感知；没有感知数据时为 nil。
	LatestCaptureTime *time.Time `json:"latest_capture_time,omitempty"`
}

// ErrCorrupt：备份不完整或被改动过（清单读不出来、文件缺失、哈希不符）。这样的备份不会被用于恢复。
var ErrCorrupt = errors.New("backup: the backup is incomplete or corrupt")

// Options 配置一次备份。
type Options struct {
	// Dir 是存放备份的目录。必需。不应在数据目录里面。
	Dir string
	// Keep：保留最近几份；为 0 时不清理旧的。
	Keep int
	// HostVersion 写进清单。
	HostVersion string
	// Now 为 nil 时用 time.Now。
	Now    func() time.Time
	Logger *slog.Logger
	// AfterSnapshot 只供测试：两个快照都生成之后、复制图像之前调用（验证"备份过程中发生删除"）。
	AfterSnapshot func()
}

// Result 是一次备份的结果。
type Result struct {
	// Path 是这份备份的目录。
	Path     string
	Manifest Manifest
	// Pruned：按保留份数删掉的旧备份。
	Pruned   []string
	Duration time.Duration
	// Placement：图像文件各用哪种方式放进备份（clone、硬链接、复制）的个数。
	Placement Placement
}

// Placement 是图像文件放进备份的方式的计数。
type Placement struct {
	Cloned int `json:"cloned"`
	Linked int `json:"linked"`
	Copied int `json:"copied"`
}

// Create 生成一份备份。chat 可以为 nil（没有对话记录）。
//
// 顺序（与 store/blob_backup.go 的约定一致）：暂停处理待删清单 → 主数据库快照 → 对话记录快照 → 列出快照引用的图像 →
// 复制并计算哈希 → 恢复待删清单的处理 → 读快照里的墓碑编号与水位 → 写清单 → 改名为正式的备份目录 → 清理旧备份。
// 任何一步失败都删掉生成到一半的目录，不留下一份看起来完整的残缺备份。
func Create(ctx context.Context, st *store.Store, chat *store.ChatSessions, opts Options) (Result, error) {
	var result Result
	if opts.Dir == "" {
		return result, errors.New("backup: no backup directory is configured")
	}
	now := time.Now
	if opts.Now != nil {
		now = opts.Now
	}
	log := opts.Logger
	if log == nil {
		log = slog.Default()
	}
	started := time.Now()
	if err := os.MkdirAll(opts.Dir, 0o700); err != nil {
		return result, fmt.Errorf("backup: directory: %w", err)
	}
	RemoveStalePartials(opts.Dir)
	created := now().UTC()
	name := namePrefix + created.Format(nameLayout)
	final := filepath.Join(opts.Dir, name)
	if _, err := os.Lstat(final); err == nil {
		return result, fmt.Errorf("backup: %s already exists", name)
	}
	partial := filepath.Join(opts.Dir, partialPrefix+name)
	if err := os.Mkdir(partial, 0o700); err != nil {
		return result, fmt.Errorf("backup: directory: %w", err)
	}
	done := false
	defer func() {
		if !done {
			_ = os.RemoveAll(partial)
		}
	}()

	manifest := Manifest{Format: FormatVersion, CreatedAt: created, HostVersion: opts.HostVersion, Images: []FileEntry{}}
	// 1. 暂停处理待删清单：必须在生成快照之前。
	pause := st.PauseImageFileRemoval()
	resumed := false
	resume := func() {
		if resumed {
			return
		}
		resumed = true
		if failed, err := pause.Resume(context.WithoutCancel(ctx)); err != nil || failed > 0 {
			log.Warn("backup: some trashed image files could not be removed after the backup", "files", failed,
				"error_type", errorType(err))
		}
	}
	defer resume()

	snapshot := filepath.Join(partial, DatabaseFileName)
	if err := st.Backup(ctx, snapshot); err != nil {
		return result, err
	}
	if chat != nil {
		if err := chat.Backup(ctx, filepath.Join(partial, ChatFileName)); err != nil {
			return result, err
		}
	}
	if opts.AfterSnapshot != nil {
		opts.AfterSnapshot()
	}
	files, err := st.SnapshotImageFiles(ctx, snapshot)
	if err != nil {
		return result, err
	}
	imageRoot := st.ImageDirectory()
	var placement Placement
	for _, f := range files {
		if err := ctx.Err(); err != nil {
			return result, err
		}
		target := filepath.Join(partial, ImagesDirectory, filepath.FromSlash(f.Path))
		sum, n, how, err := placeImage(filepath.Join(imageRoot, filepath.FromSlash(f.Path)), target)
		if errors.Is(err, os.ErrNotExist) {
			manifest.MissingImages++
			continue
		}
		if err != nil {
			return result, err
		}
		switch how {
		case placedByClone:
			placement.Cloned++
		case placedByLink:
			placement.Linked++
		default:
			placement.Copied++
		}
		manifest.Images = append(manifest.Images, FileEntry{Path: ImagesDirectory + "/" + f.Path, SHA256: sum, Bytes: n})
	}
	// 2. 复制完成：恢复待删清单的处理（暂停期间被删的图像文件在这里删掉）。
	resume()

	summary, err := store.InspectDatabase(ctx, snapshot, true)
	if err != nil {
		return result, err
	}
	manifest.TombstoneSeq, manifest.Streams, manifest.LatestCaptureTime = summary.LatestTombstoneSeq, summary.Streams, summary.LatestCaptureTime
	if manifest.Streams == nil {
		manifest.Streams = []store.StreamWatermark{}
	}
	if manifest.Database, err = describe(partial, DatabaseFileName); err != nil {
		return result, err
	}
	if chat != nil {
		entry, err := describe(partial, ChatFileName)
		if err != nil {
			return result, err
		}
		manifest.Chat = &entry
	}
	if err := writeManifest(partial, manifest); err != nil {
		return result, err
	}
	if err := syncTree(partial); err != nil {
		return result, err
	}
	if err := os.Rename(partial, final); err != nil {
		return result, fmt.Errorf("backup: %w", err)
	}
	done = true
	_ = syncDir(opts.Dir)
	result = Result{Path: final, Manifest: manifest, Duration: time.Since(started), Placement: placement}
	if opts.Keep > 0 {
		result.Pruned, err = Prune(opts.Dir, opts.Keep, "")
		if err != nil {
			log.Warn("backup: pruning old backups failed", "error_type", errorType(err))
		}
	}
	var bytes int64
	for _, image := range manifest.Images {
		bytes += image.Bytes
	}
	log.Info("backup created", "images", len(manifest.Images), "image_bytes", bytes, "database_bytes", manifest.Database.Bytes,
		"missing_images", manifest.MissingImages, "cloned", placement.Cloned, "linked", placement.Linked, "copied", placement.Copied,
		"pruned", len(result.Pruned), "duration_ms", result.Duration.Milliseconds())
	return result, nil
}

// Info 是一份备份的概况。
type Info struct {
	Path     string   `json:"path"`
	Manifest Manifest `json:"manifest"`
}

// List 列出目录里的备份（清单读得出来的），新的在前。不校验哈希（Verify 才校验）。
func List(dir string) ([]Info, error) {
	entries, err := os.ReadDir(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []Info
	for _, entry := range entries {
		if !entry.IsDir() || !strings.HasPrefix(entry.Name(), namePrefix) {
			continue
		}
		path := filepath.Join(dir, entry.Name())
		manifest, err := readManifest(path)
		if err != nil {
			continue
		}
		out = append(out, Info{Path: path, Manifest: manifest})
	}
	slices.SortFunc(out, func(a, b Info) int { return b.Manifest.CreatedAt.Compare(a.Manifest.CreatedAt) })
	return out, nil
}

// Prune 只保留最近的 keep 份备份（新的在前数），删除其余的；except 不为空时那一份总是保留，并算在 keep 里。
// 返回删掉的目录。keep 为 0、except 不为空表示只保留 except（"删除后立即重新快照并清除更早的备份"用）。
func Prune(dir string, keep int, except string) ([]string, error) {
	backups, err := List(dir)
	if err != nil {
		return nil, err
	}
	var removed []string
	var errs []error
	kept := 0
	if except != "" {
		// except 算在保留的份数里。
		kept = 1
	}
	for _, b := range backups {
		if except != "" && filepath.Clean(b.Path) == filepath.Clean(except) {
			continue
		}
		if kept < keep {
			kept++
			continue
		}
		if err := os.RemoveAll(b.Path); err != nil {
			errs = append(errs, err)
			continue
		}
		removed = append(removed, b.Path)
	}
	return removed, errors.Join(errs...)
}

// Verify 完整地校验一份备份：清单、每个文件的存在与哈希。通过时返回清单，否则返回包着 ErrCorrupt 的错误。
func Verify(path string) (Manifest, error) {
	manifest, err := readManifest(path)
	if err != nil {
		return Manifest{}, err
	}
	entries := append([]FileEntry{manifest.Database}, manifest.Images...)
	if manifest.Chat != nil {
		entries = append(entries, *manifest.Chat)
	}
	for _, entry := range entries {
		if err := verifyEntry(path, entry); err != nil {
			return Manifest{}, err
		}
	}
	return manifest, nil
}

func verifyEntry(root string, entry FileEntry) error {
	if !validEntryPath(entry.Path) {
		return fmt.Errorf("%w: a path in the manifest is not valid", ErrCorrupt)
	}
	sum, n, err := hashFile(filepath.Join(root, filepath.FromSlash(entry.Path)))
	if err != nil {
		return fmt.Errorf("%w: a file listed in the manifest cannot be read", ErrCorrupt)
	}
	if sum != entry.SHA256 || n != entry.Bytes {
		return fmt.Errorf("%w: a file does not match its hash", ErrCorrupt)
	}
	return nil
}

// validEntryPath：清单里的路径只能是两个快照，或 blobs/ 下符合图像命名格式的文件（不让清单把文件写到别处去）。
func validEntryPath(path string) bool {
	switch path {
	case DatabaseFileName, ChatFileName:
		return true
	}
	rel, ok := strings.CutPrefix(path, ImagesDirectory+"/")
	return ok && blob.IsValidRelativePath(rel)
}

func readManifest(path string) (Manifest, error) {
	var manifest Manifest
	data, err := os.ReadFile(filepath.Join(path, ManifestFileName))
	if err != nil {
		return manifest, fmt.Errorf("%w: the manifest cannot be read", ErrCorrupt)
	}
	if err := json.Unmarshal(data, &manifest); err != nil {
		return manifest, fmt.Errorf("%w: the manifest is not valid JSON", ErrCorrupt)
	}
	if manifest.Format != FormatVersion || manifest.Database.Path != DatabaseFileName || manifest.CreatedAt.IsZero() {
		return manifest, fmt.Errorf("%w: the manifest is not a supported backup manifest", ErrCorrupt)
	}
	return manifest, nil
}

func writeManifest(dir string, manifest Manifest) error {
	data, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return err
	}
	path := filepath.Join(dir, ManifestFileName)
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if _, err := file.Write(append(data, '\n')); err != nil {
		_ = file.Close()
		return err
	}
	if err := file.Sync(); err != nil {
		_ = file.Close()
		return err
	}
	return file.Close()
}

func describe(root, name string) (FileEntry, error) {
	sum, n, err := hashFile(filepath.Join(root, name))
	if err != nil {
		return FileEntry{}, err
	}
	return FileEntry{Path: name, SHA256: sum, Bytes: n}, nil
}

func hashFile(path string) (string, int64, error) {
	file, err := os.Open(path)
	if err != nil {
		return "", 0, err
	}
	defer file.Close()
	hasher := sha256.New()
	n, err := io.Copy(hasher, file)
	if err != nil {
		return "", 0, err
	}
	return hex.EncodeToString(hasher.Sum(nil)), n, nil
}

type placedBy int

// cloneImage、linkImage 是 placeImage 用的 clone 与硬链接；测试换掉它们来走后面的分支。
var (
	cloneImage = cloneFile
	linkImage  = os.Link
)

const (
	placedByCopy placedBy = iota
	placedByClone
	placedByLink
)

// placeImage 把一个图像文件放进备份（做法与取舍见包注释）：clone → 硬链接 → 逐字节复制。返回内容的 SHA-256 与字节数
// （clone 与硬链接之后从备份里的文件读出来算：清单记的是备份里实际有的内容）。源文件不存在时返回 os.ErrNotExist。
func placeImage(src, dst string) (string, int64, placedBy, error) {
	if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
		return "", 0, placedByCopy, err
	}
	how := placedByCopy
	switch {
	case cloneImage(src, dst) == nil:
		how = placedByClone
	case linkImage(src, dst) == nil:
		how = placedByLink
	default:
		sum, n, err := copyFile(src, dst)
		return sum, n, placedByCopy, err
	}
	sum, n, err := hashFile(dst)
	if err != nil {
		_ = os.Remove(dst)
		return "", 0, how, err
	}
	return sum, n, how, nil
}

// copyFile 复制一个文件（权限 0600）并落盘，返回内容的 SHA-256 与字节数。目标已存在时失败。
func copyFile(src, dst string) (string, int64, error) {
	in, err := os.Open(src)
	if err != nil {
		return "", 0, err
	}
	defer in.Close()
	if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
		return "", 0, err
	}
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return "", 0, err
	}
	hasher := sha256.New()
	n, err := io.Copy(io.MultiWriter(out, hasher), in)
	if err == nil {
		err = out.Sync()
	}
	if closeErr := out.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		_ = os.Remove(dst)
		return "", 0, err
	}
	return hex.EncodeToString(hasher.Sum(nil)), n, nil
}

// syncTree 让目录树里的每个目录项落盘（文件本身在写入时已经同步）。
func syncTree(root string) error {
	return filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return syncDir(path)
		}
		return nil
	})
}

func syncDir(path string) error {
	dir, err := os.Open(path)
	if err != nil {
		return err
	}
	defer dir.Close()
	if err := dir.Sync(); err != nil && runtime.GOOS != "windows" {
		// Windows 不支持对目录调用 Sync；那里的改名本身是持久的。
		return err
	}
	return nil
}

// RemoveStalePartials 删掉之前被打断（进程被杀、断电）留下的、生成到一半的备份目录，返回删掉的个数。
// 每次备份开始时调用，Hub 启动时也调用（不等下一次备份）。调用方保证这个备份目录此刻没有备份正在生成。
func RemoveStalePartials(dir string) int {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0
	}
	removed := 0
	for _, entry := range entries {
		if entry.IsDir() && strings.HasPrefix(entry.Name(), partialPrefix) {
			if os.RemoveAll(filepath.Join(dir, entry.Name())) == nil {
				removed++
			}
		}
	}
	return removed
}

func errorType(err error) string {
	if err == nil {
		return ""
	}
	for u := errors.Unwrap(err); u != nil; u = errors.Unwrap(err) {
		err = u
	}
	return fmt.Sprintf("%T", err)
}
