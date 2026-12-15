package e2e

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"
	"google.golang.org/protobuf/types/known/fieldmaskpb"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/host/internal/app"
	"github.com/Penrose0v0/Amai/host/internal/app/apptest"
	"github.com/Penrose0v0/Amai/host/internal/auth"
	"github.com/Penrose0v0/Amai/host/internal/domain"
	it "github.com/Penrose0v0/Amai/host/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/host/internal/memorygen"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// 记忆生成的子进程端到端：真实的 amai-host serve，记忆模型是只在测试里存在的假推理服务（按脚本回放一次运行：
// 读概览、写一条活动、结束）。运行经管理端点立即触发（与定时运行互斥，结局相同）；断言不依赖是哪一方跑的。

const (
	canaryGenOne  = "CANARY-E2E-GEN-ONE-8812"
	canaryGenTwo  = "CANARY-E2E-GEN-TWO-8813"
	canaryGenLate = "CANARY-E2E-GEN-LATE-8814"
	canaryGenOff  = "CANARY-E2E-GEN-OFF-8815"
)

// localClient 是同机的 Client：经 Unix socket 与本地令牌连接（本机设备）。
type localClient struct {
	endpoint apptest.Endpoint
	opts     connect.ClientOption
	token    string
}

func connectLocal(t *testing.T, e *environment, p *hostProcess) localClient {
	t.Helper()
	token, err := auth.ReadLocalToken(e.dataDir)
	if err != nil {
		t.Fatal(err)
	}
	return localClient{
		endpoint: apptest.Endpoint{HTTP: apptest.UnixClient(p.info.Socket), BaseURL: apptest.UnixBaseURL},
		opts:     connect.WithInterceptors(authInterceptor{token: token}), token: token,
	}
}

func (l localClient) session() amaiv1connect.SessionServiceClient {
	return amaiv1connect.NewSessionServiceClient(l.endpoint.HTTP, l.endpoint.BaseURL, l.opts)
}

func (l localClient) report(t *testing.T, profile amaiv1.PowerProfile) {
	t.Helper()
	active := false
	response, err := l.session().ReportRuntimeHints(bg, connect.NewRequest(&amaiv1.ReportRuntimeHintsRequest{
		PowerProfile: profile, AssistantActive: &active,
	}))
	if err != nil || response.Msg.GetValidForSeconds() <= 0 {
		t.Fatalf("report %v: %+v %v", profile, response, err)
	}
}

// runNow 经管理端点立即查看一次记忆生成。
func (l localClient) runNow(t *testing.T) app.MemoryGenerationTick {
	t.Helper()
	tick, err := l.tryRunNow()
	if err != nil {
		t.Fatal(err)
	}
	return tick
}

func (l localClient) tryRunNow() (app.MemoryGenerationTick, error) {
	var tick app.MemoryGenerationTick
	status, body, err := l.endpoint.Do(http.MethodPost, "/v1/admin/memory-generation/run", l.token, "application/json", nil)
	if err != nil || status != http.StatusOK {
		return tick, fmt.Errorf("run memory generation: %d %v %s", status, err, body)
	}
	return tick, json.Unmarshal(body, &tick)
}

func (c client) people() amaiv1connect.PeopleServiceClient {
	return amaiv1connect.NewPeopleServiceClient(c.endpoint.HTTP, c.endpoint.BaseURL, c.opts)
}

func identify(t *testing.T, c client) amaiv1.IdentifyPeopleResult {
	t.Helper()
	response, err := c.people().IdentifyPeople(bg, connect.NewRequest(&amaiv1.IdentifyPeopleRequest{}))
	if err != nil {
		t.Fatalf("identify people: %v", err)
	}
	return response.Msg.GetResult()
}

// noonZone 是此刻当地约为正午的固定偏移时区：最近一小时的合成数据不跨当地的午夜，运行的切分是确定的。
func noonZone(now time.Time) string {
	offset := 12 - now.UTC().Hour()
	switch {
	case offset == 0:
		return "Etc/GMT"
	case offset > 0:
		return fmt.Sprintf("Etc/GMT-%d", offset)
	default:
		return fmt.Sprintf("Etc/GMT+%d", -offset)
	}
}

func updateHostSettings(t *testing.T, c client, settings *amaiv1.HostSettings, paths ...string) {
	t.Helper()
	current, err := c.settings().GetSettings(bg, connect.NewRequest(&amaiv1.GetSettingsRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.settings().UpdateSettings(bg, connect.NewRequest(&amaiv1.UpdateSettingsRequest{
		Settings: settings, UpdateMask: &fieldmaskpb.FieldMask{Paths: paths}, ExpectedVersion: current.Msg.GetVersion(),
	})); err != nil {
		t.Fatalf("update settings %v: %v", paths, err)
	}
}

func submit(t *testing.T, c client, seq int64, seconds float64, canary string) {
	t.Helper()
	response, err := c.ingest().Submit(bg, connect.NewRequest(&amaiv1.SubmitRequest{StreamId: "gen-stream", Records: []*amaiv1.StreamRecord{
		it.Record(seq, it.Batch(int(seq), seconds, it.SurfaceSpec{Title: canary + " 窗口", Lines: []string{canary + " 第一行", canary + " 第二行"}})),
	}}))
	if err != nil || response.Msg.GetContiguousAck() != seq {
		t.Fatalf("submit %d: %+v %v", seq, response, err)
	}
}

func TestEndToEnd_MemoryGeneration(t *testing.T) {
	if testing.Short() {
		t.Skip("builds and runs the real binary")
	}
	inferenceSocket, inferenceToken, fake := startFakeInference(t, shortDir(t))
	e := newEnvironment(t, inferenceSocket, inferenceToken)
	p := e.start()
	c := pair(t, e, p, auth.RoleSensor, auth.RoleOwner)
	local := connectLocal(t, e, p)

	// 运行时提示只收同机的：经 TLS 连接的设备即使是 owner 也拒绝。
	if _, err := amaiv1connect.NewSessionServiceClient(c.endpoint.HTTP, c.endpoint.BaseURL, c.opts).ReportRuntimeHints(bg,
		connect.NewRequest(&amaiv1.ReportRuntimeHintsRequest{PowerProfile: amaiv1.PowerProfile_POWER_PROFILE_SAVER})); connect.CodeOf(err) != connect.CodePermissionDenied {
		t.Fatalf("runtime hints over TLS: %v", err)
	}
	// 先报低电量：之后的数据到达时定时运行也只会推迟，下面的每一步都是确定的。
	local.report(t, amaiv1.PowerProfile_POWER_PROFILE_SAVER)

	zone := noonZone(time.Now())
	updateHostSettings(t, c, &amaiv1.HostSettings{
		MemoryModel:     &amaiv1.MemoryModelSettings{Source: amaiv1.ModelSource_MODEL_SOURCE_LOCAL, LocalModelTag: fakeModelTag},
		PrimaryTimeZone: zone,
	}, "memory_model", "primary_time_zone")

	// 1. 没有运行时识别人物：正常做完（假模型读一次记忆就结束）。
	if result := identify(t, c); result != amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_COMPLETED {
		t.Fatalf("identify people while idle: %v", result)
	}

	// 2. 几批合成数据（最近一小时）。低电量：该跑了，但推迟，没有调用模型。
	submit(t, c, 1, at(60*time.Minute), canaryGenOne)
	submit(t, c, 2, at(50*time.Minute), canaryGenTwo)
	submit(t, c, 3, at(40*time.Minute), canaryGenOne)
	before := fake.backgroundCount()
	if tick := local.runNow(t); tick.Kind != string(memorygen.TickDeferred) {
		t.Fatalf("run on low power: %+v", tick)
	}
	if fake.backgroundCount() != before {
		t.Fatal("the model was called on low power")
	}

	// 3. 插上电源：增量运行。让它停在第一次模型调用上——运行中 GetStatus 报告在运行，识别人物返回 busy。
	held, release := fake.holdNextRun()
	defer release()
	local.report(t, amaiv1.PowerProfile_POWER_PROFILE_BALANCED)
	type ranTick struct {
		tick app.MemoryGenerationTick
		err  error
	}
	ticks := make(chan ranTick, 1)
	go func() {
		tick, err := local.tryRunNow()
		ticks <- ranTick{tick, err}
	}()
	select {
	case <-held:
	case <-time.After(30 * time.Second):
		t.Fatal("the incremental run did not reach the model")
	}
	status, err := c.status().GetStatus(bg, connect.NewRequest(&amaiv1.GetStatusRequest{}))
	if err != nil || !status.Msg.GetMemoryGeneration().GetRunning() {
		t.Fatalf("status while running: %+v %v", status, err)
	}
	if result := identify(t, c); result != amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_BUSY {
		t.Fatalf("identify people while running: %v", result)
	}
	release()
	select {
	case ran := <-ticks:
		tick := ran.tick
		if ran.err != nil {
			t.Fatal(ran.err)
		}
		t.Logf("incremental tick %+v", tick)
		// 定时运行也可能先拿到这一段（结局相同）：那样这里是 idle。
		if !(tick.Kind == string(memorygen.TickAgentRun) && tick.Advanced && tick.Status == "completed") && tick.Kind != string(memorygen.TickIdle) {
			t.Fatalf("incremental run: %+v", tick)
		}
	case <-time.After(60 * time.Second):
		t.Fatal("the incremental run did not finish")
	}
	if tick := local.runNow(t); tick.Kind != string(memorygen.TickIdle) || tick.PendingRegenerations != 0 {
		t.Fatalf("after the incremental run: %+v", tick)
	}

	// 4. 晚到的批次（时间早于增量游标）：进入待补做。低电量时推迟，插电后补做，成功后移除。
	local.report(t, amaiv1.PowerProfile_POWER_PROFILE_SAVER)
	submit(t, c, 4, at(45*time.Minute), canaryGenLate)
	if tick := local.runNow(t); tick.Kind != string(memorygen.TickDeferred) || !tick.Regeneration || tick.PendingRegenerations != 1 {
		t.Fatalf("late data on low power: %+v", tick)
	}
	local.report(t, amaiv1.PowerProfile_POWER_PROFILE_PERFORMANCE)
	tick := local.runNow(t)
	t.Logf("regeneration tick %+v", tick)
	if !(tick.Kind == string(memorygen.TickAgentRun) && tick.Regeneration && tick.Advanced) && tick.Kind != string(memorygen.TickIdle) {
		t.Fatalf("regeneration run: %+v", tick)
	}
	if tick.PendingRegenerations != 0 {
		t.Fatalf("pending regenerations after the run: %+v", tick)
	}

	// 5. 关闭记忆生成：不再运行，识别人物报告关闭，状态不在运行。
	updateHostSettings(t, c, &amaiv1.HostSettings{MemoryGenerationEnabled: false}, "memory_generation_enabled")
	deadline := time.Now().Add(15 * time.Second)
	for !strings.Contains(e.logs.String(), "memory generation stopped") {
		if time.Now().After(deadline) {
			t.Fatal("the scheduler did not stop after disabling memory generation")
		}
		time.Sleep(50 * time.Millisecond)
	}
	submit(t, c, 5, at(5*time.Minute), canaryGenOff)
	before = fake.backgroundCount()
	if tick := local.runNow(t); tick.Kind != "disabled" {
		t.Fatalf("run while disabled: %+v", tick)
	}
	if result := identify(t, c); result != amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_GENERATION_DISABLED {
		t.Fatalf("identify people while disabled: %v", result)
	}
	if fake.backgroundCount() != before {
		t.Fatal("the model was called while memory generation was disabled")
	}
	p.stop()

	// 6. 数据库里：一条由增量运行写下的活动，证据是感知数据里的内容块；运行记录、游标、待补做。
	st, err := store.Open(bg, e.dataDir, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	owner := domain.Owner()
	query := store.NewActivityQuery()
	query.Limit = 100
	activities, err := st.SearchActivities(bg, owner, query)
	if err != nil {
		t.Fatal(err)
	}
	var written []store.ActivityRecord
	for _, activity := range activities {
		if activity.Title == fakeActivityTitle {
			written = append(written, activity)
		}
	}
	if len(written) != 1 || !strings.HasPrefix(written[0].Origin, "agent:") {
		t.Fatalf("activities %+v", activities)
	}
	evidence, err := st.Evidence(bg, owner, store.ActivityRef(written[0].ID))
	if err != nil || evidence == nil || len(evidence.Links) == 0 {
		t.Fatalf("evidence: %+v %v", evidence, err)
	}
	for _, link := range evidence.Links {
		if link.State != store.LinkValid || link.CreatedBy != written[0].Origin {
			t.Fatalf("evidence link %+v", link)
		}
	}
	runs, err := st.RecentAgentRuns(bg, owner, 20)
	if err != nil {
		t.Fatal(err)
	}
	completed := map[string]int{}
	for _, run := range runs {
		if run.Status == store.RunCompleted {
			completed[run.Mode]++
		}
		if "agent:"+run.ID == written[0].Origin && (run.Mode != "incremental" || run.Status != store.RunCompleted || run.FinishedAt == nil) {
			t.Fatalf("the run that wrote the activity: %+v", run)
		}
	}
	// 识别人物一次、增量一次、补做一次（补做也是增量运行）。
	if completed["incremental"] < 2 || completed["people"] < 1 {
		t.Fatalf("completed runs %v", completed)
	}
	cursor, err := st.Cursor(bg, memorygen.IncrementalCursor)
	if err != nil || cursor == nil || !cursor.After(it.At(at(40*time.Minute))) {
		t.Fatalf("incremental cursor %v %v", cursor, err)
	}
	if pending, err := st.PendingRegenerations(bg); err != nil || len(pending) != 0 {
		t.Fatalf("pending regenerations %+v %v", pending, err)
	}

	// 日志里没有内容。
	logs := e.logs.String()
	for _, canary := range []string{canaryGenOne, canaryGenTwo, canaryGenLate, canaryGenOff, fakeActivityTitle, fakeRunFinished, c.token, local.token} {
		if strings.Contains(logs, canary) {
			t.Fatalf("%q leaked into the host log", canary)
		}
	}
}
