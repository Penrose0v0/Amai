package e2e

import (
	"strings"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/host/gen/amai/v1"
	"github.com/Penrose0v0/Amai/host/internal/auth"
	"github.com/Penrose0v0/Amai/host/internal/domain"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

const canaryGenProcessOff = "CANARY-E2E-GEN-PROCESS-OFF-8816"

// `amai-host serve --memory-generation=off`：本次进程不生成记忆（不调用模型、不写兜底时间线），摄入照常；
// 设置表不变，下一次不带参数启动时按设置表运行。
func TestEndToEnd_MemoryGenerationOffForTheProcess(t *testing.T) {
	if testing.Short() {
		t.Skip("builds and runs the real binary")
	}
	inferenceSocket, inferenceToken, fake := startFakeInference(t, shortDir(t))
	e := newEnvironment(t, inferenceSocket, inferenceToken)

	// 参数写错：用法错误，退出码 2。
	if code, _, stderr := e.cli("serve", "--memory-generation=maybe"); code != 2 || !strings.Contains(stderr, "memory-generation") {
		t.Fatalf("bad flag: %d %s", code, stderr)
	}

	p := e.start("--memory-generation=off")
	c := pair(t, e, p, auth.RoleSensor, auth.RoleOwner)
	local := connectLocal(t, e, p)
	updateHostSettings(t, c, &amaiv1.HostSettings{
		MemoryModel:     &amaiv1.MemoryModelSettings{Source: amaiv1.ModelSource_MODEL_SOURCE_LOCAL, LocalModelTag: fakeModelTag},
		PrimaryTimeZone: noonZone(time.Now()),
	}, "memory_model", "primary_time_zone")
	submit(t, c, 1, at(60*time.Minute), canaryGenProcessOff)
	submit(t, c, 2, at(30*time.Minute), canaryGenProcessOff)

	status, err := c.status().GetStatus(bg, connect.NewRequest(&amaiv1.GetStatusRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	generation := status.Msg.GetMemoryGeneration()
	if !generation.GetEnabled() || generation.GetRunning() ||
		generation.GetEngineReadiness() != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_UNSPECIFIED {
		t.Fatalf("status with generation off: %+v", generation)
	}
	if result := identify(t, c); result != amaiv1.IdentifyPeopleResult_IDENTIFY_PEOPLE_RESULT_GENERATION_DISABLED {
		t.Fatalf("identify people: %v", result)
	}
	if _, err := local.tryRunNow(); err == nil || !strings.Contains(err.Error(), "501") {
		t.Fatalf("run now with generation off: %v", err)
	}
	time.Sleep(2 * time.Second)
	if n := fake.backgroundCount(); n != 0 {
		t.Fatalf("the model was called %d times", n)
	}
	p.stop()

	st, err := store.Open(bg, e.dataDir, store.Options{})
	if err != nil {
		t.Fatal(err)
	}
	owner := domain.Owner()
	activities, err := st.SearchActivities(bg, owner, store.NewActivityQuery())
	if err != nil || len(activities) != 0 {
		t.Fatalf("activities written with generation off: %+v %v", activities, err)
	}
	runs, err := st.RecentAgentRuns(bg, owner, 10)
	if err != nil || len(runs) != 0 {
		t.Fatalf("runs with generation off: %+v %v", runs, err)
	}
	stats, err := st.Statistics(bg)
	if err != nil || stats.Observations != 2 {
		t.Fatalf("ingest with generation off: %+v %v", stats, err)
	}
	snap, err := st.Settings(bg)
	if err != nil || !snap.Settings.MemoryGenerationEnabled {
		t.Fatalf("the settings changed: %+v %v", snap.Settings, err)
	}
	_ = st.Close()

	// 不带参数再启动：照设置表运行，引擎可用（假推理服务上有这个模型）。
	p = e.start()
	c = pair(t, e, p, auth.RoleSensor, auth.RoleOwner)
	status, err = c.status().GetStatus(bg, connect.NewRequest(&amaiv1.GetStatusRequest{}))
	if err != nil {
		t.Fatal(err)
	}
	if got := status.Msg.GetMemoryGeneration().GetEngineReadiness(); got != amaiv1.MemoryEngineReadiness_MEMORY_ENGINE_READINESS_READY {
		t.Fatalf("readiness after a normal start: %v", got)
	}
	p.stop()
}
