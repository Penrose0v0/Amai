package app

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 备份与恢复的验收测试（docs/host-client-architecture.md §11.4）。核心断言：从备份恢复**不会让已删除的数据重新出现**——
// 被删时间段的感知数据、派生数据、图像文件在恢复后的数据库文件、WAL 与图像目录的原始字节里都找不到；
// 备份之前与之后都存在且没有被删的内容完整；设备之后补传被删时段的批次时被墓碑丢弃。

const (
	canaryKeep      = "CANARY-KEEP-BEFORE-3141"
	canaryKeepLater = "CANARY-KEEP-LATER-2718"
	canaryErase     = "CANARY-ERASE-ME-1618"
	canaryEraseAct  = "CANARY-ERASED-ACTIVITY-1414"
	canaryAfter     = "CANARY-AFTER-BACKUP-1732"
)

// seeded 是写入的合成数据。
type seeded struct {
	keep, erase, later string // 感知数据标识
	imgKeep, imgErase  *it.Image
	imgLater, imgAfter *it.Image
	keptActivity       string
	erasedActivity     string
	eraseFrom, eraseTo time.Time
	stream             string
	afterObservation   string
}

func startBackupHost(t *testing.T, dataDir string, configure func(*Config)) *testHost {
	t.Helper()
	return startHost(t, func(c *Config) {
		if dataDir != "" {
			c.DataDir = dataDir
		}
		c.Jobs.Disabled = true
		if configure != nil {
			configure(c)
		}
	})
}

// seed 经本机 socket 上传图像、提交三个批次，并写两条活动：一条以被删时段的感知数据为唯一的关键证据，一条以保留的为证据。
func seed(t *testing.T, th *testHost) seeded {
	t.Helper()
	s := seeded{
		imgKeep: it.PNG(11), imgErase: it.PNG(12), imgLater: it.PNG(13), imgAfter: it.PNG(14), stream: "backup-stream",
		keep: store.CanonicalID(it.SurfaceID(1, 0)), erase: store.CanonicalID(it.SurfaceID(2, 0)), later: store.CanonicalID(it.SurfaceID(3, 0)),
		eraseFrom: it.At(90), eraseTo: it.At(110),
	}
	for _, img := range []*it.Image{s.imgKeep, s.imgErase, s.imgLater} {
		if status, err := th.local.Upload(th.localToken, img); err != nil || status >= 300 {
			t.Fatalf("upload: %d %v", status, err)
		}
	}
	response := submit(t, th.local, th.localToken, s.stream,
		it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Title: canaryKeep, Lines: []string{canaryKeep + " line"}, Image: s.imgKeep})),
		it.Record(2, it.Batch(2, 100, it.SurfaceSpec{Title: canaryErase, Lines: []string{canaryErase + " line"}, AX: []string{canaryErase + " ax"}, Image: s.imgErase})),
		it.Record(3, it.Batch(3, 200, it.SurfaceSpec{Title: canaryKeepLater, Lines: []string{canaryKeepLater + " line"}, Image: s.imgLater})),
	)
	if response.GetContiguousAck() != 3 {
		t.Fatalf("submit %+v", response)
	}
	day := it.At(0).Format("2006-01-02")
	write := func(title string, from, to time.Time, evidence string) string {
		outcome, err := th.host.Store.UpsertActivity(ctxBg, store.ActivityWrite{
			Day: day, Start: from, End: to, Title: title, Summary: title + " summary", Category: "work",
			Privacy: store.FixedPrivacy(domain.PrivacyVerdict{Level: domain.Level(domain.Personal), Basis: domain.BasisRule("test")}),
		}, []store.LinkWrite{store.KeyLink(store.ObservationTarget(evidence))}, domain.AuthorImporter(), it.At(300))
		if err != nil || outcome.ID == "" {
			t.Fatalf("activity: %+v %v", outcome, err)
		}
		return outcome.ID
	}
	s.keptActivity = write("kept activity", it.At(0), it.At(20), s.keep)
	s.erasedActivity = write(canaryEraseAct, it.At(95), it.At(105), s.erase)
	return s
}

// submitAfterBackup 写一个备份之后的批次（恢复后它不在快照里，水位差记为缺口）。
func submitAfterBackup(t *testing.T, th *testHost, s *seeded) {
	t.Helper()
	if status, err := th.local.Upload(th.localToken, s.imgAfter); err != nil || status >= 300 {
		t.Fatalf("upload: %d %v", status, err)
	}
	response := submit(t, th.local, th.localToken, s.stream,
		it.Record(4, it.Batch(4, 400, it.SurfaceSpec{Title: canaryAfter, Lines: []string{canaryAfter + " line"}, Image: s.imgAfter})))
	if response.GetContiguousAck() != 4 {
		t.Fatalf("submit after backup %+v", response)
	}
	s.afterObservation = store.CanonicalID(it.SurfaceID(4, 0))
}

func erase(t *testing.T, st *store.Store, s seeded) {
	t.Helper()
	outcome, err := st.Erase(ctxBg, s.eraseFrom, s.eraseTo, time.Now())
	if err != nil {
		t.Fatalf("erase: %v", err)
	}
	if outcome.Report.Observations != 1 || outcome.Derived.DeletedActivities != 1 {
		t.Fatalf("erase outcome %+v", outcome)
	}
}

// scanDataDir 读数据目录里每个文件的原始字节（数据库、WAL、图像、索引、日志），找内容与图像。
func scanDataDir(t *testing.T, dir string, texts []string, images []*it.Image) []string {
	t.Helper()
	var found []string
	hashes := map[string]string{}
	for _, img := range images {
		hashes[img.SHA256] = "image " + img.SHA256[:8]
	}
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || d.Type()&fs.ModeSocket != 0 {
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(dir, path)
		for _, text := range texts {
			if bytes.Contains(data, []byte(text)) {
				found = append(found, text+" in "+rel)
			}
		}
		sum := sha256.Sum256(data)
		if name, ok := hashes[hex.EncodeToString(sum[:])]; ok {
			found = append(found, name+" at "+rel)
		}
		for _, img := range images {
			if len(data) > len(img.Data) && bytes.Contains(data, img.Data) {
				found = append(found, "image bytes inside "+rel)
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return found
}

func observationExists(t *testing.T, st *store.Store, id string) bool {
	t.Helper()
	detail, err := st.Observation(ctxBg, domain.Owner(), id)
	if err != nil {
		t.Fatalf("read %s: %v", id, err)
	}
	return detail != nil
}

func imageAvailable(t *testing.T, st *store.Store, id string, img *it.Image) bool {
	t.Helper()
	image, err := st.ObservationImage(ctxBg, domain.Owner(), id, store.ImageReadOptions{})
	if err != nil {
		t.Fatalf("image %s: %v", id, err)
	}
	return image != nil && image.Status == store.ImageAvailable && bytes.Equal(image.Data, img.Data)
}

func activityExists(t *testing.T, st *store.Store, id string) bool {
	t.Helper()
	record, err := st.Activity(ctxBg, domain.Owner(), id)
	if err != nil && !errors.Is(err, domain.ErrNotFound) {
		t.Fatalf("activity %s: %v", id, err)
	}
	return record != nil
}

func shutdown(t *testing.T, th *testHost) {
	t.Helper()
	if err := th.host.Shutdown(ctxBg); err != nil {
		t.Fatalf("shutdown: %v", err)
	}
	th.host = nil
}

func TestBackupAndRestore_DeletedDataDoesNotComeBack(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	th := startBackupHost(t, "", func(c *Config) { c.Backup.Dir = backupDir })
	dataDir := th.dir
	s := seed(t, th)

	// 1. 备份。
	result, err := th.host.CreateBackup(ctxBg, backupDir, 0)
	if err != nil {
		t.Fatalf("backup: %v", err)
	}
	m := result.Manifest
	if len(m.Images) != 3 || m.TombstoneSeq != 0 || len(m.Streams) != 1 || m.Streams[0].AckedSeq != 3 || m.Chat == nil {
		t.Fatalf("manifest %+v", m)
	}
	if _, err := backup.Verify(result.Path); err != nil {
		t.Fatalf("verify: %v", err)
	}
	// 清单里没有内容（只有路径、哈希、序号与时间）。
	manifestBytes, _ := os.ReadFile(filepath.Join(result.Path, backup.ManifestFileName))
	for _, canary := range []string{canaryKeep, canaryErase, canaryEraseAct} {
		if bytes.Contains(manifestBytes, []byte(canary)) {
			t.Fatal("content in the manifest")
		}
	}
	// 凭据不在备份里。
	for _, secret := range []string{"host.key", "local-token", "tombstones.journal"} {
		if _, err := os.Stat(filepath.Join(result.Path, secret)); err == nil {
			t.Fatalf("%s is in the backup", secret)
		}
	}

	// 2. 用户删除一个时间段（含图像），之后再写入。
	erase(t, th.host.Store, s)
	submitAfterBackup(t, th, &s)
	if observationExists(t, th.host.Store, s.erase) || activityExists(t, th.host.Store, s.erasedActivity) {
		t.Fatal("erase did not remove the data")
	}
	shutdown(t, th)
	if found := scanDataDir(t, dataDir, []string{canaryErase, canaryEraseAct}, []*it.Image{s.imgErase}); len(found) > 0 {
		t.Fatalf("residue after the erase, before any restore: %v", found)
	}

	// 对外 MCP 客户端的检索索引是可重建的缓存，恢复时整个目录丢弃：放一份留有被删内容的，恢复之后不能还在。
	planted := filepath.Join(dataDir, indexDirectory, store.PrincipalRecallDirectory, "0123456789abcdef.sqlite")
	if err := os.MkdirAll(filepath.Dir(planted), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(planted, []byte("stale index "+canaryErase), 0o600); err != nil {
		t.Fatal(err)
	}

	// 3. 从备份恢复（备份里还有被删的数据：B7 的现状）。
	report, err := Restore(ctxBg, RestoreConfig{DataDir: dataDir, From: result.Path})
	if err != nil {
		t.Fatalf("restore: %v", err)
	}
	if report.ReplayedTombstones != 1 || report.Gaps != 1 || report.PendingFrom == nil || report.GapsUnknown {
		t.Fatalf("restore report %+v", report)
	}

	// 4. 原始字节里找不到被删的内容与图像：数据库文件、WAL、图像目录、索引，一个字节都不剩。
	if found := scanDataDir(t, dataDir, []string{canaryErase, canaryEraseAct}, []*it.Image{s.imgErase}); len(found) > 0 {
		t.Fatalf("deleted data came back after the restore: %v", found)
	}
	// 对照：同样的扫描能找到保留的内容与图像（扫描本身是有效的），备份目录里仍有被删的内容（B7 默认的做法：直到轮换）。
	if found := scanDataDir(t, dataDir, []string{canaryKeep, canaryKeepLater}, []*it.Image{s.imgKeep}); len(found) < 3 {
		t.Fatalf("the scan does not see kept data: %v", found)
	}
	if found := scanDataDir(t, result.Path, []string{canaryErase}, []*it.Image{s.imgErase}); len(found) < 2 {
		t.Fatalf("the scan does not see the deleted data that the backup keeps until rotation: %v", found)
	}
	// 恢复的工作目录与进度文件都清掉了。
	for _, name := range []string{".restore", backup.ProgressFileName} {
		if _, err := os.Stat(filepath.Join(dataDir, name)); err == nil {
			t.Fatalf("%s left behind", name)
		}
	}

	// 5. 再次打开 Host：备份之前与之后都在的内容完整；被删的不在；备份之后的写入不在快照里，水位差是一个 Host 声明的缺口。
	th2 := startBackupHost(t, dataDir, func(c *Config) { c.Backup.Dir = backupDir })
	st := th2.host.Store
	if !observationExists(t, st, s.keep) || !observationExists(t, st, s.later) || observationExists(t, st, s.erase) || observationExists(t, st, s.afterObservation) {
		t.Fatal("observations after the restore are wrong")
	}
	if !imageAvailable(t, st, s.keep, s.imgKeep) || !imageAvailable(t, st, s.later, s.imgLater) {
		t.Fatal("kept images are not intact")
	}
	if !activityExists(t, st, s.keptActivity) || activityExists(t, st, s.erasedActivity) {
		t.Fatal("derived data after the restore is wrong")
	}
	gaps, _ := st.Gaps(ctxBg)
	if len(gaps) != 1 || !gaps[0].ByHost || gaps[0].FirstSeq != 4 || gaps[0].LastSeq != 4 || gaps[0].Reason != backup.GapReason {
		t.Fatalf("gaps %+v", gaps)
	}
	pending, _ := st.PendingRegenerations(ctxBg)
	if len(pending) != 1 || pending[0].Reason != backup.RegenerationReason {
		t.Fatalf("pending regenerations %+v", pending)
	}
	if problems, _ := st.IntegrityProblems(ctxBg); len(problems) > 0 {
		t.Fatalf("integrity %v", problems)
	}

	// 6. 设备补传被删时段的批次：被墓碑丢弃。水位从缺口之后继续。
	response := submit(t, th2.local, th2.localToken, s.stream,
		it.Record(5, it.Batch(5, 101, it.SurfaceSpec{Title: canaryErase, Lines: []string{canaryErase + " again"}})))
	if response.GetResults()[0].GetDisposition() != amaiv1.RecordResult_DISPOSITION_DROPPED_TOMBSTONE || response.GetContiguousAck() != 5 {
		t.Fatalf("late upload into the erased range %+v", response)
	}
	shutdown(t, th2)
	if found := scanDataDir(t, dataDir, []string{canaryErase, canaryEraseAct}, []*it.Image{s.imgErase}); len(found) > 0 {
		t.Fatalf("deleted data after the late upload: %v", found)
	}
}

func TestBackup_EraseDuringTheBackup(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	var th *testHost
	var s seeded
	var eraseErr error
	th = startBackupHost(t, "", func(c *Config) {
		c.backupAfterSnapshot = func() {
			// 快照已经生成（里面还有这段数据），图像还没有复制：用户这时删除。
			_, eraseErr = th.host.Store.Erase(ctxBg, s.eraseFrom, s.eraseTo, time.Now())
		}
	})
	dataDir := th.dir
	s = seed(t, th)
	result, err := th.host.CreateBackup(ctxBg, backupDir, 0)
	if err != nil {
		t.Fatalf("backup: %v", err)
	}
	// 备份期间待删清单暂停处理：删除的行已经删了，但文件要等备份复制完才删，所以这次删除报告"残留未清"。
	if !errors.Is(eraseErr, domain.ErrResidueNotCleared) {
		t.Fatalf("erase during the backup: %v", eraseErr)
	}
	// 快照引用的图像都复制到了（包括被删的那张：快照在删除之前）。
	if len(result.Manifest.Images) != 3 || result.Manifest.MissingImages != 0 {
		t.Fatalf("manifest %+v", result.Manifest)
	}
	// 备份结束后文件已删除；再删一次同一段时间：删除完成（幂等）。
	if _, err := th.host.Store.Erase(ctxBg, s.eraseFrom, s.eraseTo, time.Now()); err != nil {
		t.Fatalf("repeat erase: %v", err)
	}
	shutdown(t, th)
	if found := scanDataDir(t, dataDir, []string{canaryErase, canaryEraseAct}, []*it.Image{s.imgErase}); len(found) > 0 {
		t.Fatalf("residue after erase-during-backup: %v", found)
	}
	// 从这份（含被删数据的）备份恢复：删除不会回来。
	if _, err := Restore(ctxBg, RestoreConfig{DataDir: dataDir, From: result.Path}); err != nil {
		t.Fatalf("restore: %v", err)
	}
	if found := scanDataDir(t, dataDir, []string{canaryErase, canaryEraseAct}, []*it.Image{s.imgErase}); len(found) > 0 {
		t.Fatalf("deleted data came back: %v", found)
	}
	th2 := startBackupHost(t, dataDir, nil)
	if observationExists(t, th2.host.Store, s.erase) || !observationExists(t, th2.host.Store, s.keep) ||
		!imageAvailable(t, th2.host.Store, s.keep, s.imgKeep) {
		t.Fatal("restored data is wrong")
	}
}

func TestRestore_AFailureHalfwayCanBeRetried(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	th := startBackupHost(t, "", nil)
	dataDir := th.dir
	s := seed(t, th)
	result, err := th.host.CreateBackup(ctxBg, backupDir, 0)
	if err != nil {
		t.Fatal(err)
	}
	erase(t, th.host.Store, s)
	shutdown(t, th)

	for _, step := range []string{"after-staging", "mid-swap", "before-replay"} {
		injected := errors.New("injected failure at " + step)
		_, err := Restore(ctxBg, RestoreConfig{DataDir: dataDir, From: result.Path, FailPoint: func(name string) error {
			if name == step {
				return injected
			}
			return nil
		}})
		if !errors.Is(err, injected) {
			t.Fatalf("%s: %v", step, err)
		}
		// 恢复没有完成：Host 拒绝启动。
		if _, err := Start(ctxBg, Config{DataDir: dataDir, SocketPath: filepath.Join(shortDir(t), "h.sock"), Jobs: JobsConfig{Disabled: true}}); !errors.Is(err, backup.ErrRestorePending) {
			t.Fatalf("start during an unfinished restore (%s): %v", step, err)
		}
	}
	// 再执行一次：完成。
	report, err := Restore(ctxBg, RestoreConfig{DataDir: dataDir, From: result.Path})
	if err != nil {
		t.Fatalf("retry: %v", err)
	}
	if !report.Resumed || report.ReplayedTombstones != 1 {
		t.Fatalf("report %+v", report)
	}
	if found := scanDataDir(t, dataDir, []string{canaryErase, canaryEraseAct}, []*it.Image{s.imgErase}); len(found) > 0 {
		t.Fatalf("deleted data came back: %v", found)
	}
	th2 := startBackupHost(t, dataDir, nil)
	if !observationExists(t, th2.host.Store, s.keep) || !imageAvailable(t, th2.host.Store, s.later, s.imgLater) ||
		observationExists(t, th2.host.Store, s.erase) {
		t.Fatal("restored data is wrong")
	}
}

func TestRestore_ACorruptBackupIsRefusedBeforeTouchingAnything(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	th := startBackupHost(t, "", nil)
	dataDir := th.dir
	seed(t, th)
	result, err := th.host.CreateBackup(ctxBg, backupDir, 0)
	if err != nil {
		t.Fatal(err)
	}
	shutdown(t, th)
	before, _ := os.ReadFile(filepath.Join(dataDir, store.DatabaseFileName))

	corruptions := map[string]func(t *testing.T, dir string){
		"image byte flipped": func(t *testing.T, dir string) {
			path := filepath.Join(dir, filepath.FromSlash(result.Manifest.Images[0].Path))
			data, _ := os.ReadFile(path)
			data[len(data)/2] ^= 0xff
			_ = os.WriteFile(path, data, 0o600)
		},
		"database truncated": func(t *testing.T, dir string) {
			_ = os.Truncate(filepath.Join(dir, backup.DatabaseFileName), 4096)
		},
		"image missing": func(t *testing.T, dir string) {
			_ = os.Remove(filepath.Join(dir, filepath.FromSlash(result.Manifest.Images[1].Path)))
		},
		"manifest garbled": func(t *testing.T, dir string) {
			_ = os.WriteFile(filepath.Join(dir, backup.ManifestFileName), []byte("{not json"), 0o600)
		},
		"manifest points outside": func(t *testing.T, dir string) {
			data, _ := os.ReadFile(filepath.Join(dir, backup.ManifestFileName))
			data = bytes.Replace(data, []byte(`"path": "`+result.Manifest.Images[0].Path+`"`), []byte(`"path": "../../etc/passwd"`), 1)
			_ = os.WriteFile(filepath.Join(dir, backup.ManifestFileName), data, 0o600)
		},
	}
	for name, corrupt := range corruptions {
		t.Run(strings.ReplaceAll(name, " ", "_"), func(t *testing.T) {
			copyDir := filepath.Join(t.TempDir(), "copy")
			copyTree(t, result.Path, copyDir)
			corrupt(t, copyDir)
			if _, err := Restore(ctxBg, RestoreConfig{DataDir: dataDir, From: copyDir}); !errors.Is(err, backup.ErrCorrupt) {
				t.Fatalf("restore from a corrupt backup: %v", err)
			}
			after, _ := os.ReadFile(filepath.Join(dataDir, store.DatabaseFileName))
			if !bytes.Equal(before, after) || backup.RestorePending(dataDir) {
				t.Fatal("a refused restore changed the data directory")
			}
		})
	}
}

func TestRestore_RefusedWhileTheHostIsRunning(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	th := startBackupHost(t, "", nil)
	result, err := th.host.CreateBackup(ctxBg, backupDir, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Restore(ctxBg, RestoreConfig{DataDir: th.dir, From: result.Path}); !errors.Is(err, ErrAlreadyRunning) {
		t.Fatalf("restore into a running host: %v", err)
	}
	if _, err := BackupOffline(ctxBg, th.dir, backupDir, 0, 0, nil); !errors.Is(err, ErrAlreadyRunning) {
		t.Fatalf("offline backup of a running host: %v", err)
	}
}

func TestBackup_RetentionAndBackupAfterErase(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	clock := time.Now()
	var clockMu sync.Mutex
	th := startBackupHost(t, "", func(c *Config) {
		c.Backup = BackupConfig{Dir: backupDir, Keep: 2, AfterErase: true}
		// 时钟被请求处理与记忆生成的同步循环同时读：加锁（之前在 -race 下偶尔报数据竞争）。
		c.Now = func() time.Time {
			clockMu.Lock()
			defer clockMu.Unlock()
			clock = clock.Add(time.Second)
			return clock
		}
	})
	s := seed(t, th)
	for i := 0; i < 3; i++ {
		if _, err := th.host.CreateBackup(ctxBg, backupDir, th.host.backupKeep()); err != nil {
			t.Fatal(err)
		}
	}
	list, _ := backup.List(backupDir)
	if len(list) != 2 {
		t.Fatalf("keep 2: %d backups", len(list))
	}
	// 删除之后：删除观察生成新的备份并删除更早的全部备份（被删的内容不再留在任何备份里）。
	if err := th.host.Jobs.RunNow(ctxBg, jobDeletionWatch); err != nil {
		t.Fatal(err)
	}
	erase(t, th.host.Store, s)
	if err := th.host.Jobs.RunNow(ctxBg, jobDeletionWatch); err != nil {
		t.Fatal(err)
	}
	list, _ = backup.List(backupDir)
	if len(list) != 1 || list[0].Manifest.TombstoneSeq != 1 || len(list[0].Manifest.Images) != 2 {
		t.Fatalf("after erase: %+v", list)
	}
	if found := scanDataDir(t, backupDir, []string{canaryErase, canaryEraseAct}, []*it.Image{s.imgErase}); len(found) > 0 {
		t.Fatalf("deleted data is still in a backup: %v", found)
	}
}

// 上一次运行被打断的定时备份（.partial-*）在 Host 启动时就删掉，不等下一次备份；完整的备份不动。
func TestStart_RemovesInterruptedBackups(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	partial := filepath.Join(backupDir, ".partial-amai-backup-20261216T000000.000000000Z")
	if err := os.MkdirAll(filepath.Join(partial, backup.ImagesDirectory), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(partial, backup.DatabaseFileName), []byte("half a snapshot"), 0o600); err != nil {
		t.Fatal(err)
	}
	complete := filepath.Join(backupDir, "amai-backup-20261215T000000.000000000Z")
	if err := os.MkdirAll(complete, 0o700); err != nil {
		t.Fatal(err)
	}
	startBackupHost(t, "", func(c *Config) { c.Backup = BackupConfig{Dir: backupDir} })
	if _, err := os.Stat(partial); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the interrupted backup is still there after the start: %v", err)
	}
	if _, err := os.Stat(complete); err != nil {
		t.Fatalf("a complete backup was removed: %v", err)
	}
}

// 定时备份不在启动时立即做：第一次检查在启动 15 分钟之后（可配置）。
func TestScheduledBackup_WaitsAfterTheStart(t *testing.T) {
	h := &Host{cfg: Config{Backup: BackupConfig{Dir: t.TempDir()}, Jobs: JobsConfig{InitialDelay: time.Second}}}
	if job := h.backupJob(); job.InitialDelay != 15*time.Minute || job.RunAtStart {
		t.Fatalf("default: delay %s, at start %v", job.InitialDelay, job.RunAtStart)
	}
	h.cfg.Jobs.BackupDelay = time.Minute
	if job := h.backupJob(); job.InitialDelay != time.Minute {
		t.Fatalf("configured: delay %s", job.InitialDelay)
	}
}

// 手动备份经管理端点是异步任务：POST 立即返回任务（202），按编号查询到结束；进行中再 POST 得到同一个任务。
func TestManualBackup_IsAnAsynchronousTask(t *testing.T) {
	backupDir := filepath.Join(t.TempDir(), "backups")
	th := startBackupHost(t, "", func(c *Config) { c.Backup = BackupConfig{Dir: backupDir} })
	seed(t, th)
	// 占住备份锁：任务开始后排队，状态保持 running。
	if err := th.host.backupMu.lock(ctxBg); err != nil {
		t.Fatal(err)
	}
	post := func() BackupTask {
		t.Helper()
		status, data, err := th.local.Do(http.MethodPost, "/v1/admin/backups", th.localToken, "", nil)
		if err != nil || status != http.StatusAccepted {
			t.Fatalf("POST: %d %s %v", status, data, err)
		}
		var task BackupTask
		if err := json.Unmarshal(data, &task); err != nil {
			t.Fatal(err)
		}
		return task
	}
	first := post()
	if first.State != BackupTaskRunning || first.ID == "" {
		t.Fatalf("first: %+v", first)
	}
	if again := post(); again.ID != first.ID {
		t.Fatalf("a second request started another backup: %s vs %s", again.ID, first.ID)
	}
	th.host.backupMu.unlock()
	var task BackupTask
	deadline := time.Now().Add(30 * time.Second)
	for {
		status, data, err := th.local.Do(http.MethodGet, "/v1/admin/backups/tasks/"+first.ID, th.localToken, "", nil)
		if err != nil || status != http.StatusOK {
			t.Fatalf("GET: %d %s %v", status, data, err)
		}
		if err := json.Unmarshal(data, &task); err != nil {
			t.Fatal(err)
		}
		if task.State != BackupTaskRunning || time.Now().After(deadline) {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if task.State != BackupTaskSucceeded || task.Backup == nil || task.FinishedAt == nil || len(task.Backup.Manifest.Images) != 3 {
		t.Fatalf("task: %+v", task)
	}
	if _, err := backup.Verify(task.Backup.Path); err != nil {
		t.Fatal(err)
	}
	// 同一个卷上图像不复制：APFS 上 clone，其他文件系统硬链接。
	if p := task.Placement; p == nil || p.Copied != 0 || p.Cloned+p.Linked != 3 {
		t.Fatalf("placement: %+v", task.Placement)
	}
	if status, _, _ := th.local.Do(http.MethodGet, "/v1/admin/backups/tasks/unknown", th.localToken, "", nil); status != http.StatusNotFound {
		t.Fatalf("unknown task: %d", status)
	}
}

func shortDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "amh-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func copyTree(t *testing.T, from, to string) {
	t.Helper()
	err := filepath.WalkDir(from, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(from, path)
		target := filepath.Join(to, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o700)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		return os.WriteFile(target, data, 0o600)
	})
	if err != nil {
		t.Fatal(err)
	}
}
