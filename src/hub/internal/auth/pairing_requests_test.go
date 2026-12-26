package auth

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

var hubFingerprint = strings.Repeat("ab", 32)

type pairingClient struct {
	key, nonce []byte
	offer      PairingOffer
}

func (f *fixture) requestPairing(name string) (*pairingClient, error) {
	f.t.Helper()
	c := &pairingClient{key: publicBytes(f.t, newKey(f.t)), nonce: make([]byte, nonceLength)}
	return c, f.request(c, name)
}

func (f *fixture) request(c *pairingClient, name string) (err error) {
	c.offer, err = f.auth.RequestPairing(hubFingerprint, c.key, c.nonce, name, "macos")
	return err
}

func (f *fixture) mustRequest(name string) *pairingClient {
	f.t.Helper()
	c, err := f.requestPairing(name)
	if err != nil {
		f.t.Fatal(err)
	}
	return c
}

func (f *fixture) approve(c *pairingClient) string {
	f.t.Helper()
	code, _, err := f.auth.ApprovePairing(store.LocalDeviceID, c.offer.RequestID)
	if err != nil {
		f.t.Fatal(err)
	}
	return code
}

func (c *pairingClient) proofs(t *testing.T, code, seenFingerprint string) ([]byte, func(string, []byte) bool) {
	t.Helper()
	seen, _ := hex.DecodeString(seenFingerprint)
	proof, verify, err := DevicePairingProofs(code, seen, c.key, c.offer.RequestID, c.nonce, c.offer.HubNonce)
	if err != nil {
		t.Fatal(err)
	}
	return proof, verify
}

func TestPairingRequest_ApprovalCodeAndMutualProof(t *testing.T) {
	f := newFixture(t)
	c := f.mustRequest("  Air\u202e\n ")
	list := f.auth.PairingRequests()
	if len(list) != 1 || list[0].Name != "Air" || list[0].State != PairingPending {
		t.Fatalf("requests = %+v", list)
	}
	// 没有确认之前，什么证明都不接受。
	if _, err := f.auth.CompletePairing(ctxBg, c.offer.RequestID, []byte("x")); !errors.Is(err, ErrPairingClosed) {
		t.Fatalf("complete before approval: %v", err)
	}
	code := f.approve(c)
	if len(code) != 9 || code[4] != '-' || f.auth.PairingState(c.offer.RequestID) != PairingApproved {
		t.Fatalf("code %q, state %v", code, f.auth.PairingState(c.offer.RequestID))
	}
	// 输入时大小写、空格与分隔符都不要紧。
	proof, verify := c.proofs(t, " "+strings.ToLower(strings.ReplaceAll(code, "-", " ")), hubFingerprint)
	result, err := f.auth.CompletePairing(ctxBg, c.offer.RequestID, proof)
	if err != nil || !result.Accepted || !slices.Equal(result.Device.Roles, []string{RoleSensor, RoleOwner}) {
		t.Fatalf("complete: %+v %v", result, err)
	}
	if !verify(result.Device.ID, result.HubProof) || verify("dev-other", result.HubProof) {
		t.Fatal("the hub's proof does not bind the device it registered")
	}
	// 一次性：同一个证明不能再用；结果还看得到，之后清掉。
	if _, err := f.auth.CompletePairing(ctxBg, c.offer.RequestID, proof); !errors.Is(err, ErrPairingClosed) {
		t.Fatalf("replay: %v", err)
	}
	if state := f.auth.PairingState(c.offer.RequestID); state != PairingCompleted {
		t.Fatalf("state %v", state)
	}
	f.clock.Advance(pairingResultRetention)
	if state := f.auth.PairingState(c.offer.RequestID); state != PairingExpired || len(f.auth.PairingRequests()) != 0 {
		t.Fatalf("state %v, %d requests", state, len(f.auth.PairingRequests()))
	}
	if devices, _ := f.auth.Devices(); len(devices) != 2 {
		t.Fatalf("devices = %+v", devices)
	}
}

// 中间人：设备看到的是中间人的证书，算出的证明里是另一个指纹，Hub 不接受；次数用完请求作废。
func TestPairingRequest_AnotherCertificateOrCodeIsRejected(t *testing.T) {
	f := newFixture(t)
	c := f.mustRequest("Air")
	code := f.approve(c)
	seen, _ := c.proofs(t, code, strings.Repeat("cd", 32))
	wrong, _ := c.proofs(t, "00000000", hubFingerprint)
	for i, proof := range [][]byte{seen, wrong, nil} {
		result, err := f.auth.CompletePairing(ctxBg, c.offer.RequestID, proof)
		if err != nil || result.Accepted || result.AttemptsLeft != maxPairingAttempts-1-i {
			t.Fatalf("attempt %d: %+v %v", i, result, err)
		}
	}
	right, _ := c.proofs(t, code, hubFingerprint)
	if _, err := f.auth.CompletePairing(ctxBg, c.offer.RequestID, right); !errors.Is(err, ErrPairingClosed) {
		t.Fatalf("a fourth attempt: %v", err)
	}
	if state := f.auth.PairingState(c.offer.RequestID); state != PairingFailed {
		t.Fatalf("state %v", state)
	}
	if devices, _ := f.auth.Devices(); len(devices) != 1 {
		t.Fatalf("a device was registered: %+v", devices)
	}
}

func TestPairingRequest_ReapprovalReplacesTheCodeAndKeepsTheAttempts(t *testing.T) {
	f := newFixture(t)
	c := f.mustRequest("Air")
	old, _ := c.proofs(t, f.approve(c), hubFingerprint)
	fresh, _ := c.proofs(t, f.approve(c), hubFingerprint)
	if result, err := f.auth.CompletePairing(ctxBg, c.offer.RequestID, old); err != nil || result.Accepted || result.AttemptsLeft != 2 {
		t.Fatalf("the replaced code: %+v %v", result, err)
	}
	if result, err := f.auth.CompletePairing(ctxBg, c.offer.RequestID, fresh); err != nil || !result.Accepted {
		t.Fatalf("the new code: %+v %v", result, err)
	}
}

func TestPairingRequest_LimitsExpiryAndDenial(t *testing.T) {
	f := newFixture(t)
	first := f.mustRequest("a")
	// 同一把公钥重新请求：只留最新的一个。
	again := *first
	if err := f.request(&again, "a"); err != nil || f.auth.PairingState(first.offer.RequestID) != PairingExpired {
		t.Fatalf("a repeated request: %v", err)
	}
	for range maxOpenPairingRequests - 1 {
		f.mustRequest("b")
	}
	// 满了：拒绝新的，不顶掉已有的。
	if _, err := f.requestPairing("c"); !errors.Is(err, ErrPairingBusy) || f.auth.PairingState(again.offer.RequestID) != PairingPending {
		t.Fatalf("over the limit: %v", err)
	}
	// 拒绝：同一把公钥一段时间内不能再请求，也不能再确认。
	if err := f.auth.DenyPairing(again.offer.RequestID); err != nil {
		t.Fatal(err)
	}
	if err := f.request(&again, "a"); !errors.Is(err, ErrPairingBusy) {
		t.Fatalf("a denied device asked again: %v", err)
	}
	if _, _, err := f.auth.ApprovePairing(store.LocalDeviceID, first.offer.RequestID); !errors.Is(err, ErrPairingClosed) {
		t.Fatalf("approving a closed request: %v", err)
	}
	// 过期。
	pending := f.mustRequest("d")
	code := f.approve(pending)
	f.clock.Advance(5 * time.Minute)
	proof, _ := pending.proofs(t, code, hubFingerprint)
	if _, err := f.auth.CompletePairing(ctxBg, pending.offer.RequestID, proof); !errors.Is(err, ErrPairingClosed) {
		t.Fatalf("an expired code: %v", err)
	}
	f.clock.Advance(pairingRequestsWindow)
	// 频率上限：反复拒绝、换公钥也不能一直弹窗。
	for range maxPairingRequestsRate {
		if err := f.auth.DenyPairing(f.mustRequest("e").offer.RequestID); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := f.requestPairing("e"); !errors.Is(err, ErrPairingBusy) {
		t.Fatalf("over the rate: %v", err)
	}
	f.clock.Advance(pairingRequestsWindow)
	f.mustRequest("e")
}

// 确认它的设备在用掉验证码之前被吊销：验证码作废（与配对码相同，ADR-0026）。
func TestPairingRequest_RevokingTheApproverVoidsTheCode(t *testing.T) {
	f := newFixture(t)
	approver := f.pair(RoleOwner)
	c := f.mustRequest("Air")
	code, _, err := f.auth.ApprovePairing(approver.id, c.offer.RequestID)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.auth.Revoke(ctxBg, approver.id); err != nil {
		t.Fatal(err)
	}
	proof, _ := c.proofs(t, code, hubFingerprint)
	if _, err := f.auth.CompletePairing(ctxBg, c.offer.RequestID, proof); !errors.Is(err, ErrPairingClosed) {
		t.Fatalf("a code approved by a revoked device: %v", err)
	}
	if _, _, err := f.auth.ApprovePairing(approver.id, f.mustRequest("x").offer.RequestID); !errors.Is(err, ErrPermissionDenied) {
		t.Fatalf("a revoked device approved: %v", err)
	}
}

// 与 Swift 一侧共用的向量：两种语言算出同样的字节。
func TestPairingProofs_ConformanceVector(t *testing.T) {
	data, err := os.ReadFile("../../../proto/conformance/pairing/proofs.json")
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		Code, HubFingerprint, DevicePublicKey, RequestID, DeviceNonce, HubNonce, DeviceID string
		Transcript, DeviceProof, HubProof                                                 string
	}
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
	raw := func(s string) []byte {
		b, err := hex.DecodeString(s)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	transcript := pairingTranscript(raw(v.HubFingerprint), raw(v.DevicePublicKey), v.RequestID, raw(v.DeviceNonce), raw(v.HubNonce))
	key, err := pairingKeyFor(v.Code, transcript)
	if err != nil {
		t.Fatal(err)
	}
	for name, pair := range map[string][2]string{
		"transcript":   {hex.EncodeToString(transcript), v.Transcript},
		"device proof": {hex.EncodeToString(pairingProof(key, "device", "")), v.DeviceProof},
		"hub proof":    {hex.EncodeToString(pairingProof(key, "hub", v.DeviceID)), v.HubProof},
	} {
		if pair[0] != pair[1] {
			t.Errorf("%s = %s, want %s", name, pair[0], pair[1])
		}
	}
}
