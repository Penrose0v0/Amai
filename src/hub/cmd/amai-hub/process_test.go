package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"math/rand/v2"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/app"
	"github.com/Penrose0v0/Amai/src/hub/internal/app/apptest"
	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/backup"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	it "github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// 进程级的测试：编译出真实的 amai-hub，作为子进程启动。

var (
	buildOnce   sync.Once
	binaryPath  string
	buildOutput []byte
	buildErr    error
)

// hubBinary 编译一次 amai-hub（开着竞态检测），返回可执行文件的路径。没有 Go 工具链的机器上（交叉编译的测试）由
// AMAI_HUB_TEST_BINARY 给出编好的程序。
func hubBinary(t *testing.T) string {
	t.Helper()
	if prebuilt := os.Getenv("AMAI_HUB_TEST_BINARY"); prebuilt != "" {
		return prebuilt
	}
	buildOnce.Do(func() {
		dir, err := os.MkdirTemp("", "amai-hub-bin-")
		if err != nil {
			buildErr = err
			return
		}
		binaryPath = filepath.Join(dir, "amai-hub")
		if runtime.GOOS == "windows" {
			binaryPath += ".exe"
		}
		buildOutput, buildErr = exec.Command("go", "build", "-race", "-o", binaryPath, ".").CombinedOutput()
	})
	if buildErr != nil {
		t.Fatalf("build amai-hub: %v\n%s", buildErr, buildOutput)
	}
	return binaryPath
}

func TestMain(m *testing.M) {
	if command := os.Getenv(hubParentEnv); command != "" {
		runHubParent(command)
		return
	}
	exit := m.Run()
	if binaryPath != "" {
		_ = os.RemoveAll(filepath.Dir(binaryPath))
	}
	if faultBinary != "" {
		_ = os.RemoveAll(filepath.Dir(faultBinary))
	}
	os.Exit(exit)
}

type hubProcess struct {
	t      *testing.T
	cmd    *exec.Cmd
	stdin  io.Closer
	stderr *syncBuffer
	// exited 在进程退出之后关闭；waitErr 在那之前写好。
	exited  chan struct{}
	waitErr error
}

// syncBuffer 是可以一边写（子进程的输出）一边读的缓冲。
type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type processEnv struct {
	binary, dataDir, socket, home string
}

func newProcessEnv(t *testing.T) processEnv {
	t.Helper()
	return processEnv{
		binary: hubBinary(t), dataDir: filepath.Join(t.TempDir(), "data"),
		socket: apptest.LocalEndpoint(t), home: t.TempDir(),
	}
}

func (e processEnv) environ() []string {
	// 家目录指到临时目录：子进程不读真实用户目录下的默认配置。
	return append(os.Environ(), "HOME="+e.home, "USERPROFILE="+e.home, "AMAI_HUB_CONFIG=", "AMAI_HUB_DATA_DIR=", "AMAI_HUB_SOCKET=", "AMAI_HUB_LISTEN=")
}

// start 启动 `amai-hub serve` 并等到它开始服务。
func (e processEnv) start(t *testing.T, extra ...string) *hubProcess {
	t.Helper()
	_ = os.Remove(filepath.Join(e.dataDir, app.RuntimeFileName))
	// --exit-with-parent：go test 被杀（超时、Ctrl-C）时 t.Cleanup 不会执行，Hub 随测试进程退出。
	args := append([]string{"serve", "--data-dir", e.dataDir, "--socket", e.socket, "--log-level", "info", "--exit-with-parent"}, extra...)
	p := &hubProcess{t: t, cmd: exec.Command(e.binary, args...), stderr: &syncBuffer{}, exited: make(chan struct{})}
	p.cmd.Env = e.environ()
	p.cmd.Stderr = p.stderr
	var err error
	if p.stdin, err = p.cmd.StdinPipe(); err != nil {
		t.Fatal(err)
	}
	if err := p.cmd.Start(); err != nil {
		t.Fatal(err)
	}
	go func() {
		p.waitErr = p.cmd.Wait()
		close(p.exited)
	}()
	t.Cleanup(func() { p.kill() })
	deadline := time.Now().Add(30 * time.Second)
	for {
		if info, err := app.ReadRuntimeInfo(e.dataDir); err == nil && info.PID == p.cmd.Process.Pid {
			return p
		}
		select {
		case <-p.exited:
			t.Fatalf("amai-hub exited during startup: %v\n%s", p.waitErr, p.stderr.String())
		default:
		}
		if time.Now().After(deadline) {
			t.Fatalf("amai-hub did not start:\n%s", p.stderr.String())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// kill 是 kill -9：进程没有机会做任何收尾。
func (p *hubProcess) kill() {
	select {
	case <-p.exited:
		return
	default:
	}
	_ = p.cmd.Process.Kill()
	select {
	case <-p.exited:
	case <-time.After(10 * time.Second):
	}
}

// stop 让它优雅退出，返回退出码：发 SIGTERM；Windows 上没有，关掉给它的标准输入。
func (p *hubProcess) stop() int {
	p.t.Helper()
	var err error
	if runtime.GOOS == "windows" {
		err = p.stdin.Close()
	} else {
		err = p.cmd.Process.Signal(syscall.SIGTERM)
	}
	if err != nil {
		p.t.Fatal(err)
	}
	return p.wait("being asked to")
}

// wait 等它退出，返回退出码；reason 是它应当退出的原因。
func (p *hubProcess) wait(reason string) int {
	p.t.Helper()
	select {
	case <-p.exited:
		var exit *exec.ExitError
		if errors.As(p.waitErr, &exit) {
			return exit.ExitCode()
		}
		if p.waitErr != nil {
			p.t.Fatalf("wait: %v", p.waitErr)
		}
		return 0
	case <-time.After(30 * time.Second):
		p.t.Fatalf("amai-hub did not exit after %s:\n%s", reason, p.stderr.String())
		return -1
	}
}

func (e processEnv) cli(t *testing.T, args ...string) (string, string, int) {
	t.Helper()
	cmd := exec.Command(e.binary, append(args, "--data-dir", e.dataDir)...)
	cmd.Env = e.environ()
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	exit := 0
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		exit = exitErr.ExitCode()
	} else if err != nil {
		t.Fatal(err)
	}
	return stdout.String(), stderr.String(), exit
}

// 真实进程：serve 启动，pair 经本机 socket 取到配对信息，新设备据此经 TLS 配对、登录并上报；doctor 报告状态；
// SIGTERM 优雅退出，socket 与运行信息被清掉。
func TestProcess_ServePairDoctorAndGracefulExit(t *testing.T) {
	env := newProcessEnv(t)
	hub := env.start(t, "--listen", "127.0.0.1:0")

	stdout, stderr, exit := env.cli(t, "pair", "--json", "--roles", "sensor")
	if exit != 0 {
		t.Fatalf("pair: exit %d, %s", exit, stderr)
	}
	var info transport.PairingInfo
	if err := json.Unmarshal([]byte(stdout), &info); err != nil {
		t.Fatalf("pair output %q: %v", stdout, err)
	}
	if len(info.Fingerprint) != 64 || len(info.Addresses) != 1 || info.PairingCode == "" || len(info.Roles) != 1 {
		t.Fatalf("pairing info %+v", info)
	}
	// 人读的输出里有地址、指纹与配对码。
	human, _, _ := env.cli(t, "pair")
	for _, part := range []string{"配对码", info.Addresses[0], info.Fingerprint} {
		if !strings.Contains(human, part) {
			t.Fatalf("pair output is missing %q:\n%s", part, human)
		}
	}

	remote := apptest.Endpoint{HTTP: apptest.PinnedClient(info.Fingerprint), BaseURL: "https://" + info.Addresses[0]}
	device, _ := apptest.NewDevice()
	if err := device.Pair(context.Background(), remote, info.PairingCode, "process-test"); err != nil {
		t.Fatalf("pair with the printed information: %v", err)
	}
	token, err := device.Login(context.Background(), remote)
	if err != nil {
		t.Fatal(err)
	}
	canary := "CANARY-PROCESS-8842"
	response, err := remote.Ingest(token).Submit(context.Background(), connect.NewRequest(&amaiv1.SubmitRequest{
		StreamId: "p1", Records: []*amaiv1.StreamRecord{it.Record(1, it.Batch(1, 10, it.SurfaceSpec{Title: canary, Lines: []string{canary}}))},
	}))
	if err != nil || response.Msg.GetContiguousAck() != 1 {
		t.Fatalf("submit: %+v %v", response, err)
	}

	report, stderr, exit := env.cli(t, "doctor")
	if exit != 0 {
		t.Fatalf("doctor: exit %d, %s", exit, stderr)
	}
	for _, part := range []string{"存储完整性：正常", device.ID, "流 p1：水位 1", "records.stored = 1"} {
		if !strings.Contains(report, part) {
			t.Fatalf("doctor output is missing %q:\n%s", part, report)
		}
	}
	if strings.Contains(report, canary) {
		t.Fatal("doctor printed content")
	}

	if exit := hub.stop(); exit != 0 {
		t.Fatalf("graceful exit code %d:\n%s", exit, hub.stderr.String())
	}
	for _, leftover := range []string{env.socket, filepath.Join(env.dataDir, app.RuntimeFileName)} {
		if _, err := os.Stat(leftover); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("%s was left behind", leftover)
		}
	}
	logs := hub.stderr.String()
	if !strings.Contains(logs, `"msg":"hub started"`) || !strings.Contains(logs, `"msg":"hub stopped"`) {
		t.Fatalf("lifecycle log lines are missing:\n%s", logs)
	}
	if strings.Contains(logs, canary) || strings.Contains(logs, token) || strings.Contains(logs, info.PairingCode) {
		t.Fatal("content or a secret reached the process log")
	}
	if strings.Contains(logs, "DATA RACE") {
		t.Fatalf("the race detector fired in the hub process:\n%s", logs)
	}
}

// 吊销命令：真实进程、真实的 TLS。目标设备的令牌与登录立即失效，另一台照常；kill -9 重启之后仍然如此。
func TestProcess_DevicesListAndRevoke(t *testing.T) {
	ctx := context.Background()
	env := newProcessEnv(t)
	hub := env.start(t, "--listen", "127.0.0.1:0")
	var remote apptest.Endpoint
	pair := func(name string) (*apptest.Device, string) {
		t.Helper()
		stdout, stderr, _ := env.cli(t, "pair", "--json", "--roles", "sensor")
		var info transport.PairingInfo
		if err := json.Unmarshal([]byte(stdout), &info); err != nil {
			t.Fatalf("pair: %v %s", err, stderr)
		}
		remote = apptest.Endpoint{HTTP: apptest.PinnedClient(info.Fingerprint), BaseURL: "https://" + info.Addresses[0]}
		device, _ := apptest.NewDevice()
		if err := device.Pair(ctx, remote, info.PairingCode, name); err != nil {
			t.Fatal(err)
		}
		token, err := device.Login(ctx, remote)
		if err != nil {
			t.Fatal(err)
		}
		return device, token
	}
	submit := func(token, stream string, n int) error {
		_, err := remote.Ingest(token).Submit(ctx, connect.NewRequest(&amaiv1.SubmitRequest{
			StreamId: stream, Records: []*amaiv1.StreamRecord{it.Record(int64(n), it.Batch(n, float64(n)))},
		}))
		return err
	}
	// 名称是设备自报的：里面的控制字符不能原样到终端上。
	lost, lostToken := pair("lost\x1b[2Jlaptop")
	kept, keptToken := pair("kept")
	if err := submit(lostToken, "lost", 1); err != nil {
		t.Fatal(err)
	}

	listed, stderr, exit := env.cli(t, "devices", "list")
	if exit != 0 || strings.Count(listed, "\n") != 3 || !strings.Contains(listed, lost.ID) || !strings.Contains(listed, "本机") || strings.Contains(listed, "\x1b") {
		t.Fatalf("list: exit %d %q %s", exit, listed, stderr)
	}
	for want, args := range map[int][]string{2: {"devices", "revoke", "local"}, 1: {"devices", "revoke", "dev-nobody"}} {
		if _, stderr, exit := env.cli(t, args...); exit != want || stderr == "" {
			t.Fatalf("%v: exit %d %s", args, exit, stderr)
		}
	}
	if _, _, exit := env.cli(t, "devices", "revoke"); exit != 2 {
		t.Fatalf("revoke without a device: exit %d", exit)
	}

	stdout, stderr, exit := env.cli(t, "devices", "revoke", lost.ID)
	if exit != 0 || !strings.Contains(stdout, "已吊销 "+lost.ID) || strings.Contains(stdout, "\x1b") {
		t.Fatalf("revoke: exit %d %q %s", exit, stdout, stderr)
	}
	if err := submit(lostToken, "lost", 2); connect.CodeOf(err) != connect.CodeUnauthenticated {
		t.Fatalf("submit after the revocation: %v", err)
	}
	if _, err := lost.Login(ctx, remote); connect.CodeOf(err) != connect.CodeUnauthenticated {
		t.Fatalf("login after the revocation: %v", err)
	}
	if err := submit(keptToken, "kept", 11); err != nil {
		t.Fatalf("the other device: %v", err)
	}

	hub.kill()
	env.start(t, "--listen", strings.TrimPrefix(remote.BaseURL, "https://"))
	if _, err := lost.Login(ctx, remote); connect.CodeOf(err) != connect.CodeUnauthenticated {
		t.Fatalf("login after a restart: %v", err)
	}
	if _, err := kept.Login(ctx, remote); err != nil {
		t.Fatalf("the other device after a restart: %v", err)
	}
	stdout, _, exit = env.cli(t, "devices", "revoke", lost.ID, "--json")
	var again app.RevokedDevice
	if err := json.Unmarshal([]byte(stdout), &again); exit != 0 || err != nil || !again.AlreadyRevoked || again.RevokedAt == nil {
		t.Fatalf("second revoke: exit %d %s", exit, stdout)
	}
}

// 手动备份经正在运行的 Hub：命令开始一个异步任务，按任务编号查询直到完成（不受单个请求的超时限制），输出备份。
func TestProcess_ManualBackupWaitsForTheAsynchronousTask(t *testing.T) {
	env := newProcessEnv(t)
	backups := filepath.Join(t.TempDir(), "backups")
	hub := env.start(t, "--backup-dir", backups)
	stdout, stderr, exit := env.cli(t, "backup", "--json")
	if exit != 0 {
		t.Fatalf("backup: exit %d, %s", exit, stderr)
	}
	var info backup.Info
	if err := json.Unmarshal([]byte(stdout), &info); err != nil {
		t.Fatalf("backup output %q: %v", stdout, err)
	}
	if filepath.Dir(info.Path) != backups {
		t.Fatalf("the backup is at %s, not in %s", info.Path, backups)
	}
	if _, err := backup.Verify(info.Path); err != nil {
		t.Fatal(err)
	}
	if exit := hub.stop(); exit != 0 {
		t.Fatalf("graceful exit code %d:\n%s", exit, hub.stderr.String())
	}
}

// 数据目录里是 Swift 应用的数据库：serve 拒绝启动（用法错误），除非带上接管的标志。
func TestProcess_ServeRefusesASwiftDatabaseWithoutTheAdoptFlag(t *testing.T) {
	env := newProcessEnv(t)
	if err := os.MkdirAll(env.dataDir, 0o700); err != nil {
		t.Fatal(err)
	}
	// 一个只有 GRDB 台账表的数据库就足以被认成 Swift 的；它由存储层的夹具提供。
	fixture, err := os.Open(filepath.Join("..", "..", "internal", "store", "testdata", "grdb-attribution-window.sqlite.gz"))
	if err != nil {
		t.Fatal(err)
	}
	defer fixture.Close()
	gunzip(t, fixture, filepath.Join(env.dataDir, store.DatabaseFileName))
	before, _ := os.ReadFile(filepath.Join(env.dataDir, store.DatabaseFileName))

	cmd := exec.Command(env.binary, "serve", "--data-dir", env.dataDir, "--socket", env.socket)
	cmd.Env = env.environ()
	output, err := cmd.CombinedOutput()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != 2 || !strings.Contains(string(output), "Swift") {
		t.Fatalf("serve on a Swift database: %v\n%s", err, output)
	}
	after, _ := os.ReadFile(filepath.Join(env.dataDir, store.DatabaseFileName))
	if !bytes.Equal(before, after) {
		t.Fatal("the Swift database was modified")
	}
	hub := env.start(t, "--adopt-swift-database")
	if exit := hub.stop(); exit != 0 {
		t.Fatalf("exit %d", exit)
	}
}

// 崩溃恢复：Node 持续上报带图像的批次，期间 Hub 被反复 kill -9 再重启。
// Node 严格按协议行事——重启后先问水位，序号不大于水位的记录当作已经交付（本地已删），只重发水位之上的；
// 缺图像时上传后重发。最后核对：每个批次的文字与图像都在，没有重复，数据库完整。
// 这验证的是"水位之内的记录确实已经落盘（连同图像）"，以及中途被杀的写入不留下半截的状态。
func TestProcess_KillDashNineDuringSubmissionLosesNothingBelowTheWatermark(t *testing.T) {
	const total = 240
	kills := 5
	if testing.Short() {
		kills = 2
	}
	env := newProcessEnv(t)
	rng := rand.New(rand.NewPCG(20261215, 7))
	ctx := context.Background()
	images := make([]*it.Image, total+1)
	record := func(n int) *amaiv1.StreamRecord {
		if images[n] == nil {
			images[n] = it.PNG(n)
		}
		return it.Record(int64(n), it.Batch(n, float64(n), it.SurfaceSpec{
			Title: "崩溃测试", Lines: []string{"批次", strings.Repeat("字", n%7+1)}, AX: []string{"节点"}, Image: images[n], WindowID: uint32(n%5 + 1),
		}))
	}

	// next：Node 认为还没有交付的最小序号。
	next, restarts := 1, 0
	for next <= total {
		hub := env.start(t)
		restarts++
		token, err := auth.ReadLocalToken(env.dataDir)
		if err != nil {
			t.Fatal(err)
		}
		local := apptest.Endpoint{HTTP: apptest.LocalClient(env.socket), BaseURL: apptest.LocalBaseURL}
		client := local.Ingest(token)

		// 重启之后先问水位：不大于它的记录已经交付。
		state, err := client.GetStreamState(ctx, connect.NewRequest(&amaiv1.GetStreamStateRequest{StreamId: "crash"}))
		if err != nil {
			t.Fatalf("stream state after restart %d: %v\n%s", restarts, err, hub.stderr.String())
		}
		if ack := int(state.Msg.GetContiguousAck()); ack >= next {
			next = ack + 1
		} else if ack < next-1 {
			t.Fatalf("the watermark went backwards across a crash: %d, the client had confirmed %d", ack, next-1)
		}

		// 这一轮在随机的时刻被杀；最后一轮不杀。
		var killAt <-chan time.Time
		if restarts <= kills {
			killAt = time.After(time.Duration(40+rng.IntN(160)) * time.Millisecond)
		}
		killed := false
		for next <= total && !killed {
			select {
			case <-killAt:
				hub.kill()
				killed = true
				continue
			default:
			}
			// 一次发一小批，乱序。
			batch := []int{next}
			for extra := 1; extra <= 3 && next+extra <= total; extra++ {
				batch = append(batch, next+extra)
			}
			rng.Shuffle(len(batch), func(i, j int) { batch[i], batch[j] = batch[j], batch[i] })
			records := make([]*amaiv1.StreamRecord, len(batch))
			for i, n := range batch {
				records[i] = record(n)
				// 图像先于批次上传；有时故意不传，让 Hub 来要。
				if rng.IntN(4) != 0 {
					_, _ = local.Upload(token, images[n])
				}
			}
			response, err := client.Submit(ctx, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "crash", Records: records}))
			if err != nil {
				if restarts > kills {
					t.Fatalf("submit failed although the hub is not being killed: %v\n%s", err, hub.stderr.String())
				}
				// Hub 可能正好在这个请求中途被杀：等它确实退出，再重启。
				select {
				case <-killAt:
				case <-time.After(5 * time.Second):
					t.Fatalf("submit failed while the hub was alive: %v\n%s", err, hub.stderr.String())
				}
				hub.kill()
				killed = true
				continue
			}
			for i, result := range response.Msg.GetResults() {
				for _, sha := range result.GetMissingBlobs() {
					if sha != images[batch[i]].SHA256 {
						t.Fatalf("the hub asked for an image the record does not reference")
					}
					_, _ = local.Upload(token, images[batch[i]])
				}
				if d := result.GetDisposition(); d == amaiv1.RecordResult_DISPOSITION_REJECTED || d == amaiv1.RecordResult_DISPOSITION_DROPPED_TOMBSTONE {
					t.Fatalf("record %d: %v (%s)", batch[i], d, result.GetReason())
				}
			}
			// Node 只依据水位前进（这里不用逐条确认，是更苛刻的用法）。
			if ack := int(response.Msg.GetContiguousAck()); ack >= next {
				next = ack + 1
			}
		}
		if !killed {
			if exit := hub.stop(); exit != 0 {
				t.Fatalf("exit %d:\n%s", exit, hub.stderr.String())
			}
		}
		if strings.Contains(hub.stderr.String(), "DATA RACE") {
			t.Fatalf("the race detector fired in the hub process:\n%s", hub.stderr.String())
		}
	}
	if restarts <= kills {
		t.Fatalf("the stream finished after only %d restarts; the hub was not killed %d times mid-stream", restarts-1, kills)
	}

	// Hub 已经停了：直接打开存储，以用户本人读回。
	st, err := store.Open(ctx, env.dataDir, store.Options{Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	if err != nil {
		t.Fatalf("open the store after the crashes: %v", err)
	}
	defer st.Close()
	if problems, err := st.IntegrityProblems(ctx); err != nil || len(problems) != 0 {
		t.Fatalf("integrity after the crashes: %v %v", problems, err)
	}
	stats, _ := st.Statistics(ctx)
	imageStats, _ := st.ImageStatistics(ctx)
	if stats.Captures != total || stats.Observations != total || imageStats.ObservationsWithImage != total {
		t.Fatalf("after %d kills: %d captures, %d observations, %d with an image; want %d each",
			kills, stats.Captures, stats.Observations, imageStats.ObservationsWithImage, total)
	}
	for n := 1; n <= total; n++ {
		detail, err := st.Observation(ctx, domain.Owner(), it.SurfaceID(n, 0))
		if err != nil || detail == nil || len(detail.Blocks) != 2 || detail.Blocks[1].Text != strings.Repeat("字", n%7+1) || len(detail.AXBlocks) != 1 {
			t.Fatalf("batch %d after the crashes: %+v %v", n, detail, err)
		}
		image, err := st.ObservationImage(ctx, domain.Owner(), it.SurfaceID(n, 0), store.ImageReadOptions{})
		if err != nil || image == nil || image.Status != store.ImageAvailable || !bytes.Equal(image.Data, images[n].Data) {
			t.Fatalf("image of batch %d after the crashes: %+v %v", n, image, err)
		}
	}
	state, _ := st.StreamState(ctx, "crash")
	if state == nil || state.AckedSeq != total || len(state.ArrivedAbove) != 0 {
		t.Fatalf("final stream state %+v", state)
	}
	// 没有留下半截的文件：清扫找不到没有记录的图像文件（太新的会被跳过，所以把期限设成不限）。
	sweep, err := st.SweepBlobs(ctx, time.Now().Add(time.Hour), store.BlobSweepOptions{MinimumAge: -1, StagedMaxAge: -1})
	if err != nil {
		t.Fatal(err)
	}
	if sweep.MissingFiles != 0 || sweep.ExpiredObservations != 0 {
		t.Fatalf("image records without files after the crashes: %+v", sweep)
	}
	t.Logf("%d restarts (%d kills); sweep after the crashes: %+v", restarts, kills, sweep)
}

func gunzip(t *testing.T, in io.Reader, to string) {
	t.Helper()
	reader, err := gzip.NewReader(in)
	if err != nil {
		t.Fatal(err)
	}
	out, err := os.Create(to)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.Copy(out, reader); err != nil {
		t.Fatal(err)
	}
	if err := out.Close(); err != nil {
		t.Fatal(err)
	}
}
