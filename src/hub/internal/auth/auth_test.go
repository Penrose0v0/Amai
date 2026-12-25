package auth

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

var ctxBg = context.Background()

// clock 是可拨动的时钟。
type clock struct {
	mu  sync.Mutex
	now time.Time
}

func newClock() *clock { return &clock{now: time.Unix(1_800_000_000, 0).UTC()} }

func (c *clock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *clock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

type fixture struct {
	t     *testing.T
	dir   string
	store *store.Store
	clock *clock
	auth  *Service
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	f := &fixture{t: t, dir: t.TempDir(), clock: newClock()}
	st, err := store.Open(ctxBg, f.dir, store.Options{Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	f.store = st
	f.auth = f.newService(nil)
	return f
}

func (f *fixture) newService(random io.Reader) *Service {
	f.t.Helper()
	s, err := New(ctxBg, f.store, Options{DataDir: f.dir, Now: f.clock.Now, Random: random})
	if err != nil {
		f.t.Fatalf("new auth service: %v", err)
	}
	return s
}

type testDevice struct {
	id  string
	key *ecdsa.PrivateKey
}

func newKey(t *testing.T) *ecdsa.PrivateKey {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return key
}

func publicBytes(t *testing.T, key *ecdsa.PrivateKey) []byte {
	t.Helper()
	raw, err := key.PublicKey.Bytes()
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func (f *fixture) pair(roles ...string) testDevice {
	f.t.Helper()
	if len(roles) == 0 {
		roles = []string{RoleSensor}
	}
	code, _, err := f.auth.CreatePairingCode(store.LocalDeviceID, roles)
	if err != nil {
		f.t.Fatalf("pairing code: %v", err)
	}
	key := newKey(f.t)
	device, err := f.auth.Pair(ctxBg, code, publicBytes(f.t, key), "测试设备", "macos")
	if err != nil {
		f.t.Fatalf("pair: %v", err)
	}
	return testDevice{id: device.ID, key: key}
}

func sign(t *testing.T, key *ecdsa.PrivateKey, nonce []byte) []byte {
	t.Helper()
	digest := sha256.Sum256(nonce)
	sig, err := ecdsa.SignASN1(rand.Reader, key, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	return sig
}

func (f *fixture) login(d testDevice) string {
	f.t.Helper()
	nonce, err := f.auth.CreateChallenge(d.id)
	if err != nil {
		f.t.Fatal(err)
	}
	token, ttl, err := f.auth.Login(ctxBg, d.id, nonce, sign(f.t, d.key, nonce))
	if err != nil {
		f.t.Fatalf("login: %v", err)
	}
	if ttl <= 0 || token == "" {
		f.t.Fatalf("login returned token %q ttl %v", token, ttl)
	}
	return token
}

func expectIs(t *testing.T, err, target error) {
	t.Helper()
	if !errors.Is(err, target) {
		t.Fatalf("got error %v, want %v", err, target)
	}
}

var tcpPeer = Peer{}

func localPeer() Peer { return Peer{Unix: true, UIDKnown: true, UID: uint32(os.Getuid())} }

// MARK: Hub 身份

func TestIdentity_IsCreatedOnceAndReloadedWithTheSameFingerprint(t *testing.T) {
	dir := t.TempDir()
	now := time.Unix(1_800_000_000, 0)
	first, err := LoadOrCreateIdentity(dir, now)
	if err != nil {
		t.Fatal(err)
	}
	if len(first.Fingerprint) != 64 {
		t.Fatalf("fingerprint %q", first.Fingerprint)
	}
	sum := sha256.Sum256(first.Certificate.Certificate[0])
	if got := strings.ToLower(first.Fingerprint); got != hexOf(sum[:]) {
		t.Fatalf("fingerprint is not the SHA-256 of the certificate DER")
	}
	if key, ok := first.Certificate.PrivateKey.(*ecdsa.PrivateKey); !ok || key.Curve != elliptic.P256() {
		t.Fatal("hub key is not P-256")
	}
	if runtime.GOOS != "windows" {
		info, err := os.Stat(filepath.Join(dir, IdentityDirName, hubKeyFileName))
		if err != nil {
			t.Fatal(err)
		}
		if info.Mode().Perm() != 0o600 {
			t.Fatalf("hub key mode %v, want 0600", info.Mode().Perm())
		}
	}
	second, err := LoadOrCreateIdentity(dir, now.Add(time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	if second.Fingerprint != first.Fingerprint {
		t.Fatal("reloading produced a different identity")
	}
	// 私钥文件的权限被放宽过：载入时收紧回 0600。
	if runtime.GOOS != "windows" {
		keyPath := filepath.Join(dir, IdentityDirName, hubKeyFileName)
		if err := os.Chmod(keyPath, 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := LoadOrCreateIdentity(dir, now); err != nil {
			t.Fatal(err)
		}
		if info, err := os.Stat(keyPath); err != nil || info.Mode().Perm() != 0o600 {
			t.Fatalf("hub key mode after reload: %v %v", info.Mode().Perm(), err)
		}
	}
}

func hexOf(b []byte) string {
	const digits = "0123456789abcdef"
	out := make([]byte, 0, len(b)*2)
	for _, v := range b {
		out = append(out, digits[v>>4], digits[v&15])
	}
	return string(out)
}

// 只剩一个文件、或文件坏了：报错，不悄悄换一个身份。
func TestIdentity_AnIncompleteOrDamagedIdentityIsAnErrorNotARegeneration(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	t.Run("certificate missing", func(t *testing.T) {
		dir := t.TempDir()
		if _, err := LoadOrCreateIdentity(dir, now); err != nil {
			t.Fatal(err)
		}
		if err := os.Remove(filepath.Join(dir, IdentityDirName, hubCertFileName)); err != nil {
			t.Fatal(err)
		}
		if _, err := LoadOrCreateIdentity(dir, now); err == nil {
			t.Fatal("expected an error")
		}
		if _, err := os.Stat(filepath.Join(dir, IdentityDirName, hubCertFileName)); err == nil {
			t.Fatal("a new certificate was written")
		}
	})
	t.Run("key damaged", func(t *testing.T) {
		dir := t.TempDir()
		if _, err := LoadOrCreateIdentity(dir, now); err != nil {
			t.Fatal(err)
		}
		keyPath := filepath.Join(dir, IdentityDirName, hubKeyFileName)
		if err := os.WriteFile(keyPath, []byte("not a key"), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := LoadOrCreateIdentity(dir, now); err == nil {
			t.Fatal("expected an error")
		}
		data, _ := os.ReadFile(keyPath)
		if string(data) != "not a key" {
			t.Fatal("the damaged key file was overwritten")
		}
	})
}

// MARK: 配对

func TestPairing_ACodeWorksExactlyOnce(t *testing.T) {
	f := newFixture(t)
	code, _, err := f.auth.CreatePairingCode(store.LocalDeviceID, []string{RoleSensor, RoleOwner})
	if err != nil {
		t.Fatal(err)
	}
	if len(strings.ReplaceAll(code, "-", "")) != 20 {
		t.Fatalf("pairing code %q does not carry 100 bits", code)
	}
	key := newKey(t)
	// 手输时大小写与分隔符不敏感。
	device, err := f.auth.Pair(ctxBg, strings.ToLower(strings.ReplaceAll(code, "-", " ")), publicBytes(t, key), "MacBook", "macos")
	if err != nil {
		t.Fatalf("pair: %v", err)
	}
	if !device.HasRole(RoleSensor) || !device.HasRole(RoleOwner) || !strings.HasPrefix(device.ID, "dev-") {
		t.Fatalf("device %+v", device)
	}
	_, err = f.auth.Pair(ctxBg, code, publicBytes(t, newKey(t)), "second", "macos")
	expectIs(t, err, ErrPermissionDenied)

	// 设备进了存储层的设备表，带公钥与指纹。
	stored, err := f.store.Devices(ctxBg)
	if err != nil {
		t.Fatal(err)
	}
	var found *store.Device
	for i := range stored {
		if stored[i].ID == device.ID {
			found = &stored[i]
		}
	}
	if found == nil || !bytes.Equal(found.PublicKey, publicBytes(t, key)) || len(found.KeyFingerprint) != 64 {
		t.Fatalf("stored device %+v", found)
	}
}

func TestPairing_WrongExpiredAndBurntCodesAreRejected(t *testing.T) {
	f := newFixture(t)
	key := publicBytes(t, newKey(t))

	_, err := f.auth.Pair(ctxBg, "AAAAA-AAAAA-AAAAA-AAAAA", key, "x", "macos")
	expectIs(t, err, ErrPermissionDenied)
	_, err = f.auth.Pair(ctxBg, "", key, "x", "macos")
	expectIs(t, err, ErrPermissionDenied)

	code, expires, _ := f.auth.CreatePairingCode(store.LocalDeviceID, []string{RoleSensor})
	if got := expires.Sub(f.clock.Now()); got <= 0 || got > 10*time.Minute {
		t.Fatalf("pairing code lifetime %v", got)
	}
	f.clock.Advance(6 * time.Minute)
	_, err = f.auth.Pair(ctxBg, code, key, "x", "macos")
	expectIs(t, err, ErrPermissionDenied)

	// 出示了有效的配对码而公钥不合法：配对码同样作废。
	code, _, _ = f.auth.CreatePairingCode(store.LocalDeviceID, []string{RoleSensor})
	_, err = f.auth.Pair(ctxBg, code, []byte{4, 1, 2, 3}, "x", "macos")
	expectIs(t, err, ErrInvalidArgument)
	_, err = f.auth.Pair(ctxBg, code, key, "x", "macos")
	expectIs(t, err, ErrPermissionDenied)

	// 不在曲线上的点。
	code, _, _ = f.auth.CreatePairingCode(store.LocalDeviceID, []string{RoleSensor})
	bad := bytes.Clone(key)
	bad[64] ^= 1
	_, err = f.auth.Pair(ctxBg, code, bad, "x", "macos")
	expectIs(t, err, ErrInvalidArgument)

	_, _, err = f.auth.CreatePairingCode(store.LocalDeviceID, []string{"admin"})
	expectIs(t, err, ErrInvalidArgument)
	_, _, err = f.auth.CreatePairingCode(store.LocalDeviceID, nil)
	expectIs(t, err, ErrInvalidArgument)
}

func TestPairing_OutstandingCodesAreBounded(t *testing.T) {
	f := newFixture(t)
	var codes []string
	for i := 0; i < maxPairingCodes+3; i++ {
		code, _, err := f.auth.CreatePairingCode(store.LocalDeviceID, []string{RoleSensor})
		if err != nil {
			t.Fatal(err)
		}
		codes = append(codes, code)
		f.clock.Advance(time.Second)
	}
	// 最早的三个被挤掉了，最新的仍然有效。
	_, err := f.auth.Pair(ctxBg, codes[0], publicBytes(t, newKey(t)), "x", "macos")
	expectIs(t, err, ErrPermissionDenied)
	if _, err := f.auth.Pair(ctxBg, codes[len(codes)-1], publicBytes(t, newKey(t)), "x", "macos"); err != nil {
		t.Fatalf("newest code: %v", err)
	}
}

// MARK: 挑战与登录

func TestLogin_SignedNonceYieldsATokenAndTheNonceCannotBeReplayed(t *testing.T) {
	f := newFixture(t)
	d := f.pair(RoleSensor)
	nonce, err := f.auth.CreateChallenge(d.id)
	if err != nil {
		t.Fatal(err)
	}
	signature := sign(t, d.key, nonce)
	token, _, err := f.auth.Login(ctxBg, d.id, nonce, signature)
	if err != nil {
		t.Fatalf("login: %v", err)
	}
	caller, err := f.auth.Authenticate(token, tcpPeer)
	if err != nil {
		t.Fatalf("authenticate: %v", err)
	}
	if caller.Device.ID != d.id || caller.Device.Local {
		t.Fatalf("caller %+v", caller)
	}
	// 重放同一个 nonce 与签名。
	_, _, err = f.auth.Login(ctxBg, d.id, nonce, signature)
	expectIs(t, err, ErrUnauthenticated)
}

func TestLogin_BadSignaturesAndForeignNoncesAreRejectedAndBurnTheNonce(t *testing.T) {
	f := newFixture(t)
	d, other := f.pair(RoleSensor), f.pair(RoleSensor)

	// 别的密钥签的。
	nonce, _ := f.auth.CreateChallenge(d.id)
	_, _, err := f.auth.Login(ctxBg, d.id, nonce, sign(t, other.key, nonce))
	expectIs(t, err, ErrUnauthenticated)
	// 这个 nonce 已经被出示过：换成正确的签名也不行。
	_, _, err = f.auth.Login(ctxBg, d.id, nonce, sign(t, d.key, nonce))
	expectIs(t, err, ErrUnauthenticated)

	// 被篡改的签名。
	nonce, _ = f.auth.CreateChallenge(d.id)
	tampered := sign(t, d.key, nonce)
	tampered[len(tampered)-1] ^= 0x01
	_, _, err = f.auth.Login(ctxBg, d.id, nonce, tampered)
	expectIs(t, err, ErrUnauthenticated)

	// 给 A 的 nonce 被 B 拿去用。
	nonce, _ = f.auth.CreateChallenge(d.id)
	_, _, err = f.auth.Login(ctxBg, other.id, nonce, sign(t, other.key, nonce))
	expectIs(t, err, ErrUnauthenticated)

	// 自己编的 nonce。
	made := bytes.Repeat([]byte{7}, nonceLength)
	_, _, err = f.auth.Login(ctxBg, d.id, made, sign(t, d.key, made))
	expectIs(t, err, ErrUnauthenticated)

	// 过期的 nonce。
	nonce, _ = f.auth.CreateChallenge(d.id)
	f.clock.Advance(2 * time.Minute)
	_, _, err = f.auth.Login(ctxBg, d.id, nonce, sign(t, d.key, nonce))
	expectIs(t, err, ErrUnauthenticated)

	// 空签名、空 nonce。
	nonce, _ = f.auth.CreateChallenge(d.id)
	_, _, err = f.auth.Login(ctxBg, d.id, nonce, nil)
	expectIs(t, err, ErrUnauthenticated)
	_, _, err = f.auth.Login(ctxBg, d.id, nil, nil)
	expectIs(t, err, ErrUnauthenticated)
}

func TestLogin_ChallengesPerDeviceAreBoundedAndUnknownDevicesHoldNone(t *testing.T) {
	f := newFixture(t)
	d := f.pair(RoleSensor)
	var nonces [][]byte
	for i := 0; i < maxNoncesPerDevice+2; i++ {
		nonce, err := f.auth.CreateChallenge(d.id)
		if err != nil {
			t.Fatal(err)
		}
		nonces = append(nonces, nonce)
		f.clock.Advance(time.Millisecond)
	}
	_, _, err := f.auth.Login(ctxBg, d.id, nonces[0], sign(t, d.key, nonces[0]))
	expectIs(t, err, ErrUnauthenticated)
	last := nonces[len(nonces)-1]
	if _, _, err := f.auth.Login(ctxBg, d.id, last, sign(t, d.key, last)); err != nil {
		t.Fatalf("newest challenge: %v", err)
	}

	// 不存在的设备也拿到一个 nonce（不透露存在与否），但不占表。
	for i := 0; i < 1000; i++ {
		nonce, err := f.auth.CreateChallenge("dev-does-not-exist")
		if err != nil || len(nonce) != nonceLength {
			t.Fatalf("challenge for an unknown device: %v %d", err, len(nonce))
		}
	}
	f.auth.mu.Lock()
	held := len(f.auth.nonces)
	f.auth.mu.Unlock()
	if held != maxNoncesPerDevice-1 {
		t.Fatalf("%d challenges held, want %d", held, maxNoncesPerDevice-1)
	}
}

func TestTokens_ExpireAndAreBoundedPerDevice(t *testing.T) {
	f := newFixture(t)
	d := f.pair(RoleSensor)
	token := f.login(d)
	if _, err := f.auth.Authenticate(token, tcpPeer); err != nil {
		t.Fatal(err)
	}
	f.clock.Advance(16 * time.Minute)
	_, err := f.auth.Authenticate(token, tcpPeer)
	expectIs(t, err, ErrUnauthenticated)

	var tokens []string
	for i := 0; i < maxTokensPerDevice+1; i++ {
		tokens = append(tokens, f.login(d))
		f.clock.Advance(time.Millisecond)
	}
	_, err = f.auth.Authenticate(tokens[0], tcpPeer)
	expectIs(t, err, ErrUnauthenticated)
	if _, err := f.auth.Authenticate(tokens[len(tokens)-1], tcpPeer); err != nil {
		t.Fatal(err)
	}
	_, err = f.auth.Authenticate("", tcpPeer)
	expectIs(t, err, ErrUnauthenticated)
	_, err = f.auth.Authenticate("not-a-token", tcpPeer)
	expectIs(t, err, ErrUnauthenticated)
}

func TestRevocation_TakesEffectImmediately(t *testing.T) {
	f := newFixture(t)
	d, other := f.pair(RoleSensor, RoleOwner), f.pair(RoleSensor)
	token, otherToken := f.login(d), f.login(other)
	pending, _ := f.auth.CreateChallenge(d.id)

	if err := f.auth.Revoke(ctxBg, d.id); err != nil {
		t.Fatal(err)
	}
	_, err := f.auth.Authenticate(token, tcpPeer)
	expectIs(t, err, ErrUnauthenticated)
	// 吊销前取的挑战不能再用，之后也取不到有效的挑战。
	_, _, err = f.auth.Login(ctxBg, d.id, pending, sign(t, d.key, pending))
	expectIs(t, err, ErrUnauthenticated)
	nonce, _ := f.auth.CreateChallenge(d.id)
	_, _, err = f.auth.Login(ctxBg, d.id, nonce, sign(t, d.key, nonce))
	expectIs(t, err, ErrUnauthenticated)
	// 别的设备不受影响。
	if _, err := f.auth.Authenticate(otherToken, tcpPeer); err != nil {
		t.Fatal(err)
	}
	// 重启之后仍然是吊销的。
	restarted := f.newService(nil)
	nonce, _ = restarted.CreateChallenge(d.id)
	_, _, err = restarted.Login(ctxBg, d.id, nonce, sign(t, d.key, nonce))
	expectIs(t, err, ErrUnauthenticated)
	_, revoked := restarted.Devices()
	if !revoked[d.id] || revoked[other.id] {
		t.Fatalf("revoked set %v", revoked)
	}
}

// Hub 重启：令牌失效，设备不需要重新配对，重新登录即可。
func TestRestart_TokensAreForgottenButDevicesCanLogInAgain(t *testing.T) {
	f := newFixture(t)
	d := f.pair(RoleSensor)
	token := f.login(d)
	restarted := f.newService(nil)
	_, err := restarted.Authenticate(token, tcpPeer)
	expectIs(t, err, ErrUnauthenticated)
	nonce, _ := restarted.CreateChallenge(d.id)
	if _, _, err := restarted.Login(ctxBg, d.id, nonce, sign(t, d.key, nonce)); err != nil {
		t.Fatalf("login after restart: %v", err)
	}
}

// MARK: 访问主体

func TestPrincipal_ComesFromTheDeviceRoles(t *testing.T) {
	f := newFixture(t)
	sensor, owner := f.pair(RoleSensor), f.pair(RoleSensor, RoleOwner)
	caller, err := f.auth.Authenticate(f.login(sensor), tcpPeer)
	if err != nil {
		t.Fatal(err)
	}
	if caller.HasPrincipal || caller.Principal.IsValid() {
		t.Fatalf("a sensor-only device got a principal: %+v", caller.Principal)
	}
	caller, err = f.auth.Authenticate(f.login(owner), tcpPeer)
	if err != nil {
		t.Fatal(err)
	}
	if !caller.HasPrincipal || !caller.Principal.IsOwner() {
		t.Fatalf("an owner device got principal %+v", caller.Principal)
	}
	ctx := WithCaller(ctxBg, caller)
	got, ok := CallerFrom(ctx)
	if !ok || got.Device.ID != owner.id {
		t.Fatalf("caller from context: %+v %v", got, ok)
	}
	if _, ok := CallerFrom(ctxBg); ok {
		t.Fatal("an unauthenticated context has a caller")
	}
}

// MARK: 同机

func TestLocalToken_IsAcceptedOnlyOnTheLocalSocketFromTheSameUser(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("peer credentials are not implemented on windows")
	}
	f := newFixture(t)
	token, err := ReadLocalToken(f.dir)
	if err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(f.auth.LocalTokenPath())
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("local token mode %v, want 0600", info.Mode().Perm())
	}

	caller, err := f.auth.Authenticate(token, localPeer())
	if err != nil {
		t.Fatalf("local token on the local socket: %v", err)
	}
	if caller.Device.ID != store.LocalDeviceID || !caller.Device.Local ||
		!caller.Device.HasRole(RoleSensor) || !caller.Device.HasRole(RoleOwner) || !caller.Principal.IsOwner() {
		t.Fatalf("local caller %+v", caller)
	}

	// TCP 上：值是对的也拒绝。
	_, err = f.auth.Authenticate(token, tcpPeer)
	expectIs(t, err, ErrPermissionDenied)
	// Unix socket 上，但对端是别的用户。
	_, err = f.auth.Authenticate(token, Peer{Unix: true, UIDKnown: true, UID: uint32(os.Getuid()) + 1})
	expectIs(t, err, ErrPermissionDenied)
	// Unix socket 上，取不到对端凭据。
	_, err = f.auth.Authenticate(token, Peer{Unix: true})
	expectIs(t, err, ErrPermissionDenied)
	// 同一用户，但值不对。
	_, err = f.auth.Authenticate(localTokenPrefix+"wrong", localPeer())
	expectIs(t, err, ErrUnauthenticated)

	// 重启换一个新的本地令牌；旧的失效。
	restarted := f.newService(nil)
	_, err = restarted.Authenticate(token, localPeer())
	expectIs(t, err, ErrUnauthenticated)
	fresh, _ := ReadLocalToken(f.dir)
	if fresh == token {
		t.Fatal("the local token did not change across restarts")
	}
	if _, err := restarted.Authenticate(fresh, localPeer()); err != nil {
		t.Fatal(err)
	}
}

func TestLocalToken_ARevokedLocalDeviceIsRefused(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("peer credentials are not implemented on windows")
	}
	f := newFixture(t)
	token, _ := ReadLocalToken(f.dir)
	if err := f.auth.Revoke(ctxBg, store.LocalDeviceID); err != nil {
		t.Fatal(err)
	}
	_, err := f.auth.Authenticate(token, localPeer())
	expectIs(t, err, ErrUnauthenticated)
}

// 真实的 Unix socket：服务端取到的对端用户就是当前用户；TCP 连接没有对端用户。
func TestPeer_CredentialsOfARealUnixSocket(t *testing.T) {
	if runtime.GOOS != "darwin" && runtime.GOOS != "linux" {
		t.Skip("peer credentials are implemented on darwin and linux")
	}
	dir, err := os.MkdirTemp("/tmp", "amai-auth-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	listener, err := net.Listen("unix", filepath.Join(dir, "s"))
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	accepted := make(chan Peer, 1)
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		accepted <- PeerOf(conn)
	}()
	conn, err := net.Dial("unix", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	peer := <-accepted
	if !peer.Unix || !peer.UIDKnown || peer.UID != uint32(os.Getuid()) || !peer.SameUser() {
		t.Fatalf("peer %+v", peer)
	}

	tcp, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer tcp.Close()
	go func() {
		conn, err := tcp.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		accepted <- PeerOf(conn)
	}()
	client, err := net.Dial("tcp", tcp.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if peer := <-accepted; peer.Unix || peer.SameUser() {
		t.Fatalf("tcp peer %+v", peer)
	}
}

// MARK: 跨语言向量

type loginVector struct {
	Name      string `json:"name"`
	PublicKey string `json:"public_key"`
	Nonce     string `json:"nonce"`
	Signature string `json:"signature"`
	Valid     bool   `json:"valid"`
}

// fixedRandom 先给出预定的字节（向量里的 nonce），用完之后回到真随机。
type fixedRandom struct{ fixed []byte }

func (r *fixedRandom) Read(p []byte) (int, error) {
	if len(r.fixed) > 0 {
		n := copy(p, r.fixed)
		r.fixed = r.fixed[n:]
		return n, nil
	}
	return rand.Read(p)
}

// Swift CryptoKit 生成的公钥、nonce 与签名（testdata/spec/auth/p256-login.jsonl）经完整的配对与登录路径校验：
// X9.63 公钥被接受并持久化，DER 签名被 ecdsa.VerifyASN1 接受；反例被拒绝。
func TestSwiftVectors_CryptoKitSignaturesVerifyThroughPairAndLogin(t *testing.T) {
	file, err := os.Open(filepath.Join("..", "..", "testdata", "spec", "auth", "p256-login.jsonl"))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	valid, invalid := 0, 0
	scanner := bufio.NewScanner(file)
	for scanner.Scan() {
		var v loginVector
		if err := json.Unmarshal(scanner.Bytes(), &v); err != nil {
			t.Fatal(err)
		}
		public, _ := base64.StdEncoding.DecodeString(v.PublicKey)
		nonce, _ := base64.StdEncoding.DecodeString(v.Nonce)
		signature, _ := base64.StdEncoding.DecodeString(v.Signature)
		if len(public) != PublicKeyLength || len(nonce) != nonceLength || len(signature) == 0 {
			t.Fatalf("%s: malformed vector", v.Name)
		}
		f := newFixture(t)
		code, _, _ := f.auth.CreatePairingCode(store.LocalDeviceID, []string{RoleSensor})
		device, err := f.auth.Pair(ctxBg, code, public, v.Name, "macos")
		if err != nil {
			t.Fatalf("%s: pair: %v", v.Name, err)
		}
		// 让 Hub 发出的挑战正好是向量里的 nonce；设备表从存储层重新载入，公钥走了一遍持久化。
		service := f.newService(&fixedRandom{})
		service.random = &fixedRandom{fixed: bytes.Clone(nonce)}
		issued, err := service.CreateChallenge(device.ID)
		if err != nil || !bytes.Equal(issued, nonce) {
			t.Fatalf("%s: challenge was not the vector's nonce", v.Name)
		}
		_, _, err = service.Login(ctxBg, device.ID, nonce, signature)
		if v.Valid {
			valid++
			if err != nil {
				t.Errorf("%s: a valid CryptoKit signature was rejected: %v", v.Name, err)
			}
		} else {
			invalid++
			if !errors.Is(err, ErrUnauthenticated) {
				t.Errorf("%s: got %v, want unauthenticated", v.Name, err)
			}
		}
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	if valid < 3 || invalid < 3 {
		t.Fatalf("vectors: %d valid, %d invalid", valid, invalid)
	}
}

// 并发：登录、认证、吊销交错进行，不出现数据竞争（-race）。
func TestConcurrency_LoginAuthenticateAndRevokeInterleave(t *testing.T) {
	f := newFixture(t)
	devices := make([]testDevice, 6)
	for i := range devices {
		devices[i] = f.pair(RoleSensor)
	}
	var wg sync.WaitGroup
	for i, d := range devices {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for n := 0; n < 20; n++ {
				nonce, err := f.auth.CreateChallenge(d.id)
				if err != nil {
					t.Error(err)
					return
				}
				token, _, err := f.auth.Login(ctxBg, d.id, nonce, sign(t, d.key, nonce))
				if i%2 == 1 && n == 10 {
					if err := f.auth.Revoke(ctxBg, d.id); err != nil {
						t.Error(err)
					}
					continue
				}
				if err != nil {
					continue
				}
				_, _ = f.auth.Authenticate(token, tcpPeer)
			}
		}()
	}
	wg.Wait()
	for i, d := range devices {
		nonce, _ := f.auth.CreateChallenge(d.id)
		_, _, err := f.auth.Login(ctxBg, d.id, nonce, sign(t, d.key, nonce))
		if i%2 == 1 {
			expectIs(t, err, ErrUnauthenticated)
		} else if err != nil {
			t.Fatalf("device %d: %v", i, err)
		}
	}
}
