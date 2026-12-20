package app

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// Swift 互操作测试（默认跳过，AMAI_TEST_SWIFT_INTEROP=1 开启；需要 macOS 与 swiftc）。
//
// 把 testdata/swift-interop/main.swift 编译成一个只用系统框架的小程序，让它对这里启动的 Host 完成：
// 按指纹固定的 TLS 连接 → 配对 → CryptoKit 签名登录 → 提交批次；再经 Unix socket 用本地令牌提交。
// Swift 一侧没有生成代码：请求与响应都是 Connect 一元调用的**二进制 protobuf**（application/proto），
// 由程序里手写的编解码器按契约的字段编号拼出。之后在 Go 这边经存储层以用户本人读回，核对内容。
func TestSwiftInterop_ASystemFrameworksOnlySwiftClientPairsLogsInAndSubmits(t *testing.T) {
	if os.Getenv("AMAI_TEST_SWIFT_INTEROP") != "1" {
		t.Skip("set AMAI_TEST_SWIFT_INTEROP=1 to compile and run the Swift client (needs swiftc)")
	}
	swiftc, err := exec.LookPath("swiftc")
	if err != nil {
		t.Fatalf("swiftc is required for the interop test: %v", err)
	}
	binary := filepath.Join(t.TempDir(), "swift-interop")
	build := exec.Command(swiftc, "-O", "-o", binary, filepath.Join("testdata", "swift-interop", "main.swift"))
	if output, err := build.CombinedOutput(); err != nil {
		t.Fatalf("swiftc: %v\n%s", err, output)
	}

	th := startHost(t, nil)
	info, err := th.local.PairingCode(th.localToken, auth.RoleSensor)
	if err != nil {
		t.Fatal(err)
	}
	run := exec.Command(binary, th.host.Transport.TCPAddr(), th.host.Identity.Fingerprint, info.PairingCode, th.host.Transport.SocketPath(), th.localToken)
	output, err := run.CombinedOutput()
	t.Logf("swift client output:\n%s", output)
	if err != nil {
		t.Fatalf("the swift client failed: %v", err)
	}
	// disposition=1 是 DISPOSITION_STORED。
	for _, expected := range []string{
		"wrong-fingerprint rejected=true",
		"hello protocol=1 min-client=1",
		"paired device=dev-",
		"no-token status=401",
		"tls-submit seq=1 disposition=1 ack=1",
		"uds-submit seq=1 disposition=1 ack=1",
		"uds-device-submit seq=2 disposition=1 ack=2",
		"done",
	} {
		if !strings.Contains(string(output), expected) {
			t.Fatalf("the swift client output is missing %q", expected)
		}
	}

	// 读回：两条流，各在自己的设备名下，文字原样。
	streams, err := th.host.Store.StreamStates(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	byStream := map[string]store.StreamState{}
	for _, s := range streams {
		byStream[s.StreamID] = s
	}
	tls, uds := byStream["swift-tls"], byStream["swift-uds"]
	if tls.AckedSeq != 2 || !strings.HasPrefix(tls.DeviceID, "dev-") || uds.AckedSeq != 1 || uds.DeviceID != store.LocalDeviceID {
		t.Fatalf("streams %+v", streams)
	}
	query := store.NewObservationQuery()
	query.BundleIDs = []string{"com.example.SwiftInterop"}
	hits, err := th.host.Store.SearchObservations(ctxBg, domain.Owner(), query)
	if err != nil {
		t.Fatal(err)
	}
	var texts []string
	for _, hit := range hits {
		detail, err := th.host.Store.Observation(ctxBg, domain.Owner(), hit.ID)
		if err != nil || detail == nil {
			t.Fatalf("read back %s: %v", hit.ID, err)
		}
		if *detail.WindowTitle != "Swift 互操作" || *detail.BundleID != "com.example.SwiftInterop" || detail.Scope != "window" || detail.OCRState != "fresh" {
			t.Fatalf("observation from swift: %+v", detail)
		}
		texts = append(texts, detail.Blocks[0].Text)
	}
	if len(hits) != 3 {
		t.Fatalf("%d observations from the swift client, want 3", len(hits))
	}
	joined := strings.Join(texts, "|")
	for _, expected := range []string{"来自 Swift 的一行（TLS）", "来自 Swift 的一行（Unix socket）", "第二条（设备令牌经 socket）"} {
		if !strings.Contains(joined, expected) {
			t.Fatalf("the store does not hold %q; it has %q", expected, joined)
		}
	}
}
