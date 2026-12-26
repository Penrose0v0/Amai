package auth

import (
	"context"
	"crypto/hmac"
	"crypto/pbkdf2"
	"crypto/sha256"
	"encoding/base32"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"slices"
	"sort"
	"strings"
	"time"
)

// 在新设备上发起的配对（ADR-0027）。协议与证明的算法见 src/proto/amai/v1/pairing.proto。
//
// 与 `amai-hub pair` 的配对码（CreatePairingCode）的区别：那一种由带外通道传递 Hub 的指纹，配对码本身就是凭据；
// 这一种用户只在新设备上输入一个短的验证码，指纹由验证码的证明绑定。验证码 40 位、只在几分钟里有效、最多错三次：
// 猜不中；中间人拿到设备的证明之后离线穷举 40 位、每次 20 万轮 PBKDF2，在有效期内也做不完。

// PairingState 是一个配对请求的状态。
type PairingState int

const (
	PairingPending PairingState = iota + 1
	PairingApproved
	PairingCompleted
	PairingDenied
	PairingExpired
	PairingFailed
)

func (s PairingState) open() bool { return s == PairingPending || s == PairingApproved }

const (
	pairingProtocol         = "amai-pair-v1"
	pairingProofIterations  = 200_000
	pairingCodeLength       = 8
	maxPairingAttempts      = 3
	maxOpenPairingRequests  = 4
	maxPairingRequestsRate  = 10
	pairingRequestsWindow   = 10 * time.Minute
	pairingDeniedQuiet      = 10 * time.Minute
	pairingResultRetention  = 5 * time.Minute
	pairingRequestIDEntropy = 16
)

var (
	// ErrPairingBusy：待处理的请求太多、太频繁，或这把公钥刚被拒绝过。
	ErrPairingBusy = errors.New("auth: too many pairing requests")
	// ErrPairingClosed：请求已经结束（过期、拒绝、完成、次数用完），或不存在。
	ErrPairingClosed = errors.New("auth: the pairing request is closed")
)

// crockford 是验证码的字母表：没有 I、L、O、U，读和输入都不容易混淆。
var crockford = base32.NewEncoding("0123456789ABCDEFGHJKMNPQRSTVWXYZ").WithPadding(base32.NoPadding)

type pairingRequest struct {
	id             string
	name, platform string
	publicKey      []byte
	deviceNonce    []byte
	hubNonce       []byte
	hubFingerprint []byte
	state          PairingState
	created        time.Time
	// expires：没有结束的请求在这时过期；结束之后是不再保留结果的时刻。
	expires time.Time
	// approver 是确认它的设备；那台设备被吊销时，没有用掉的验证码作废。
	approver string
	code     string
	attempts int
}

// PairingRequestInfo 是给 owner 设备看的一个请求。名称与平台是设备自报的，不可信。
type PairingRequestInfo struct {
	ID, Name, Platform     string
	State                  PairingState
	RequestedAt, ExpiresAt time.Time
}

// PairingOffer 是对一个配对请求的答复。
type PairingOffer struct {
	RequestID string
	HubNonce  []byte
	ExpiresIn time.Duration
}

// PairingResult 是出示证明的结果。
type PairingResult struct {
	Accepted     bool
	AttemptsLeft int
	Device       Device
	HubProof     []byte
}

// RequestPairing 记下一台新设备的配对请求。hubFingerprint 是 Hub 证书的指纹（十六进制），绑在证明里。
func (s *Service) RequestPairing(hubFingerprint string, publicKey, deviceNonce []byte, name, platform string) (PairingOffer, error) {
	fingerprint, err := hex.DecodeString(hubFingerprint)
	if err != nil || len(fingerprint) != sha256.Size {
		return PairingOffer{}, errors.New("auth: the hub has no certificate fingerprint")
	}
	if _, err := parsePublicKey(publicKey); err != nil {
		return PairingOffer{}, err
	}
	if len(deviceNonce) != nonceLength {
		return PairingOffer{}, fmt.Errorf("%w: the device nonce must be 32 bytes", ErrInvalidArgument)
	}
	id, err := s.secret(pairingRequestIDEntropy)
	if err != nil {
		return PairingOffer{}, err
	}
	hubNonce := make([]byte, nonceLength)
	if _, err := io.ReadFull(s.random, hubNonce); err != nil {
		return PairingOffer{}, fmt.Errorf("auth: random: %w", err)
	}
	now := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(now)
	if _, ok := s.denied[sha256.Sum256(publicKey)]; ok || len(s.requested) >= maxPairingRequestsRate {
		return PairingOffer{}, ErrPairingBusy
	}
	open := 0
	for key, r := range s.requests {
		if !r.state.open() {
			continue
		}
		if slices.Equal(r.publicKey, publicKey) {
			// 同一台设备重新请求（App 重开、上一次过程中断）：只留最新的一个。
			delete(s.requests, key)
			continue
		}
		open++
	}
	// 满了就拒绝，不顶掉别人的：否则任何人都能用新请求挤掉用户正在处理的那一个。
	if open >= maxOpenPairingRequests {
		return PairingOffer{}, ErrPairingBusy
	}
	s.requested = append(s.requested, now)
	s.requests[id] = &pairingRequest{
		id: id, name: clip(printable(name), maxDeviceNameBytes), platform: clip(printable(platform), maxPlatformBytes),
		publicKey: slices.Clone(publicKey), deviceNonce: slices.Clone(deviceNonce), hubNonce: hubNonce, hubFingerprint: fingerprint,
		state: PairingPending, created: now, expires: now.Add(s.pairingTTL),
	}
	return PairingOffer{RequestID: id, HubNonce: slices.Clone(hubNonce), ExpiresIn: s.pairingTTL}, nil
}

// PairingState 是一个请求现在的状态；不认识的一律是 PairingExpired。
func (s *Service) PairingState(id string) PairingState {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(s.now())
	if r := s.requests[id]; r != nil {
		return r.state
	}
	return PairingExpired
}

// PairingRequests 是最近的请求（含刚结束的），按时间。
func (s *Service) PairingRequests() []PairingRequestInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(s.now())
	out := make([]PairingRequestInfo, 0, len(s.requests))
	for _, r := range s.requests {
		out = append(out, PairingRequestInfo{
			ID: r.id, Name: r.name, Platform: r.platform, State: r.state, RequestedAt: r.created, ExpiresAt: r.expires,
		})
	}
	sort.Slice(out, func(i, j int) bool {
		if !out[i].RequestedAt.Equal(out[j].RequestedAt) {
			return out[i].RequestedAt.Before(out[j].RequestedAt)
		}
		return out[i].ID < out[j].ID
	})
	return out
}

// ApprovePairing 确认一个请求，返回要在新设备上输入的验证码。对已经确认的请求再确认一次会换一个新的验证码。
func (s *Service) ApprovePairing(approver, id string) (code string, expiresIn time.Duration, err error) {
	raw := make([]byte, 5)
	if _, err := io.ReadFull(s.random, raw); err != nil {
		return "", 0, fmt.Errorf("auth: random: %w", err)
	}
	now := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(now)
	if !s.usableLocked(approver) {
		return "", 0, fmt.Errorf("%w: the approving device is unknown or revoked", ErrPermissionDenied)
	}
	r := s.requests[id]
	if r == nil || !r.state.open() {
		return "", 0, ErrPairingClosed
	}
	r.code = crockford.EncodeToString(raw)
	r.approver, r.state, r.expires = approver, PairingApproved, now.Add(s.pairingTTL)
	return r.code[:pairingCodeLength/2] + "-" + r.code[pairingCodeLength/2:], s.pairingTTL, nil
}

// DenyPairing 拒绝一个请求；一段时间内不再接受同一把公钥的请求。
func (s *Service) DenyPairing(id string) error {
	now := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(now)
	r := s.requests[id]
	if r == nil || !r.state.open() {
		return ErrPairingClosed
	}
	r.close(PairingDenied, now)
	s.denied[sha256.Sum256(r.publicKey)] = now
	return nil
}

// close 结束一个请求。结果再留一会儿，供两边的界面显示；验证码立即丢掉。
func (r *pairingRequest) close(state PairingState, now time.Time) {
	r.state, r.code, r.expires = state, "", now.Add(pairingResultRetention)
}

// CompletePairing 核对新设备的证明，对了就登记设备（sensor 与 owner 两种角色，ADR-0026），并给出 Hub 自己的证明。
func (s *Service) CompletePairing(ctx context.Context, id string, proof []byte) (PairingResult, error) {
	s.mu.Lock()
	s.sweepLocked(s.now())
	r := s.requests[id]
	if r == nil || r.state != PairingApproved {
		s.mu.Unlock()
		return PairingResult{}, ErrPairingClosed
	}
	// 先记一次尝试再验证：同时发来的几个请求也不能多试。
	r.attempts++
	if r.attempts > maxPairingAttempts {
		r.close(PairingFailed, s.now())
		s.mu.Unlock()
		return PairingResult{}, nil
	}
	left, code := maxPairingAttempts-r.attempts, r.code
	attempt := *r
	s.mu.Unlock()

	key, err := pairingKeyFor(code, attempt.transcript())
	if err != nil {
		return PairingResult{}, err
	}
	matches := hmac.Equal(proof, pairingProof(key, "device", ""))

	s.mu.Lock()
	// 验证期间请求可能被拒绝、过期、换了验证码，或已经由另一次尝试完成。
	if current := s.requests[id]; current != r || r.state != PairingApproved || r.code != code {
		s.mu.Unlock()
		return PairingResult{}, ErrPairingClosed
	}
	if !matches {
		if left == 0 {
			r.close(PairingFailed, s.now())
		}
		s.mu.Unlock()
		return PairingResult{AttemptsLeft: left}, nil
	}
	r.close(PairingCompleted, s.now())
	s.mu.Unlock()
	device, err := s.register(ctx, attempt.approver, []string{RoleSensor, RoleOwner}, attempt.publicKey, attempt.name, attempt.platform)
	if err != nil {
		s.mu.Lock()
		r.close(PairingFailed, s.now())
		s.mu.Unlock()
		return PairingResult{}, err
	}
	return PairingResult{Accepted: true, Device: device, HubProof: pairingProof(key, "hub", device.ID)}, nil
}

func (r *pairingRequest) transcript() []byte {
	return pairingTranscript(r.hubFingerprint, r.publicKey, r.id, r.deviceNonce, r.hubNonce)
}

func pairingTranscript(hubFingerprint, publicKey []byte, requestID string, deviceNonce, hubNonce []byte) []byte {
	h := sha256.New()
	for _, part := range [][]byte{[]byte(pairingProtocol), hubFingerprint, publicKey, []byte(requestID), deviceNonce, hubNonce} {
		var length [4]byte
		binary.BigEndian.PutUint32(length[:], uint32(len(part)))
		h.Write(length[:])
		h.Write(part)
	}
	return h.Sum(nil)
}

func pairingKeyFor(code string, transcript []byte) ([]byte, error) {
	return pbkdf2.Key(sha256.New, normalizePairingCode(code), transcript, pairingProofIterations, sha256.Size)
}

func pairingProof(key []byte, side, deviceID string) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(pairingProtocol + " " + side))
	if side == "hub" {
		mac.Write([]byte{0})
		mac.Write([]byte(deviceID))
	}
	return mac.Sum(nil)
}

// DevicePairingProofs 是新设备一侧的计算：出示的证明，以及核对 Hub 证明的函数。测试与将来的无界面 Node 用。
func DevicePairingProofs(code string, seenFingerprint, publicKey []byte, requestID string, deviceNonce, hubNonce []byte) (proof []byte, verify func(deviceID string, hubProof []byte) bool, err error) {
	key, err := pairingKeyFor(code, pairingTranscript(seenFingerprint, publicKey, requestID, deviceNonce, hubNonce))
	if err != nil {
		return nil, nil, err
	}
	return pairingProof(key, "device", ""), func(deviceID string, hubProof []byte) bool {
		return hmac.Equal(hubProof, pairingProof(key, "hub", deviceID))
	}, nil
}

// normalizePairingCode：不区分大小写，忽略分隔符与空白，容易看错的字母按 Crockford 的规则对应。
func normalizePairingCode(code string) string {
	return strings.Map(func(r rune) rune {
		switch {
		case r == '-' || r == ' ' || r == '\t' || r == '\n' || r == '\r':
			return -1
		case r >= 'a' && r <= 'z':
			r -= 'a' - 'A'
		}
		switch r {
		case 'O':
			return '0'
		case 'I', 'L':
			return '1'
		}
		return r
	}, code)
}

// printable 去掉控制字符与双向文字的控制符：名称会显示在确认配对的窗口里，不能让它改变那段文字的样子。
func printable(s string) string {
	return strings.TrimSpace(strings.Map(func(r rune) rune {
		switch {
		case r < 0x20, r >= 0x7f && r < 0xa0, r >= 0x200b && r <= 0x200f, r >= 0x2028 && r <= 0x202e, r >= 0x2060 && r <= 0x206f, r == 0xfeff, r == 0xfffd:
			return -1
		}
		return r
	}, s))
}

func (s *Service) sweepPairingRequestsLocked(now time.Time) {
	for id, r := range s.requests {
		if now.Before(r.expires) {
			continue
		}
		if r.state.open() {
			r.close(PairingExpired, now)
		} else {
			delete(s.requests, id)
		}
	}
	s.requested = slices.DeleteFunc(s.requested, func(at time.Time) bool { return now.Sub(at) >= pairingRequestsWindow })
	for key, at := range s.denied {
		if now.Sub(at) >= pairingDeniedQuiet {
			delete(s.denied, key)
		}
	}
}
