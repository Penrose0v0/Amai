// Package blob 是 Hub 的图像文件一侧：图像文件目录（路径规则、安全的读写删、清扫所需的枚举），
// 以及读取时的解码、按矩形涂黑、缩小与输出编码。
//
// 这个包不认识数据库、访问主体与隐私等级：遮哪里由 internal/store 按内容块的等级算出，这里只负责把给定的矩形涂黑。
// 对应 Sources/AmaiStore 的 BlobDirectory.swift、ImageCodec.swift、ImageMasking.swift（遮挡的像素操作部分）。
package blob

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/files"
)

// 图像目录的布局：
//
//	<store>/blobs/<yyyy-MM-dd>/b-<32 位十六进制>.<扩展名>      已入库的图像（数据库的 blob.path 记的就是这段相对路径）
//	<store>/blobs/incoming/u-<64 位十六进制>.<扩展名>          已上传、还没有被任何批次引用的图像（文件名是文件字节的 SHA-256）
//
// 这里的每个操作都只接受符合上述格式的相对路径，并且只在这两层目录里动手：不递归，不跟随符号链接，
// 不碰名字不是自己格式的任何东西。数据库里记的路径也要先过这道检查才会被用来读或删文件——
// 一行写坏了的记录不能变成"删掉别处的文件"（不变式 33）。对应 BlobDirectory.swift。
const (
	// DirectoryName 是图像目录在数据库目录下的名字。
	DirectoryName = "blobs"
	// StagingName 是暂存目录的名字（Swift 里没有：图像在 Hub 上先于引用它的批次到达）。
	StagingName = "incoming"

	filePrefix      = "b-"
	stagedPrefix    = "u-"
	temporarySuffix = ".tmp"
	// MaxFileBytes 是读取一个图像文件时接受的最大字节数。超过它的文件不读进内存。
	MaxFileBytes = 64 << 20
)

// Directory 是一个数据库目录下的图像目录。零值不可用，用 NewDirectory。并发安全。
type Directory struct {
	root string
	// names：新建、改名与删除一个接一个地进行（写内容与落盘不在锁里）。Windows 上改名与删除都是先按名字打开文件、
	// 再对打开的那个文件动手：两个操作同时认准同一个名字时，后一个会作用在已经改了名的文件上——刚转正的图被另一次转正搬走，
	// 或被清理删掉，留下一条没有文件的记录。POSIX 上没有这个问题，但锁只占微秒级，不为它分两套做法。
	names sync.Mutex
}

// NewDirectory 返回 storeDirectory 下的图像目录。不创建任何东西：目录在第一次写入时建。
func NewDirectory(storeDirectory string) *Directory {
	return &Directory{root: filepath.Join(storeDirectory, DirectoryName)}
}

// Root 返回图像目录的绝对或相对路径（取决于构造时给的路径）。备份复制文件时用。
func (d *Directory) Root() string { return d.root }

// MARK: 路径

// DayName 给出一个时刻的存放日期。取 UTC：同一条感知数据在任何时区的机器上落在同一个目录。
// 目录名只用来分散文件，不参与任何查询。
func DayName(t time.Time) string { return t.UTC().Format("2006-01-02") }

// IsDayName 报告名字是不是 yyyy-MM-dd 的样子（只看形状，不校验日期是否存在，与 Swift 相同）。
func IsDayName(name string) bool {
	if len(name) != 10 {
		return false
	}
	for i := 0; i < len(name); i++ {
		if i == 4 || i == 7 {
			if name[i] != '-' {
				return false
			}
		} else if name[i] < '0' || name[i] > '9' {
			return false
		}
	}
	return true
}

func isLowerHex(s string, n int) bool {
	if len(s) != n {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// splitName 把 "<prefix><hex>.<ext>" 拆开；形状不对时 ok 为 false。
func splitName(name, prefix string, hexLength int) (ok bool) {
	rest, found := strings.CutPrefix(name, prefix)
	if !found {
		return false
	}
	stem, ext, found := strings.Cut(rest, ".")
	if !found || !isLowerHex(stem, hexLength) {
		return false
	}
	_, known := formatForExtension(ext)
	return known
}

// IsFileName：b- + 32 位小写十六进制 + . + 已知的扩展名。
func IsFileName(name string) bool { return splitName(name, filePrefix, 32) }

// IsTemporaryFileName：一个图像文件名加上 .tmp。
func IsTemporaryFileName(name string) bool {
	base, found := strings.CutSuffix(name, temporarySuffix)
	return found && IsFileName(base)
}

// IsStagedFileName：u- + 64 位小写十六进制（文件字节的 SHA-256）+ . + 已知的扩展名。
func IsStagedFileName(name string) bool { return splitName(name, stagedPrefix, 64) }

// isStagedTemporaryName：暂存文件名 + . + 16 位十六进制 + .tmp。
// 中间的随机段让同一张图的并发上传各写各的临时文件；崩溃留下的临时文件也不会挡住之后的上传。
func isStagedTemporaryName(name string) bool {
	base, found := strings.CutSuffix(name, temporarySuffix)
	if !found {
		return false
	}
	dot := strings.LastIndexByte(base, '.')
	return dot > 0 && isLowerHex(base[dot+1:], 16) && IsStagedFileName(base[:dot])
}

// IsValidRelativePath 报告 path 是不是一个已入库图像的相对路径：<日期>/<文件名>，恰好两段。
func IsValidRelativePath(path string) bool {
	day, name, found := strings.Cut(path, "/")
	return found && IsDayName(day) && IsFileName(name)
}

// NewRelativePath 给出一个新文件的相对路径。文件名是随机的：不含内容哈希，被删除的图像不会在文件名里留下指纹。
func NewRelativePath(day string, format Format) string {
	return day + "/" + filePrefix + randomHex(16) + "." + format.Extension()
}

func randomHex(bytes int) string {
	buf := make([]byte, bytes)
	// crypto/rand.Read 不返回错误（读不到随机数时进程终止）。
	_, _ = rand.Read(buf)
	return hex.EncodeToString(buf)
}

// DayOf 返回相对路径所在的日期目录名。
func DayOf(relativePath string) (string, bool) {
	if !IsValidRelativePath(relativePath) {
		return "", false
	}
	return relativePath[:10], true
}

// StagedPath 给出一张已上传图像的暂存路径（相对图像目录）；哈希或格式不合格时 ok 为 false。
func StagedPath(sha256Hex string, format Format) (string, bool) {
	if !isLowerHex(sha256Hex, 64) || !format.Valid() {
		return "", false
	}
	return StagingName + "/" + stagedPrefix + sha256Hex + "." + format.Extension(), true
}

func isStagedPath(path string) bool {
	dir, name, found := strings.Cut(path, "/")
	return found && dir == StagingName && IsStagedFileName(name)
}

// absolute 只给符合格式的相对路径（已入库的或暂存的）算出磁盘上的位置。
func (d *Directory) absolute(relativePath string) (string, bool) {
	if !IsValidRelativePath(relativePath) && !isStagedPath(relativePath) {
		return "", false
	}
	return d.root + string(filepath.Separator) + filepath.FromSlash(relativePath), true
}

// MARK: 错误

// IOError 是文件操作的失败。只有操作名与底层的系统错误（errno），**没有路径**：可以原样写进日志。
// 对应 ImageStoreError.io(operation:code:)。
type IOError struct {
	Op  string
	Err error
}

func (e *IOError) Error() string { return "blob: " + e.Op + ": " + e.Err.Error() }

func (e *IOError) Unwrap() error { return e.Err }

// ioError 去掉标准库错误里的路径，只留系统错误。
func ioError(op string, err error) *IOError {
	var pathErr *fs.PathError
	var linkErr *os.LinkError
	switch {
	case errors.As(err, &pathErr):
		err = pathErr.Err
	case errors.As(err, &linkErr):
		err = linkErr.Err
	}
	return &IOError{Op: op, Err: err}
}

var (
	// ErrAbsent：这个路径上没有图像文件（或路径不符合格式、不是普通文件）。
	ErrAbsent = errors.New("blob: no such image file")
	// ErrTooLarge：文件或图像超过了上限。
	ErrTooLarge = errors.New("blob: image exceeds the size limit")
)

// MARK: 目录检查

// isRealDirectory：这个路径上是一个真正的目录（不是指向别处的符号链接）。
func isRealDirectory(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.IsDir()
}

// rootIsDirectory：图像目录本身必须是一个真正的目录。它若被换成了指向别处的符号链接，这里不写、不列、不删——
// 那不是这里建的目录，里面的东西不归这里管。
func (d *Directory) rootIsDirectory() bool { return isRealDirectory(d.root) }

// removalBlocked 是删除之前对所在目录的检查：目录还没建过（没有文件可删）是 Absent；
// 存在却不是真正的目录是失败，而不是"已经删了"。
//
// Swift 只检查图像目录本身；这里连日期目录（或暂存目录）一起检查：日期目录若是指向别处的符号链接，
// 待删清单里的一行不能变成删掉那里的同名文件。
func (d *Directory) removalBlocked(parent string) (Removal, bool) {
	for _, dir := range []string{d.root, parent} {
		info, err := os.Lstat(dir)
		if errors.Is(err, fs.ErrNotExist) {
			return Removal{Kind: Absent}, true
		}
		if err != nil {
			return Removal{Kind: Failed, Err: ioError("lstat", err)}, true
		}
		if !info.IsDir() {
			return Removal{Kind: Failed, Err: &IOError{Op: "unlink", Err: syscall.ENOTDIR}}, true
		}
	}
	return Removal{}, false
}

// ensureDirectory 建出一个目录（0700）；已经存在的必须是真正的目录，不能是指向别处的符号链接。
func ensureDirectory(path string) error {
	err := os.Mkdir(path, 0o700)
	if err == nil {
		// 新建的目录：权限必须正好是 0700（mkdir 的权限会被 umask 削减，不会放宽，这里只是把它补齐）。
		if err := os.Chmod(path, 0o700); err != nil {
			return ioError("chmod", err)
		}
		return nil
	}
	if !errors.Is(err, fs.ErrExist) {
		return ioError("mkdir", err)
	}
	if !isRealDirectory(path) {
		return &IOError{Op: "mkdir", Err: syscall.ENOTDIR}
	}
	return nil
}

// MARK: 读写

// Write 写入一个图像文件：临时文件 → 同步 → 原子改名。文件 0600，目录 0700。
//
// 改名之后、数据库事务提交之前崩溃，会留下一个没有记录的文件；store 的清扫负责清掉它。
// 同步用的是 fsync（不是 F_FULLFSYNC）：断电时最近写的文件可能丢，届时记录指向不存在的文件，同样由清扫处理。
func (d *Directory) Write(data []byte, relativePath string) error {
	final, ok := d.absolute(relativePath)
	if !ok || !IsValidRelativePath(relativePath) {
		return &IOError{Op: "path", Err: syscall.EINVAL}
	}
	return d.writeAtomically(data, filepath.Dir(final), final+temporarySuffix, final)
}

func (d *Directory) writeAtomically(data []byte, parent, temporary, final string) error {
	file, err := d.createTemporary(parent, temporary)
	if err != nil {
		return err
	}
	var failure error
	if _, err := file.Write(data); err != nil {
		failure = ioError("write", err)
	}
	// 不受 umask 影响：权限必须正好是 0600。
	if failure == nil {
		if err := file.Chmod(0o600); err != nil {
			failure = ioError("chmod", err)
		}
	}
	if failure == nil {
		if err := syncFile(file); err != nil {
			failure = ioError("fsync", err)
		}
	}
	if err := file.Close(); err != nil && failure == nil {
		failure = ioError("close", err)
	}
	if failure == nil {
		d.names.Lock()
		if err := files.Replace(temporary, final); err != nil {
			failure = ioError("rename", err)
		}
		d.names.Unlock()
	}
	if failure != nil {
		_ = os.Remove(temporary)
		return failure
	}
	return nil
}

func (d *Directory) createTemporary(parent, temporary string) (*os.File, error) {
	d.names.Lock()
	defer d.names.Unlock()
	if err := ensureDirectory(d.root); err != nil {
		return nil, err
	}
	if err := ensureDirectory(parent); err != nil {
		return nil, err
	}
	file, err := createExclusive(temporary)
	if err != nil {
		return nil, ioError("open", err)
	}
	return file, nil
}

// Read 返回一个图像文件的内容。路径不合格式、文件不存在、不是普通文件（包括符号链接）时返回 ErrAbsent；
// 超过 MaxFileBytes 时返回 ErrTooLarge。
func (d *Directory) Read(relativePath string) ([]byte, error) {
	path, ok := d.absolute(relativePath)
	if !ok || !d.rootIsDirectory() || !isRealDirectory(filepath.Dir(path)) {
		return nil, ErrAbsent
	}
	file, err := openRegular(path)
	if err != nil {
		return nil, ErrAbsent
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return nil, ErrAbsent
	}
	if info.Size() > MaxFileBytes {
		return nil, ErrTooLarge
	}
	data, err := io.ReadAll(io.LimitReader(file, MaxFileBytes+1))
	if err != nil {
		return nil, ioError("read", err)
	}
	if len(data) > MaxFileBytes {
		return nil, ErrTooLarge
	}
	return data, nil
}

// Exists 报告这个路径上是否有一个普通文件（符号链接不算）。
func (d *Directory) Exists(relativePath string) bool {
	path, ok := d.absolute(relativePath)
	if !ok {
		return false
	}
	info, err := os.Lstat(path)
	return err == nil && info.Mode().IsRegular()
}

// RemovalKind 是一次删除的结果种类。
type RemovalKind int

const (
	// Removed：删掉了。
	Removed RemovalKind = iota + 1
	// Absent：本来就不在。
	Absent
	// Rejected：路径不符合自己的格式，没有拿它去删任何东西。
	Rejected
	// Failed：该删却没删掉（Err 里是原因，不含路径）。
	Failed
)

// Removal 是一次删除的结果。
type Removal struct {
	Kind RemovalKind
	Err  error
}

// Remove 删除一个图像文件（已入库的或暂存的）。只接受符合格式的相对路径。
func (d *Directory) Remove(relativePath string) Removal {
	path, ok := d.absolute(relativePath)
	if !ok {
		return Removal{Kind: Rejected}
	}
	return d.unlink(path)
}

func (d *Directory) unlink(path string) Removal {
	d.names.Lock()
	defer d.names.Unlock()
	if blocked, yes := d.removalBlocked(filepath.Dir(path)); yes {
		return blocked
	}
	// unlink 对符号链接删的是链接本身，不跟过去；目录删不掉，算失败。
	if err := unlinkFile(path); err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			return Removal{Kind: Absent}
		}
		return Removal{Kind: Failed, Err: ioError("unlink", err)}
	}
	return Removal{Kind: Removed}
}

// MARK: 暂存（已上传、尚未被引用）

// WriteStaged 把一张已上传的图像放进暂存目录。调用方已经核对过 data 的 SHA-256 就是 sha256Hex。
// 同一张图再传一次是幂等的：已经在的文件只刷新修改时间（暂存的期限从最近一次上传算起）。
func (d *Directory) WriteStaged(data []byte, sha256Hex string, format Format, now time.Time) error {
	relative, ok := StagedPath(sha256Hex, format)
	if !ok {
		return &IOError{Op: "path", Err: syscall.EINVAL}
	}
	final, _ := d.absolute(relative)
	if d.Exists(relative) && d.rootIsDirectory() && isRealDirectory(filepath.Dir(final)) {
		if err := os.Chtimes(final, now, now); err == nil {
			return nil
		}
		// 刷新不了（刚好被引用走或被清扫）：按没有处理，重新写一份。
	}
	return d.writeAtomically(data, filepath.Dir(final), final+"."+randomHex(8)+temporarySuffix, final)
}

// HasStaged 报告暂存目录里有没有这张图。
func (d *Directory) HasStaged(sha256Hex string, format Format) bool {
	relative, ok := StagedPath(sha256Hex, format)
	return ok && d.Exists(relative)
}

// ReadStaged 读出一张暂存的图像；不在时返回 ErrAbsent。
func (d *Directory) ReadStaged(sha256Hex string, format Format) ([]byte, error) {
	relative, ok := StagedPath(sha256Hex, format)
	if !ok {
		return nil, ErrAbsent
	}
	return d.Read(relative)
}

// RemoveStaged 删除一张暂存的图像。
func (d *Directory) RemoveStaged(sha256Hex string, format Format) Removal {
	relative, ok := StagedPath(sha256Hex, format)
	if !ok {
		return Removal{Kind: Rejected}
	}
	return d.Remove(relative)
}

// Promote 把一张暂存的图像转正：改名到已入库图像的路径（同一个文件系统里的原子改名，内容不重写）。
// 暂存的文件不在时返回 ErrAbsent。
//
// 改名之前先把修改时间设成 now：清扫靠"文件够不够旧"判断一个没有记录的文件是不是正在等事务提交，
// 而改名保留原来的修改时间——一张暂存了很久才被引用的图，不能在转正之后、提交之前被当成无主文件删掉。
func (d *Directory) Promote(sha256Hex string, format Format, relativePath string, now time.Time) error {
	stagedRelative, ok := StagedPath(sha256Hex, format)
	final, valid := d.absolute(relativePath)
	if !ok || !valid || !IsValidRelativePath(relativePath) {
		return &IOError{Op: "path", Err: syscall.EINVAL}
	}
	d.names.Lock()
	defer d.names.Unlock()
	if !d.Exists(stagedRelative) || !isRealDirectory(filepath.Join(d.root, StagingName)) {
		return ErrAbsent // 被别的引用用掉了，或被清扫了。
	}
	staged, _ := d.absolute(stagedRelative)
	for _, dir := range []string{d.root, filepath.Dir(final)} {
		if err := ensureDirectory(dir); err != nil {
			return err
		}
	}
	if err := os.Chtimes(staged, now, now); err != nil {
		return ioError("utimes", err)
	}
	if err := files.Replace(staged, final); err != nil {
		return ioError("rename", err)
	}
	return nil
}

// Demote 把一张刚转正、却没能记进数据库的图像放回暂存目录（数据库出错时用：上传没有白费，重试时还在）。
func (d *Directory) Demote(relativePath, sha256Hex string, format Format) error {
	stagedRelative, ok := StagedPath(sha256Hex, format)
	from, valid := d.absolute(relativePath)
	if !ok || !valid || !IsValidRelativePath(relativePath) {
		return &IOError{Op: "path", Err: syscall.EINVAL}
	}
	staged, _ := d.absolute(stagedRelative)
	d.names.Lock()
	defer d.names.Unlock()
	if !d.rootIsDirectory() || !isRealDirectory(filepath.Dir(from)) {
		return &IOError{Op: "rename", Err: syscall.ENOTDIR}
	}
	if err := ensureDirectory(filepath.Dir(staged)); err != nil {
		return err
	}
	if err := files.Replace(from, staged); err != nil {
		return ioError("rename", err)
	}
	return nil
}

// MARK: 清扫

// Entry 是清扫时列出的一项。
type Entry struct {
	// Path 是相对路径；临时文件的也带着 .tmp。
	Path     string
	Modified time.Time
}

// Listing 是图像目录里**自己格式**的东西。
type Listing struct {
	// Files：已入库图像的文件。
	Files []Entry
	// Temporaries：写到一半的临时文件（日期目录与暂存目录里的都在这里）。
	Temporaries []Entry
	// Staged：已上传、还没有被引用的图像。
	Staged []Entry
	// Days：日期目录与它们的修改时间。
	Days []Entry
	// Unrecognized：不是这里写的东西（名字不符合格式的文件与目录、符号链接）的个数。从不删除。
	Unrecognized int
}

// Scan 列出目录里自己格式的文件。只看两层：blobs/<日期>/<文件> 与 blobs/incoming/<文件>；别的一律只计数。
func (d *Directory) Scan() Listing {
	var listing Listing
	if !d.rootIsDirectory() {
		return listing
	}
	for _, name := range names(d.root) {
		dirPath := filepath.Join(d.root, name)
		info, err := os.Lstat(dirPath)
		staging := name == StagingName
		if (!IsDayName(name) && !staging) || err != nil || !info.IsDir() {
			listing.Unrecognized++
			continue
		}
		if !staging {
			listing.Days = append(listing.Days, Entry{Path: name, Modified: info.ModTime()})
		}
		for _, child := range names(dirPath) {
			var isFile, isTemporary bool
			if staging {
				isFile, isTemporary = IsStagedFileName(child), isStagedTemporaryName(child)
			} else {
				isFile, isTemporary = IsFileName(child), IsTemporaryFileName(child)
			}
			info, err := os.Lstat(filepath.Join(dirPath, child))
			if (!isFile && !isTemporary) || err != nil || !info.Mode().IsRegular() {
				listing.Unrecognized++
				continue
			}
			entry := Entry{Path: name + "/" + child, Modified: info.ModTime()}
			switch {
			case isTemporary:
				listing.Temporaries = append(listing.Temporaries, entry)
			case staging:
				listing.Staged = append(listing.Staged, entry)
			default:
				listing.Files = append(listing.Files, entry)
			}
		}
	}
	return listing
}

// RemoveTemporary 删除 Scan 列出的一个临时文件。
func (d *Directory) RemoveTemporary(entry Entry) Removal {
	dir, name, found := strings.Cut(entry.Path, "/")
	valid := found && ((IsDayName(dir) && IsTemporaryFileName(name)) || (dir == StagingName && isStagedTemporaryName(name)))
	if !valid {
		return Removal{Kind: Rejected}
	}
	return d.unlink(filepath.Join(d.root, dir, name))
}

// RemoveDayIfEmpty 删除一个**空的**日期目录。里面只要还有任何东西，就什么都不会被删。
func (d *Directory) RemoveDayIfEmpty(day string) {
	if !IsDayName(day) || !d.rootIsDirectory() {
		return
	}
	path := filepath.Join(d.root, day)
	d.names.Lock()
	defer d.names.Unlock()
	// 只对真正的目录动手：os.Remove 对符号链接会删掉链接本身，那不是这里建的东西。
	if !isRealDirectory(path) {
		return
	}
	// rmdir 对非空目录失败：这正是想要的。
	_ = syscall.Rmdir(path)
}

func names(path string) []string {
	entries, err := os.ReadDir(path)
	if err != nil {
		return nil
	}
	out := make([]string, len(entries))
	for i, e := range entries {
		out[i] = e.Name()
	}
	return out
}
