package store

import (
	"compress/gzip"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 测试夹具与 Tests/AmaiStoreTests/StoreTests.swift 开头的辅助函数一一对应：同样的基准时间、同样的标识写法。
// 测试只用合成数据；时间全部显式给出，不依赖真实时间。

// base：2026-10-19T03:00:00Z
var base = time.Unix(1_792_378_800, 0).UTC()

func at(seconds float64) time.Time {
	return base.Add(time.Duration(seconds * float64(time.Second)))
}

var (
	owner  = domain.Owner()
	cloud  = domain.External("claude")
	local  = domain.OnDevice("gemma")
	ctxBg  = context.Background()
	l0     = domain.Level(domain.Shareable)
	l1     = domain.Level(domain.Personal)
	l2     = domain.Level(domain.Sensitive)
	l3     = domain.Level(domain.Restricted)
	l4     = domain.Level(domain.CloudProhibited)
	noOpts = PrivacyWriteOptions{}
)

func verdict(level *domain.PrivacyLevel) *domain.PrivacyVerdict {
	return &domain.PrivacyVerdict{Level: level, Basis: domain.BasisAuto("test")}
}

func f32(v float32) *float32 { return &v }

func u32(v uint32) *uint32 { return &v }

// blocks：一行一个内容块，带位置。levels 与行一一对应；为 nil 时全部未分类（不带结论）。
func blocks(text string, levels []*domain.PrivacyLevel, boxes bool) []BlockWrite {
	var out []BlockWrite
	for i, line := range strings.Split(text, "\n") {
		if line == "" {
			continue
		}
		b := BlockWrite{Text: line, Confidence: f32(0.9), CloudCheck: "test"}
		if boxes {
			b.Box = &Box{X: 0.1, Y: 0.05 * float64(i), Width: 0.5, Height: 0.03}
		}
		if levels != nil {
			b.Privacy = verdict(levels[i])
		}
		out = append(out, b)
	}
	return out
}

// captureSpec 对应 Swift 测试里 capture(...) 的参数。
type captureSpec struct {
	id         string
	text       *string
	levels     []*domain.PrivacyLevel
	app        *string
	bundle     *string
	title      *string
	appLevel   *domain.PrivacyLevel
	titleLevel *domain.PrivacyLevel
	trigger    string
	skip       *string
}

type captureOption func(*captureSpec)

func withID(id string) captureOption     { return func(c *captureSpec) { c.id = id } }
func withText(s string) captureOption    { return func(c *captureSpec) { c.text = &s } }
func withTitle(s string) captureOption   { return func(c *captureSpec) { c.title = &s } }
func withTrigger(s string) captureOption { return func(c *captureSpec) { c.trigger = s } }
func withSkip(s string) captureOption    { return func(c *captureSpec) { c.skip = &s } }
func withApp(app, bundle string) captureOption {
	return func(c *captureSpec) { c.app, c.bundle = &app, &bundle }
}
func withBundle(bundle string) captureOption { return func(c *captureSpec) { c.bundle = &bundle } }
func withLevels(levels ...*domain.PrivacyLevel) captureOption {
	return func(c *captureSpec) { c.levels = levels }
}
func withAppLevel(l *domain.PrivacyLevel) captureOption {
	return func(c *captureSpec) { c.appLevel = l }
}
func withTitleLevel(l *domain.PrivacyLevel) captureOption {
	return func(c *captureSpec) { c.titleLevel = l }
}

// capture 构造一次整屏感知。标识与 Swift 的写法相同：批次 "c-<秒>"，感知数据 "o-c-<秒>"（秒带一位小数）。
func capture(t float64, opts ...captureOption) SealedBatch {
	spec := captureSpec{text: Str("func captureFrame() 实现截图"), app: Str("Xcode"), bundle: Str("com.apple.dt.Xcode"), trigger: "timer"}
	for _, o := range opts {
		o(&spec)
	}
	if spec.id == "" {
		spec.id = fmt.Sprintf("c-%.1f", t)
	}
	c := CaptureWrite{
		ID: spec.id, WallTime: at(t), MonoTime: uint64(t*1e9) + 1, TriggerKind: spec.trigger, SkipReason: spec.skip, Origin: "test",
	}
	if spec.skip == nil {
		o := ObservationWrite{
			ID: "o-" + spec.id, Scope: "display", DisplayID: u32(1),
			Context: ContextWrite{
				AppName: spec.app, BundleID: spec.bundle, WindowTitle: spec.title,
				AppPrivacy: verdict(spec.appLevel), TitlePrivacy: verdict(spec.titleLevel), CloudCheck: "test",
			},
			IsFocused: true, OCRState: "empty", RedactionVersion: 1,
		}
		if spec.text != nil {
			o.OCRState = "fresh"
			o.Blocks = blocks(*spec.text, spec.levels, true)
		}
		c.Observations = []ObservationWrite{o}
	}
	return SealedBatch{Capture: c}
}

// openStore 在临时目录里新建一个数据库。时钟固定在 at(100000)：没有显式给出时间的地方也不依赖真实时间。
func openStore(t *testing.T) *Store {
	t.Helper()
	return openStoreAt(t, t.TempDir())
}

func testOptions() Options {
	return Options{
		Now:    func() time.Time { return at(100_000) },
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
	}
}

func openStoreAt(t *testing.T, dir string) *Store {
	t.Helper()
	s, err := Open(ctxBg, dir, testOptions())
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

func mustWrite(t *testing.T, s *Store, batch SealedBatch) WriteOutcome {
	t.Helper()
	outcome, err := s.Write(ctxBg, batch)
	if err != nil {
		t.Fatalf("write %s: %v", batch.Capture.ID, err)
	}
	return outcome
}

// expectWritten 核对 .written(observations:newBlocks:)。
func expectWritten(t *testing.T, got WriteOutcome, observations, newBlocks int) {
	t.Helper()
	if got.Result != Written || got.Observations != observations || got.NewBlocks != newBlocks {
		t.Fatalf("outcome = %+v, want written(observations: %d, newBlocks: %d)", got, observations, newBlocks)
	}
}

func search(t *testing.T, s *Store, principal domain.Principal, configure func(q *ObservationQuery)) []ObservationHit {
	t.Helper()
	hits, err := trySearch(s, principal, configure)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	return hits
}

func trySearch(s *Store, principal domain.Principal, configure func(q *ObservationQuery)) ([]ObservationHit, error) {
	q := NewObservationQuery()
	q.Limit = 100
	if configure != nil {
		configure(&q)
	}
	return s.SearchObservations(ctxBg, principal, q)
}

func keywords(k string) func(q *ObservationQuery) {
	return func(q *ObservationQuery) { q.Keywords = k }
}

// observation 读取一条感知数据；不存在或不可见时为 nil。
func observation(t *testing.T, s *Store, principal domain.Principal, id string) *ObservationDetail {
	t.Helper()
	d, err := s.Observation(ctxBg, principal, id)
	if err != nil {
		t.Fatalf("observation %s: %v", id, err)
	}
	return d
}

func requireObservation(t *testing.T, s *Store, principal domain.Principal, id string) *ObservationDetail {
	t.Helper()
	d := observation(t, s, principal, id)
	if d == nil {
		t.Fatalf("observation %s is missing for %s", id, principal.Identifier())
	}
	return d
}

func stats(t *testing.T, s *Store) Statistics {
	t.Helper()
	st, err := s.Statistics(ctxBg)
	if err != nil {
		t.Fatalf("statistics: %v", err)
	}
	return st
}

func blockTexts(bs []ObservationBlock) []string {
	out := make([]string, len(bs))
	for i, b := range bs {
		out[i] = b.Text
	}
	return out
}

func blockIDs(bs []ObservationBlock) []int64 {
	out := make([]int64, len(bs))
	for i, b := range bs {
		out[i] = b.ID
	}
	return out
}

// levelsOf 把各块的等级写成整数；未分类是 -1。
func levelsOf(bs []ObservationBlock) []int {
	out := make([]int, len(bs))
	for i, b := range bs {
		out[i] = levelInt(b.PrivacyLevel)
	}
	return out
}

func levelInt(l *domain.PrivacyLevel) int {
	if l == nil {
		return -1
	}
	return int(*l)
}

func str(p *string) string {
	if p == nil {
		return "<nil>"
	}
	return *p
}

func equal[T comparable](t *testing.T, what string, got, want T) {
	t.Helper()
	if got != want {
		t.Fatalf("%s = %v, want %v", what, got, want)
	}
}

func equalSlices[T comparable](t *testing.T, what string, got, want []T) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("%s = %v, want %v", what, got, want)
	}
	for i := range got {
		if got[i] != want[i] {
			t.Fatalf("%s = %v, want %v", what, got, want)
		}
	}
}

func noError(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
}

func expectError(t *testing.T, err, target error) {
	t.Helper()
	if !errors.Is(err, target) {
		t.Fatalf("error = %v, want %v", err, target)
	}
}

// expectDenied 核对 StoreError.accessDenied(principal:scope:) 的两个字段。
func expectDenied(t *testing.T, err error, principal, scope string) {
	t.Helper()
	var se *domain.Error
	if !errors.As(err, &se) || se.Kind != domain.KindAccessDenied || se.Principal != principal || se.Scope != scope {
		t.Fatalf("error = %v, want access denied for %s on %s", err, principal, scope)
	}
}

// exec 直接在写连接上执行 SQL：只用于构造正式接口造不出来的状态。
func exec(t *testing.T, s *Store, query string, args ...any) {
	t.Helper()
	if err := s.write(ctxBg, func(tx *sql.Tx) error {
		_, err := tx.Exec(query, args...)
		return err
	}); err != nil {
		t.Fatalf("exec %q: %v", query, err)
	}
}

func count(t *testing.T, s *Store, query string, args ...any) int {
	t.Helper()
	var n int
	if err := s.readDB.QueryRowContext(ctxBg, query, args...).Scan(&n); err != nil {
		t.Fatalf("count %q: %v", query, err)
	}
	return n
}

// filesContain 报告目录里是否有文件含有这段字节（数据库、WAL、共享内存文件、墓碑日志都算）。
func filesContain(t *testing.T, dir, needle string) bool {
	t.Helper()
	entries, err := os.ReadDir(dir)
	noError(t, err)
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, e.Name()))
		noError(t, err)
		if strings.Contains(string(data), needle) {
			return true
		}
	}
	return false
}

// fixtureDir 把一份合成的 GRDB 数据库解压到临时目录，返回目录。
func fixtureDir(t *testing.T, name string) string {
	t.Helper()
	in, err := os.Open(filepath.Join("testdata", name+".sqlite.gz"))
	noError(t, err)
	defer in.Close()
	zr, err := gzip.NewReader(in)
	noError(t, err)
	dir := t.TempDir()
	out, err := os.Create(filepath.Join(dir, DatabaseFileName))
	noError(t, err)
	_, err = io.Copy(out, zr)
	noError(t, errors.Join(err, out.Close()))
	return dir
}

// failAt 让名为 name 的故障注入点返回错误。
var errInjected = errors.New("injected failure")

func failAt(name string) func(string) error {
	return func(point string) error {
		if point == name {
			return errInjected
		}
		return nil
	}
}
