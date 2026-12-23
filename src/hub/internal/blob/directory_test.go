package blob

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// 图像目录的测试：路径白名单、权限、原子写入、符号链接与路径穿越的防护、清扫用的枚举、暂存。
// 对应 BlobDirectory.swift；Swift 一侧没有单独的测试文件，这些性质在 ImageStoreTests.swift 的
// ImageWriteTests / BlobSweepTests 里经数据库接口验证（那一部分移植在 internal/store）。

const (
	day  = "2026-10-19"
	hexA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
)

var shaA = strings.Repeat("0123456789abcdef", 4)

func posixOnly(t *testing.T) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("POSIX permissions and symlinks")
	}
}

func writeFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func exists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

func mode(t *testing.T, path string) os.FileMode {
	t.Helper()
	info, err := os.Lstat(path)
	if err != nil {
		t.Fatal(err)
	}
	return info.Mode().Perm()
}

func TestPaths_OnlyTheDirectorysOwnNamesAreValid(t *testing.T) {
	valid := []string{
		day + "/b-" + hexA + ".heic",
		day + "/b-" + hexA + ".jpg",
		"0000-00-00/b-0123456789abcdef0123456789abcdef.png",
	}
	for _, path := range valid {
		if !IsValidRelativePath(path) {
			t.Errorf("%q should be valid", path)
		}
	}
	invalid := []string{
		"", "/", day, day + "/", "b-" + hexA + ".heic",
		// 路径穿越与绝对路径。
		"../precious.txt", "/etc/passwd", day + "/../../precious.txt", day + "/../" + day + "/b-" + hexA + ".heic",
		"./" + day + "/b-" + hexA + ".heic", day + "//b-" + hexA + ".heic", day + "/b-" + hexA + ".heic/", day + "/sub/b-" + hexA + ".heic",
		day + "\\b-" + hexA + ".heic", "amai.sqlite",
		// 形状不对的名字。
		"2026-10-19x/b-" + hexA + ".heic", "2026/10/19/b-" + hexA + ".heic", "not-a-day/b-" + hexA + ".heic",
		day + "/photo.heic", day + "/b-" + hexA + ".txt", day + "/b-" + hexA + ".jpeg", day + "/b-" + hexA,
		day + "/b-" + strings.ToUpper(hexA) + ".heic", day + "/b-" + hexA[1:] + ".heic", day + "/b-" + hexA + "a.heic",
		day + "/b-" + hexA + ".heic.bak", day + "/b-" + hexA + ".heic.tmp", day + "/x.tmp", day + "/b-" + hexA + ".heic\x00",
		// 暂存的文件不是已入库的图像。
		StagingName + "/u-" + shaA + ".heic",
	}
	for _, path := range invalid {
		if IsValidRelativePath(path) {
			t.Errorf("%q should be invalid", path)
		}
	}
	if !IsTemporaryFileName("b-"+hexA+".heic.tmp") || IsTemporaryFileName("b-"+hexA+".heic") || IsTemporaryFileName("x.tmp") {
		t.Error("temporary file names are misjudged")
	}
	if got := DayName(time.Date(2026, 10, 19, 23, 59, 59, 0, time.FixedZone("west", -8*3600))); got != "2026-10-20" {
		t.Errorf("DayName must use UTC, got %s", got)
	}
	for _, format := range []Format{HEIC, JPEG, PNG} {
		path := NewRelativePath(day, format)
		if !IsValidRelativePath(path) || !strings.HasPrefix(path, day+"/b-") || !strings.HasSuffix(path, "."+format.Extension()) {
			t.Errorf("NewRelativePath gave %q", path)
		}
		if again := NewRelativePath(day, format); again == path {
			t.Error("two new paths are identical")
		}
		if got, ok := DayOf(path); !ok || got != day {
			t.Errorf("DayOf(%q) = %q, %v", path, got, ok)
		}
	}
	if _, ok := DayOf("../x"); ok {
		t.Error("DayOf accepted a foreign path")
	}
	if path, ok := StagedPath(shaA, HEIC); !ok || path != "incoming/u-"+shaA+".heic" {
		t.Errorf("StagedPath = %q, %v", path, ok)
	}
	for _, sha := range []string{"", shaA[1:], strings.ToUpper(shaA), "../" + shaA[3:], shaA + "0"} {
		if _, ok := StagedPath(sha, HEIC); ok {
			t.Errorf("StagedPath accepted %q", sha)
		}
	}
	if _, ok := StagedPath(shaA, "gif"); ok {
		t.Error("StagedPath accepted an unknown format")
	}
}

func TestWrite_FilesAndDirectoriesArePrivateAndWrittenAtomically(t *testing.T) {
	store := t.TempDir()
	dir := NewDirectory(store)
	path := day + "/b-" + hexA + ".heic"
	if err := dir.Write([]byte("image bytes"), path); err != nil {
		t.Fatal(err)
	}
	data, err := dir.Read(path)
	if err != nil || string(data) != "image bytes" {
		t.Fatalf("Read = %q, %v", data, err)
	}
	if !dir.Exists(path) {
		t.Fatal("the written file does not exist")
	}
	// 写完之后没有临时文件留下。
	entries, _ := os.ReadDir(filepath.Join(store, DirectoryName, day))
	if len(entries) != 1 {
		t.Fatalf("day directory holds %d entries", len(entries))
	}
	if runtime.GOOS != "windows" {
		if got := mode(t, filepath.Join(store, DirectoryName)); got != 0o700 {
			t.Errorf("root mode = %o", got)
		}
		if got := mode(t, filepath.Join(store, DirectoryName, day)); got != 0o700 {
			t.Errorf("day mode = %o", got)
		}
		if got := mode(t, filepath.Join(store, DirectoryName, path)); got != 0o600 {
			t.Errorf("file mode = %o", got)
		}
	}
	// 同一个路径上已经有临时文件（上一次写到一半）：不覆盖它，这次写入失败。
	other := day + "/b-" + strings.Repeat("b", 32) + ".heic"
	writeFile(t, filepath.Join(store, DirectoryName, other+".tmp"), "half written")
	var ioErr *IOError
	if err := dir.Write([]byte("x"), other); !errors.As(err, &ioErr) || ioErr.Op != "open" {
		t.Fatalf("Write over an existing temporary file = %v", err)
	}
	// 错误里没有路径。
	if strings.Contains(ioErr.Error(), store) || strings.Contains(ioErr.Error(), hexA) {
		t.Fatalf("the error mentions a path: %v", ioErr)
	}
	// 不合格式的路径：什么都不写。
	for _, bad := range []string{"../escape.heic", "/tmp/b-" + hexA + ".heic", day + "/../../b-" + hexA + ".heic", "incoming/u-" + shaA + ".heic", ""} {
		if err := dir.Write([]byte("x"), bad); !errors.As(err, &ioErr) || ioErr.Op != "path" {
			t.Errorf("Write(%q) = %v", bad, err)
		}
	}
	if exists(filepath.Join(store, "escape.heic")) {
		t.Fatal("a file was written outside the image directory")
	}
}

func TestReadAndRemove_RejectAnythingThatIsNotTheirOwnFile(t *testing.T) {
	store := t.TempDir()
	dir := NewDirectory(store)
	// 图像目录还没建过：读不到，删除是"本来就不在"。
	path := day + "/b-" + hexA + ".heic"
	if _, err := dir.Read(path); !errors.Is(err, ErrAbsent) {
		t.Fatalf("Read before anything was written: %v", err)
	}
	if got := dir.Remove(path); got.Kind != Absent {
		t.Fatalf("Remove before anything was written: %+v", got)
	}
	if err := dir.Write([]byte("image"), path); err != nil {
		t.Fatal(err)
	}
	precious := filepath.Join(store, "precious.txt")
	writeFile(t, precious, "precious")
	writeFile(t, filepath.Join(store, "amai.sqlite"), "database")
	foreign := []string{
		"../precious.txt", precious, day + "/../../precious.txt", "amai.sqlite", "../amai.sqlite",
		day + "/b-" + hexA + ".heic/../../../precious.txt", "", ".", "..", day,
	}
	for _, bad := range foreign {
		if _, err := dir.Read(bad); !errors.Is(err, ErrAbsent) {
			t.Errorf("Read(%q) = %v", bad, err)
		}
		if dir.Exists(bad) {
			t.Errorf("Exists(%q)", bad)
		}
		if got := dir.Remove(bad); got.Kind != Rejected {
			t.Errorf("Remove(%q) = %+v, want rejected", bad, got)
		}
	}
	if !exists(precious) || !exists(filepath.Join(store, "amai.sqlite")) {
		t.Fatal("a file outside the image directory was removed")
	}
	if got := dir.Remove(path); got.Kind != Removed {
		t.Fatalf("Remove = %+v", got)
	}
	if got := dir.Remove(path); got.Kind != Absent {
		t.Fatalf("second Remove = %+v", got)
	}
	// 名字合格的目录不是这里写的东西：删不掉，里面的东西还在。
	asDirectory := day + "/b-" + strings.Repeat("e", 32) + ".heic"
	writeFile(t, filepath.Join(store, DirectoryName, asDirectory, "inner.txt"), "keep")
	if got := dir.Remove(asDirectory); got.Kind != Failed {
		t.Fatalf("Remove of a directory = %+v", got)
	}
	if _, err := dir.Read(asDirectory); !errors.Is(err, ErrAbsent) {
		t.Fatalf("Read of a directory: %v", err)
	}
	if !exists(filepath.Join(store, DirectoryName, asDirectory, "inner.txt")) {
		t.Fatal("a foreign directory was emptied")
	}
}

// 符号链接：名字合格的链接不读、不跟过去删；日期目录或图像目录本身是链接时，不往里写、不读、不删。
func TestSymlinks_AreNeverFollowed(t *testing.T) {
	posixOnly(t)
	store := t.TempDir()
	dir := NewDirectory(store)
	root := filepath.Join(store, DirectoryName)
	if err := dir.Write([]byte("image"), day+"/b-"+hexA+".heic"); err != nil {
		t.Fatal(err)
	}
	precious := filepath.Join(store, "precious.txt")
	writeFile(t, precious, "precious")

	// 1. 名字合格的文件其实是指向目录之外的符号链接。
	link := day + "/b-" + strings.Repeat("f", 32) + ".heic"
	if err := os.Symlink(precious, filepath.Join(root, link)); err != nil {
		t.Fatal(err)
	}
	if _, err := dir.Read(link); !errors.Is(err, ErrAbsent) {
		t.Fatalf("Read through a symlink: %v", err)
	}
	if dir.Exists(link) {
		t.Fatal("a symlink counts as an image file")
	}
	// 写：临时文件的位置上是一个指向别处的链接——不跟过去写。
	trap := day + "/b-" + strings.Repeat("c", 32) + ".heic"
	target := filepath.Join(store, "written-through-link")
	if err := os.Symlink(target, filepath.Join(root, trap+".tmp")); err != nil {
		t.Fatal(err)
	}
	if err := dir.Write([]byte("x"), trap); err == nil {
		t.Fatal("Write followed a symlink at the temporary path")
	}
	if exists(target) {
		t.Fatal("a file was created through a symlink")
	}
	// 删除一个链接删的是链接本身，目标不动。
	if got := dir.Remove(link); got.Kind != Removed {
		t.Fatalf("Remove of a symlink = %+v", got)
	}
	if !exists(precious) {
		t.Fatal("the symlink's target was removed")
	}

	// 2. 日期目录是指向别处的符号链接。
	elsewhere := filepath.Join(store, "elsewhere")
	victim := "2026-02-03/b-" + hexA + ".heic"
	writeFile(t, filepath.Join(elsewhere, "b-"+hexA+".heic"), "not ours")
	if err := os.Symlink(elsewhere, filepath.Join(root, "2026-02-03")); err != nil {
		t.Fatal(err)
	}
	if _, err := dir.Read(victim); !errors.Is(err, ErrAbsent) {
		t.Fatalf("Read through a symlinked day: %v", err)
	}
	if got := dir.Remove(victim); got.Kind != Failed {
		t.Fatalf("Remove through a symlinked day = %+v, want failed", got)
	}
	if err := dir.Write([]byte("x"), "2026-02-03/b-"+strings.Repeat("b", 32)+".heic"); err == nil {
		t.Fatal("Write went into a symlinked day directory")
	}
	dir.RemoveDayIfEmpty("2026-02-03")
	if !exists(filepath.Join(root, "2026-02-03")) || !exists(filepath.Join(elsewhere, "b-"+hexA+".heic")) {
		t.Fatal("a symlinked day directory or its target was touched")
	}
	entries, _ := os.ReadDir(elsewhere)
	if len(entries) != 1 {
		t.Fatalf("the symlink target now holds %d entries", len(entries))
	}
	listing := dir.Scan()
	if len(listing.Files) != 1 || listing.Unrecognized != 2 {
		t.Fatalf("Scan = %d files, %d unrecognized (want 1 file; the linked day and the temporary link unrecognized)", len(listing.Files), listing.Unrecognized)
	}
}

// 图像目录本身被换成了指向别处的符号链接：不写、不列、不删。
func TestSymlinkedRoot_IsNeverWrittenListedOrEmptied(t *testing.T) {
	posixOnly(t)
	store := t.TempDir()
	dir := NewDirectory(store)
	elsewhere := filepath.Join(store, "elsewhere")
	victim := day + "/b-" + hexA + ".heic"
	writeFile(t, filepath.Join(elsewhere, victim), "not ours")
	writeFile(t, filepath.Join(elsewhere, StagingName, "u-"+shaA+".heic"), "not ours either")
	if err := os.Symlink(elsewhere, filepath.Join(store, DirectoryName)); err != nil {
		t.Fatal(err)
	}
	var ioErr *IOError
	if err := dir.Write([]byte("x"), day+"/b-"+strings.Repeat("b", 32)+".heic"); !errors.As(err, &ioErr) {
		t.Fatalf("Write into a symlinked root = %v", err)
	}
	if err := dir.WriteStaged([]byte("x"), strings.Repeat("1", 64), HEIC, time.Now()); !errors.As(err, &ioErr) {
		t.Fatalf("WriteStaged into a symlinked root = %v", err)
	}
	if _, err := dir.Read(victim); !errors.Is(err, ErrAbsent) {
		t.Fatalf("Read through a symlinked root: %v", err)
	}
	if _, err := dir.ReadStaged(shaA, HEIC); !errors.Is(err, ErrAbsent) {
		t.Fatalf("ReadStaged through a symlinked root: %v", err)
	}
	// 没有被当成"已经删了"：如实报告没删掉。
	if got := dir.Remove(victim); got.Kind != Failed {
		t.Fatalf("Remove through a symlinked root = %+v, want failed", got)
	}
	if err := dir.Promote(shaA, HEIC, day+"/b-"+strings.Repeat("c", 32)+".heic", time.Now()); err == nil {
		t.Fatal("Promote worked through a symlinked root")
	}
	listing := dir.Scan()
	if len(listing.Files)+len(listing.Staged)+len(listing.Days)+listing.Unrecognized != 0 {
		t.Fatalf("Scan listed something under a symlinked root: %+v", listing)
	}
	dir.RemoveDayIfEmpty(day)
	entries, _ := os.ReadDir(filepath.Join(elsewhere, day))
	if len(entries) != 1 || !exists(filepath.Join(elsewhere, StagingName, "u-"+shaA+".heic")) {
		t.Fatal("files behind the symlinked root were touched")
	}
}

func paths(entries []Entry) []string {
	out := make([]string, len(entries))
	for i, e := range entries {
		out[i] = e.Path
	}
	slices.Sort(out)
	return out
}

// 清扫用的枚举：只列自己格式的文件，只看两层；别的只计数。
func TestScan_ListsOnlyItsOwnFilesTwoLevelsDeep(t *testing.T) {
	store := t.TempDir()
	dir := NewDirectory(store)
	root := filepath.Join(store, DirectoryName)
	if got := dir.Scan(); len(got.Files)+len(got.Days)+got.Unrecognized != 0 {
		t.Fatalf("Scan of a missing directory = %+v", got)
	}
	file := day + "/b-" + hexA + ".heic"
	if err := dir.Write([]byte("image"), file); err != nil {
		t.Fatal(err)
	}
	temporary := day + "/b-" + strings.Repeat("b", 32) + ".jpg.tmp"
	writeFile(t, filepath.Join(root, temporary), "half")
	if err := dir.WriteStaged([]byte("upload"), shaA, PNG, time.Now()); err != nil {
		t.Fatal(err)
	}
	stagedTemporary := StagingName + "/u-" + shaA + ".png.0123456789abcdef.tmp"
	writeFile(t, filepath.Join(root, stagedTemporary), "half")
	hexD := strings.Repeat("d", 32)
	foreign := []string{
		// blobs 下：两个文件、两个目录。
		"b-" + hexD + ".heic", "README.txt", "not-a-day/b-" + hexD + ".heic", "2026-10-19x/b-" + hexD + ".heic",
		// 日期目录下：六个文件、两个目录（不递归）。
		day + "/photo.heic", day + "/b-" + hexD + ".txt", day + "/b-" + strings.ToUpper(hexD) + ".heic",
		day + "/b-" + hexD[1:] + ".heic", day + "/b-" + hexD + ".heic.bak", day + "/x.tmp",
		day + "/nested/b-" + hexD + ".heic", day + "/b-" + strings.Repeat("e", 32) + ".heic/inner.txt",
		// 暂存目录下：四个文件。
		StagingName + "/b-" + hexD + ".heic", StagingName + "/u-" + shaA[1:] + ".heic",
		StagingName + "/u-" + shaA + ".heic.tmp", StagingName + "/u-" + shaA + ".png.xyz.tmp",
	}
	for _, path := range foreign {
		writeFile(t, filepath.Join(root, path), "keep me")
	}
	listing := dir.Scan()
	if got := paths(listing.Files); !slices.Equal(got, []string{file}) {
		t.Errorf("files = %v", got)
	}
	if got := paths(listing.Temporaries); !slices.Equal(got, []string{temporary, stagedTemporary}) {
		t.Errorf("temporaries = %v", got)
	}
	if got := paths(listing.Staged); !slices.Equal(got, []string{StagingName + "/u-" + shaA + ".png"}) {
		t.Errorf("staged = %v", got)
	}
	if got := paths(listing.Days); !slices.Equal(got, []string{day}) {
		t.Errorf("days = %v", got)
	}
	if listing.Unrecognized != 16 {
		t.Errorf("unrecognized = %d, want 16", listing.Unrecognized)
	}
	if time.Since(listing.Files[0].Modified) > time.Minute || listing.Files[0].Modified.IsZero() {
		t.Errorf("modification time = %v", listing.Files[0].Modified)
	}
	// 临时文件只能经 RemoveTemporary 删，而且只删临时文件。
	for _, entry := range listing.Temporaries {
		if got := dir.RemoveTemporary(entry); got.Kind != Removed {
			t.Errorf("RemoveTemporary(%s) = %+v", entry.Path, got)
		}
	}
	for _, bad := range []string{file, "../x.tmp", day + "/x.tmp", StagingName + "/u-" + shaA + ".png", day + "/../" + temporary} {
		if got := dir.RemoveTemporary(Entry{Path: bad}); got.Kind != Rejected {
			t.Errorf("RemoveTemporary(%q) = %+v, want rejected", bad, got)
		}
	}
	// 非空的日期目录删不掉；空的才删。
	dir.RemoveDayIfEmpty(day)
	if !exists(filepath.Join(root, day)) {
		t.Fatal("a non-empty day directory was removed")
	}
	empty := filepath.Join(root, "2026-01-02")
	if err := os.Mkdir(empty, 0o700); err != nil {
		t.Fatal(err)
	}
	dir.RemoveDayIfEmpty("2026-01-02")
	dir.RemoveDayIfEmpty("../" + DirectoryName)
	dir.RemoveDayIfEmpty(StagingName)
	if exists(empty) || !exists(root) || !exists(filepath.Join(root, StagingName)) {
		t.Fatal("RemoveDayIfEmpty removed the wrong thing")
	}
	for _, path := range foreign {
		if !exists(filepath.Join(root, path)) {
			t.Errorf("%s was removed", path)
		}
	}
}

// 暂存：已上传的图像按哈希放着，被引用时改名转正，没用上可以放回去或删掉。
func TestStaging_UploadsWaitUnderTheirHashUntilPromoted(t *testing.T) {
	store := t.TempDir()
	dir := NewDirectory(store)
	root := filepath.Join(store, DirectoryName)
	uploaded := time.Now().Add(-2 * time.Hour).Truncate(time.Second)
	if dir.HasStaged(shaA, HEIC) {
		t.Fatal("staged before upload")
	}
	if _, err := dir.ReadStaged(shaA, HEIC); !errors.Is(err, ErrAbsent) {
		t.Fatalf("ReadStaged before upload: %v", err)
	}
	if err := dir.Promote(shaA, HEIC, NewRelativePath(day, HEIC), time.Now()); !errors.Is(err, ErrAbsent) {
		t.Fatalf("Promote before upload: %v", err)
	}
	if err := dir.WriteStaged([]byte("upload"), shaA, HEIC, uploaded); err != nil {
		t.Fatal(err)
	}
	stagedFile := filepath.Join(root, StagingName, "u-"+shaA+".heic")
	if runtime.GOOS != "windows" {
		if mode(t, stagedFile) != 0o600 || mode(t, filepath.Join(root, StagingName)) != 0o700 {
			t.Fatal("staged files are not private")
		}
	}
	// 格式是路径的一部分：同一个哈希、别的格式不算。
	if !dir.HasStaged(shaA, HEIC) || dir.HasStaged(shaA, PNG) {
		t.Fatal("HasStaged is wrong")
	}
	// 再传一次：内容不变，只刷新修改时间。
	if err := os.Chtimes(stagedFile, uploaded, uploaded); err != nil {
		t.Fatal(err)
	}
	again := uploaded.Add(time.Hour)
	if err := dir.WriteStaged([]byte("upload"), shaA, HEIC, again); err != nil {
		t.Fatal(err)
	}
	if info, _ := os.Stat(stagedFile); !info.ModTime().Equal(again) {
		t.Fatalf("re-upload did not refresh the modification time: %v", info.ModTime())
	}
	entries, _ := os.ReadDir(filepath.Join(root, StagingName))
	if len(entries) != 1 {
		t.Fatalf("staging holds %d entries after a re-upload", len(entries))
	}
	data, err := dir.ReadStaged(shaA, HEIC)
	if err != nil || !bytes.Equal(data, []byte("upload")) {
		t.Fatalf("ReadStaged = %q, %v", data, err)
	}

	// 转正：改名到已入库的路径，修改时间是转正的时刻（清扫不会把它当成放了很久的无主文件）。
	final := NewRelativePath(day, HEIC)
	now := time.Now().Truncate(time.Second)
	if err := dir.Promote(shaA, HEIC, final, now); err != nil {
		t.Fatal(err)
	}
	if dir.HasStaged(shaA, HEIC) || !dir.Exists(final) {
		t.Fatal("promotion did not move the file")
	}
	if info, _ := os.Stat(filepath.Join(root, final)); !info.ModTime().Equal(now) {
		t.Fatalf("promoted file is dated %v, want %v", info.ModTime(), now)
	}
	if runtime.GOOS != "windows" && mode(t, filepath.Join(root, final)) != 0o600 {
		t.Fatal("promoted file is not private")
	}
	// 只能转正到已入库图像的路径。
	for _, bad := range []string{"../x.heic", StagingName + "/u-" + shaA + ".heic", day + "/x.heic"} {
		if err := dir.Promote(shaA, HEIC, bad, now); err == nil || errors.Is(err, ErrAbsent) {
			t.Errorf("Promote to %q = %v", bad, err)
		}
	}
	// 没用上：放回暂存目录。
	if err := dir.Demote(final, shaA, HEIC); err != nil {
		t.Fatal(err)
	}
	if !dir.HasStaged(shaA, HEIC) || dir.Exists(final) {
		t.Fatal("demotion did not move the file back")
	}
	if got := dir.RemoveStaged(shaA, HEIC); got.Kind != Removed {
		t.Fatalf("RemoveStaged = %+v", got)
	}
	if got := dir.RemoveStaged(shaA, HEIC); got.Kind != Absent {
		t.Fatalf("second RemoveStaged = %+v", got)
	}
	if got := dir.RemoveStaged("../../precious", HEIC); got.Kind != Rejected {
		t.Fatalf("RemoveStaged with a foreign hash = %+v", got)
	}
}

// 并发上传同一张图：各写各的临时文件，最后只有一个文件，内容完整。
func TestStaging_ConcurrentUploadsOfTheSameImageLeaveOneFile(t *testing.T) {
	store := t.TempDir()
	dir := NewDirectory(store)
	payload := bytes.Repeat([]byte("upload "), 4096)
	errs := make(chan error, 8)
	for i := 0; i < 8; i++ {
		go func() { errs <- dir.WriteStaged(payload, shaA, JPEG, time.Now()) }()
	}
	for i := 0; i < 8; i++ {
		if err := <-errs; err != nil {
			t.Fatal(err)
		}
	}
	listing := dir.Scan()
	if len(listing.Staged) != 1 || len(listing.Temporaries) != 0 || listing.Unrecognized != 0 {
		t.Fatalf("after concurrent uploads: %+v", listing)
	}
	if data, err := dir.ReadStaged(shaA, JPEG); err != nil || !bytes.Equal(data, payload) {
		t.Fatalf("staged content is damaged: %v", err)
	}
}

// 同一份上传被几处同时引用、又有人重新上传：转正要么成功，要么如实说"不在了"，不会报改名失败。
func TestStaging_ConcurrentPromotionsOfTheSameUploadReportAbsentNotAnError(t *testing.T) {
	dir := NewDirectory(t.TempDir())
	payload := bytes.Repeat([]byte("p"), 1<<10)
	var wg sync.WaitGroup
	errs := make(chan error, 8)
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for range 300 {
				if err := dir.WriteStaged(payload, shaA, PNG, time.Now()); err != nil {
					errs <- err
					return
				}
				if err := dir.Promote(shaA, PNG, NewRelativePath(day, PNG), time.Now()); err != nil && !errors.Is(err, ErrAbsent) {
					errs <- err
					return
				}
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent promotion: %v", err)
	}
}
