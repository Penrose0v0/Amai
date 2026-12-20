package llm_test

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/llmtest"
)

// 对应 Tests/AmaiCoreTests/EgressGateTests.swift。外发闸门：凭据替换、数据段的 L4 行拦截、云端模型出口上的包装。
// 全部是合成内容。

var testKey = "sk-ant-api03-" + strings.Repeat("a1B2c3D4", 6)

type failingRedactor struct{}

func (failingRedactor) Redact(string) (string, int, error) { return "", 0, errors.New("broken") }

// recorder 是记下收到的请求的假模型。
func recorder(offDevice bool) *llmtest.Model {
	respond := func(context.Context, int, llm.Request) llmtest.Turn {
		return llmtest.Turn{Events: []llm.Event{llm.TextDelta{Text: "ok"}, llm.Finished{}}}
	}
	if offDevice {
		return llmtest.New(respond, llmtest.WithIdentifier("test:recorder"), llmtest.WithoutTools(), llmtest.OffDevice())
	}
	return llmtest.New(respond, llmtest.WithIdentifier("test:recorder"), llmtest.WithoutTools())
}

func request(system string, messages ...llm.Message) llm.Request {
	return llm.Request{System: system, Messages: messages, MaxTokens: llm.DefaultMaxTokens, Temperature: llm.DefaultTemperature}
}

func complete(t *testing.T, model llm.Model, req llm.Request) string {
	t.Helper()
	text, err := llm.Complete(context.Background(), model, req)
	if err != nil {
		t.Fatalf("complete: %v", err)
	}
	return text
}

// Swift: mixedText — "instructions and questions only lose credentials"
func TestEgressGate_MixedText(t *testing.T) {
	gate := llm.StandardGate
	question := "How do I reset my password? My key is " + testKey
	screened, err := gate.Screen(question)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(screened.Text, testKey) || screened.Redactions != 1 {
		t.Errorf("key not redacted: %+v", screened)
	}
	// 提到"密码"的指令与提问不会被拦下。
	if !strings.Contains(screened.Text, "reset my password") || screened.WithheldLines != 0 {
		t.Errorf("question was damaged: %+v", screened)
	}
	if empty, err := gate.Screen(""); err != nil || empty != (llm.Screened{Text: ""}) {
		t.Errorf("empty text: %+v %v", empty, err)
	}
}

// Swift: dataLines — "data loses the lines the local check marks as never leaving the Mac"
func TestEgressGate_DataLines(t *testing.T) {
	gate := llm.StandardGate
	data := "Meeting at 3pm\n密码：hunter2\nverification code 482913\nBuy milk\napi_key = abc\nDone"
	screened, err := gate.ScreenData(data, llm.PrivacyContext{})
	if err != nil {
		t.Fatal(err)
	}
	if screened.WithheldLines != 3 {
		t.Errorf("withheld %d lines", screened.WithheldLines)
	}
	// 相邻被拦下的行合并成一行说明；其余的行原样、原位保留。
	want := "Meeting at 3pm\n" + llm.WithheldLine + "\nBuy milk\n" + llm.WithheldLine + "\nDone"
	if screened.Text != want {
		t.Errorf("got %q\nwant %q", screened.Text, want)
	}
	for _, secret := range []string{"hunter2", "482913", "abc"} {
		if strings.Contains(screened.Text, secret) {
			t.Errorf("%q leaked", secret)
		}
	}
	// 没有命中时文字逐字节不变（空行、行尾换行都在）。
	plain := "line one\n\nline three\n"
	if got, _ := gate.ScreenData(plain, llm.PrivacyContext{}); got.Text != plain {
		t.Errorf("plain text changed: %q", got.Text)
	}
	// 幂等：过两遍的结果相同。
	if again, _ := gate.ScreenData(screened.Text, llm.PrivacyContext{}); again.Text != screened.Text {
		t.Errorf("not idempotent: %q", again.Text)
	}
}

// Swift: passwordManager — "everything from a password manager is withheld"
func TestEgressGate_PasswordManager(t *testing.T) {
	screened, err := llm.StandardGate.ScreenData(
		"Personal vault\nGitHub\nalice@example.com", llm.PrivacyContext{BundleID: "com.1password.1password"})
	if err != nil {
		t.Fatal(err)
	}
	if screened.Text != llm.WithheldLine || screened.WithheldLines != 3 {
		t.Errorf("got %+v", screened)
	}
}

// Swift: failClosed — "a failing redactor stops the content instead of letting it through"
func TestEgressGate_FailClosed(t *testing.T) {
	gate := llm.EgressGate{Redactor: failingRedactor{}}
	if _, err := gate.Screen("anything"); !errors.Is(err, llm.ErrRedactionFailed) {
		t.Errorf("Screen: %v", err)
	}
	if _, err := gate.ScreenData("anything", llm.PrivacyContext{}); !errors.Is(err, llm.ErrRedactionFailed) {
		t.Errorf("ScreenData: %v", err)
	}
	// 不返回错误的版本：整段换成占位说明。
	if got := gate.ScreenedData("anything", llm.PrivacyContext{}); got != llm.WithheldLine {
		t.Errorf("ScreenedData: %q", got)
	}
	cloud := recorder(true)
	model := llm.NewGatedModel(cloud, llm.WithGate(gate))
	_, err := llm.Complete(context.Background(), model, request("s", llm.UserMessage("secret "+testKey)))
	if !errors.Is(err, llm.ErrRedactionFailed) {
		t.Errorf("Complete: %v", err)
	}
	// 什么都没有发出去，预热也没有。
	model.Prepare(context.Background(), request("s", llm.UserMessage("x")))
	if len(cloud.Requests()) != 0 || len(cloud.Prepared()) != 0 {
		t.Errorf("something was sent: %d requests, %d prepared", len(cloud.Requests()), len(cloud.Prepared()))
	}
}

// Swift: cloudModel — "a cloud model receives redacted text, and images only through the filter"
func TestGatedModel_CloudModel(t *testing.T) {
	hash := uint64(7)
	image := llm.Image{JPEG: []byte{1, 2, 3}, PerceptualHash: &hash}
	masked := llm.Image{JPEG: []byte{9}}
	req := request("Never reveal "+testKey,
		llm.UserMessage("earlier "+testKey), llm.AssistantMessage("fine"),
		llm.UserMessage("What is on my screen? password hint included", image))

	// 没有配置图像过滤器：图像不发，消息里说明。
	bare := recorder(true)
	if got := complete(t, llm.NewGatedModel(bare), req); got != "ok" {
		t.Errorf("text %q", got)
	}
	sent := bare.Requests()[0]
	if strings.Contains(sent.System, testKey) || strings.Contains(sent.Messages[0].Text, testKey) {
		t.Error("key reached the model")
	}
	if len(sent.Messages[2].Images) != 0 || !strings.HasSuffix(sent.Messages[2].Text, llm.WithheldImageNote) {
		t.Errorf("image handling: %+v", sent.Messages[2].Text)
	}
	if sent.Messages[2].Text != "What is on my screen? password hint included\n\n"+llm.WithheldImageNote {
		t.Errorf("text %q", sent.Messages[2].Text)
	}
	if !sent.Messages[1].Equal(req.Messages[1]) {
		t.Error("assistant message changed")
	}
	// 传入的请求没有被改动。
	if len(req.Messages[2].Images) != 1 || strings.Contains(req.Messages[2].Text, llm.WithheldImageNote) {
		t.Error("the caller's request was mutated")
	}

	// 有过滤器：发出的是过滤器返回的图像，不是原图。
	filtered := recorder(true)
	complete(t, llm.NewGatedModel(filtered, llm.WithImageFilter(func(context.Context, llm.Image) (llm.Image, bool) { return masked, true })), req)
	got := filtered.Requests()[0].Messages[2]
	if len(got.Images) != 1 || !got.Images[0].Equal(masked) {
		t.Errorf("images %+v", got.Images)
	}
	if strings.Contains(got.Text, llm.WithheldImageNote) {
		t.Error("note added although the image passed")
	}

	// 过滤器拦下：与没有过滤器相同。
	refused := recorder(true)
	complete(t, llm.NewGatedModel(refused, llm.WithImageFilter(func(context.Context, llm.Image) (llm.Image, bool) { return llm.Image{}, false })), req)
	if len(refused.Requests()[0].Messages[2].Images) != 0 {
		t.Error("refused image was sent")
	}

	// 同一段历史每次得到相同的结果（前缀缓存依赖这一点），预热用的也是过了闸门的请求。
	again := recorder(true)
	gated := llm.NewGatedModel(again)
	complete(t, gated, req)
	complete(t, gated, req)
	gated.Prepare(context.Background(), req)
	requests, prepared := again.Requests(), again.Prepared()
	if !requests[0].Equal(requests[1]) || len(prepared) != 1 || !prepared[0].Equal(requests[0]) {
		t.Error("gating is not deterministic")
	}

	// 调用方已经逐段处理过时：消息文字不再替换，system 照常。
	unscreened := recorder(true)
	complete(t, llm.NewGatedModel(unscreened, llm.WithoutMessageTextScreening()), req)
	if sent := unscreened.Requests()[0]; strings.Contains(sent.System, testKey) || !strings.Contains(sent.Messages[0].Text, testKey) {
		t.Error("WithoutMessageTextScreening: system must be screened, message text must not")
	}
}

// Swift: localModelImages — "a local model gets its text untouched but screenshots still go through the filter"
func TestGatedModel_LocalModelImages(t *testing.T) {
	local := recorder(false)
	masked := llm.Image{JPEG: []byte{9}}
	req := request("key "+testKey, llm.UserMessage("key "+testKey, llm.Image{JPEG: []byte{1}}))
	complete(t, llm.NewGatedModel(local, llm.WithImageFilter(func(context.Context, llm.Image) (llm.Image, bool) { return masked, true })), req)
	sent := local.Requests()[0]
	if sent.System != req.System || sent.Messages[0].Text != req.Messages[0].Text {
		t.Error("text changed for a local model")
	}
	if len(sent.Messages[0].Images) != 1 || !sent.Messages[0].Images[0].Equal(masked) {
		t.Errorf("images %+v", sent.Messages[0].Images)
	}
	// 过滤器拦下：本机模型同样收不到这张图。
	refused := recorder(false)
	complete(t, llm.NewGatedModel(refused, llm.WithImageFilter(func(context.Context, llm.Image) (llm.Image, bool) { return llm.Image{}, false })), req)
	if len(refused.Requests()[0].Messages[0].Images) != 0 {
		t.Error("refused image reached the local model")
	}
}

// Swift: localModel — "a local model receives the request untouched"
func TestGatedModel_LocalModel(t *testing.T) {
	local := recorder(false)
	req := request("s", llm.UserMessage("key "+testKey, llm.Image{JPEG: []byte{1}}))
	gated := llm.NewGatedModel(local)
	complete(t, gated, req)
	if requests := local.Requests(); len(requests) != 1 || !requests[0].Equal(req) {
		t.Errorf("request changed: %+v", requests)
	}
	if gated.Identifier() != "test:recorder" || gated.SendsDataOffDevice() || !gated.SupportsImages() || gated.SupportsTools() {
		t.Error("the wrapper must report the base model's properties")
	}
	gated.Reset(context.Background())
	if local.Resets() != 1 {
		t.Error("Reset was not forwarded")
	}
}

// 与 Swift 参照实现逐字节比较（testdata/spec/agent/egress.jsonl，原由 testdata/spec/agent/gen 生成；生成器已随 Swift 后端移除（最后能重新生成的提交是 171ff95），向量现在是冻结的参照）。
func TestEgressGate_MatchesReference(t *testing.T) {
	type vector struct {
		In struct {
			Text     string `json:"text"`
			BundleID string `json:"bundleId"`
		} `json:"in"`
		Out struct {
			Screen struct {
				Text       string `json:"text"`
				Redactions int    `json:"redactions"`
			} `json:"screen"`
			Data struct {
				Text          string `json:"text"`
				Redactions    int    `json:"redactions"`
				WithheldLines int    `json:"withheldLines"`
			} `json:"data"`
		} `json:"out"`
	}
	file, err := os.Open(filepath.Join("..", "..", "testdata", "spec", "agent", "egress.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 1<<20), 1<<26)
	count, bad := 0, 0
	for scanner.Scan() {
		count++
		var v vector
		if err := json.Unmarshal(scanner.Bytes(), &v); err != nil {
			t.Fatal(err)
		}
		screened, err := llm.StandardGate.Screen(v.In.Text)
		if err != nil {
			t.Fatal(err)
		}
		data, err := llm.StandardGate.ScreenData(v.In.Text, llm.PrivacyContext{BundleID: v.In.BundleID})
		if err != nil {
			t.Fatal(err)
		}
		want := llm.Screened{Text: v.Out.Data.Text, Redactions: v.Out.Data.Redactions, WithheldLines: v.Out.Data.WithheldLines}
		if screened.Text != v.Out.Screen.Text || screened.Redactions != v.Out.Screen.Redactions || data != want {
			bad++
			if bad <= 5 {
				t.Errorf("in=%q bundle=%q\n want %+v\n got  %+v", v.In.Text, v.In.BundleID, want, data)
			}
		}
	}
	if count < 1500 {
		t.Fatalf("only %d vectors", count)
	}
	if bad > 0 {
		t.Fatalf("%d of %d vectors differ", bad, count)
	}
}
