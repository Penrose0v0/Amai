package auth

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base32"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 角色（docs/host-client-architecture.md §5.4）。一台设备可以同时有两种。
const (
	// RoleSensor：只能上报与读自己的同步状态。没有读取主体。
	RoleSensor = "sensor"
	// RoleOwner：界面，可读写全部。对应 domain.Owner()。
	RoleOwner = "owner"
)

// 错误类别。传输层据此映射到 Connect 的错误码；文字里不含任何请求内容。
var (
	// ErrUnauthenticated：没有令牌、令牌无效或过期、挑战或签名不对、设备未知或已吊销。
	ErrUnauthenticated = errors.New("auth: unauthenticated")
	// ErrPermissionDenied：身份成立但不允许（配对码不对、本地令牌出现在 Unix socket 之外、角色不够）。
	ErrPermissionDenied = errors.New("auth: permission denied")
	// ErrInvalidArgument：请求本身不合法（公钥格式、角色名）。
	ErrInvalidArgument = errors.New("auth: invalid argument")
	// ErrUnknownDevice：要改的设备不存在或已吊销（GrantRoles）。
	ErrUnknownDevice = errors.New("auth: unknown device")
)

const (
	// LocalTokenFileName 是数据目录里本地引导令牌的文件名（权限 0600）。
	LocalTokenFileName = "local-token"
	// localTokenPrefix 让本地令牌一眼可辨：它出现在 Unix socket 之外时明确拒绝，而不是当成一个未知的令牌。
	localTokenPrefix = "amai-local."

	// PublicKeyLength 是 X9.63 未压缩格式的 P-256 公钥的字节数。
	PublicKeyLength = 65
	nonceLength     = 32

	maxPairingCodes    = 8
	maxNoncesPerDevice = 4
	maxTokensPerDevice = 8
	maxDeviceNameBytes = 128
	maxPlatformBytes   = 32
)

// DeviceStore 是这个包用到的存储接口（*store.Store 满足它）。
type DeviceStore interface {
	RegisterDevice(ctx context.Context, d store.Device, now time.Time) error
	RevokeDevice(ctx context.Context, id string, now time.Time) error
	TouchDevice(ctx context.Context, id string, now time.Time) error
	SetDeviceRoles(ctx context.Context, id string, roles []string) error
	Devices(ctx context.Context) ([]store.Device, error)
}

// Device 是认证得出的设备。
type Device struct {
	ID       string
	Name     string
	Platform string
	Roles    []string
	// Local：同机自动登记的本机设备（经 Unix socket 与本地令牌认证）。
	Local bool
}

// HasRole 报告设备是否有这个角色。
func (d Device) HasRole(role string) bool { return slices.Contains(d.Roles, role) }

// Principal 由设备的角色得出访问主体：owner 角色的设备是用户本人；只有 sensor 角色的设备没有读取主体。
func (d Device) Principal() (domain.Principal, bool) {
	if d.HasRole(RoleOwner) {
		return domain.Owner(), true
	}
	return domain.Principal{}, false
}

// Caller 是一次请求的调用方：认证得出的设备与访问主体。请求体里的任何身份声明都不进入这里。
type Caller struct {
	Device Device
	// Principal 是读取用的访问主体；HasPrincipal 为 false 时是零值（存储层对零值主体一律拒绝）。
	Principal    domain.Principal
	HasPrincipal bool
}

type callerKey struct{}

// WithCaller 把调用方放进 context。只有传输层的认证拦截器调用它。
func WithCaller(ctx context.Context, c Caller) context.Context {
	return context.WithValue(ctx, callerKey{}, c)
}

// CallerFrom 取出调用方；没有经过认证的 context 返回 false。
func CallerFrom(ctx context.Context) (Caller, bool) {
	c, ok := ctx.Value(callerKey{}).(Caller)
	return c, ok
}

// Options 是认证服务的选项。零值可用（除 DataDir 外）。
type Options struct {
	// DataDir：本地引导令牌写在这里。为空时不启用本地令牌。
	DataDir string
	// Now 是可注入的时钟；为 nil 时用 time.Now。
	Now func() time.Time
	// Random 是随机源；为 nil 时用 crypto/rand。
	Random io.Reader
	// TokenTTL：访问令牌的有效期，默认 15 分钟。NonceTTL：挑战的有效期，默认 60 秒。PairingTTL：配对码的有效期，默认 5 分钟。
	TokenTTL   time.Duration
	NonceTTL   time.Duration
	PairingTTL time.Duration
}

type deviceRecord struct {
	device  Device
	key     *ecdsa.PublicKey
	revoked bool
	// alive 在设备被吊销时结束：正在处理的请求与已经打开的流据此中止（Alive）。
	alive context.Context
	end   context.CancelFunc
}

func newRecord(device Device, key *ecdsa.PublicKey, revoked bool) *deviceRecord {
	r := &deviceRecord{device: device, key: key}
	r.alive, r.end = context.WithCancel(context.Background())
	if revoked {
		r.revoke()
	}
	return r
}

func (r *deviceRecord) revoke() {
	r.revoked = true
	r.end()
}

type pairingCode struct {
	// issuer 是签发它的设备：那台设备被吊销时，它签发的配对码一起作废。
	issuer  string
	roles   []string
	expires time.Time
	created time.Time
}

type challenge struct {
	deviceID string
	expires  time.Time
	created  time.Time
}

type session struct {
	deviceID string
	expires  time.Time
	created  time.Time
}

// Service 是认证服务。并发安全。配对码、挑战与令牌只在内存里：Hub 重启后全部失效，Node 重新登录即可。
type Service struct {
	store  DeviceStore
	now    func() time.Time
	random io.Reader

	tokenTTL, nonceTTL, pairingTTL time.Duration

	// deviceMu 让对设备表的修改（配对、补角色、吊销）逐个进行：写库与更新内存是一体的，而写库时不占着 mu。
	deviceMu sync.Mutex
	mu       sync.Mutex
	devices  map[string]*deviceRecord
	// pairing、nonces、tokens 的键都是秘密值的 SHA-256：内存里不留明文。
	pairing map[[32]byte]pairingCode
	// requests：在新设备上发起的配对请求（pairing_requests.go），键是请求标识。
	requests map[string]*pairingRequest
	// requested 是最近一段时间里收到请求的时刻，denied 是最近被拒绝的公钥：限制弹窗的频率。
	requested []time.Time
	denied    map[[32]byte]time.Time
	nonces    map[[32]byte]challenge
	tokens    map[[32]byte]session
	// localToken 是本地引导令牌的 SHA-256；没有启用时为 nil。
	localToken     []byte
	localTokenPath string
}

// New 载入设备表，并（给了 DataDir 时）生成本次运行的本地引导令牌、登记本机设备。
func New(ctx context.Context, st DeviceStore, opts Options) (*Service, error) {
	s := &Service{
		store: st, now: opts.Now, random: opts.Random,
		tokenTTL: opts.TokenTTL, nonceTTL: opts.NonceTTL, pairingTTL: opts.PairingTTL,
		devices:  map[string]*deviceRecord{},
		pairing:  map[[32]byte]pairingCode{},
		requests: map[string]*pairingRequest{},
		denied:   map[[32]byte]time.Time{},
		nonces:   map[[32]byte]challenge{},
		tokens:   map[[32]byte]session{},
	}
	if s.now == nil {
		s.now = time.Now
	}
	if s.random == nil {
		s.random = rand.Reader
	}
	if s.tokenTTL <= 0 {
		s.tokenTTL = 15 * time.Minute
	}
	if s.nonceTTL <= 0 {
		s.nonceTTL = time.Minute
	}
	if s.pairingTTL <= 0 {
		s.pairingTTL = 5 * time.Minute
	}
	if opts.DataDir != "" {
		// 本机设备：同机的 Node 不需要配对。沿用存储层固定的 local 设备（接管来的数据也归在它名下），补全平台。
		name, _ := os.Hostname()
		if name == "" {
			name = store.LocalDeviceID
		}
		if err := st.RegisterDevice(ctx, store.Device{
			ID: store.LocalDeviceID, Name: clip(name, maxDeviceNameBytes), Platform: runtime.GOOS, Roles: []string{RoleSensor, RoleOwner},
		}, s.now()); err != nil {
			return nil, fmt.Errorf("auth: register the local device: %w", err)
		}
		token, err := s.secret(32)
		if err != nil {
			return nil, err
		}
		token = localTokenPrefix + token
		s.localTokenPath = filepath.Join(opts.DataDir, LocalTokenFileName)
		if err := writeSecretFile(s.localTokenPath, []byte(token+"\n")); err != nil {
			return nil, fmt.Errorf("auth: write the local token: %w", err)
		}
		sum := sha256.Sum256([]byte(token))
		s.localToken = sum[:]
	}
	if err := s.reload(ctx); err != nil {
		return nil, err
	}
	return s, nil
}

// reload 从存储层重新载入设备表。
func (s *Service) reload(ctx context.Context) error {
	stored, err := s.store.Devices(ctx)
	if err != nil {
		return fmt.Errorf("auth: load devices: %w", err)
	}
	devices := make(map[string]*deviceRecord, len(stored))
	for _, d := range stored {
		record := newRecord(
			Device{ID: d.ID, Name: d.Name, Platform: d.Platform, Roles: slices.Clone(d.Roles), Local: d.ID == store.LocalDeviceID},
			nil, d.RevokedAt != nil,
		)
		if len(d.PublicKey) > 0 {
			// 读不出来的公钥：这台设备无法登录，但不妨碍其他设备。
			if key, err := parsePublicKey(d.PublicKey); err == nil {
				record.key = key
			}
		}
		devices[d.ID] = record
	}
	s.mu.Lock()
	s.devices = devices
	s.mu.Unlock()
	return nil
}

// LocalTokenPath 返回本地引导令牌文件的路径；没有启用时为空。
func (s *Service) LocalTokenPath() string { return s.localTokenPath }

// Devices 返回全部设备（含已吊销的），按标识。
func (s *Service) Devices() (devices []Device, revoked map[string]bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	revoked = map[string]bool{}
	for _, r := range s.devices {
		devices = append(devices, r.device)
		if r.revoked {
			revoked[r.device.ID] = true
		}
	}
	sort.Slice(devices, func(i, j int) bool { return devices[i].ID < devices[j].ID })
	return devices, revoked
}

// Registered 是存储里登记过的设备（含已吊销的），带配对与最近活跃的时间。
func (s *Service) Registered(ctx context.Context) ([]store.Device, error) {
	return s.store.Devices(ctx)
}

// HubName 是 Hub 所在机器的名称（本机设备登记的名称，去掉 .local）；没有启用本机设备时为空。
func (s *Service) HubName() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if record := s.devices[store.LocalDeviceID]; record != nil {
		return strings.TrimSuffix(record.device.Name, ".local")
	}
	return ""
}

// MARK: 配对

// CreatePairingCode 生成一个一次性配对码：高熵（100 位）、几分钟过期、单次使用。roles 是用它配对的设备将得到的角色。
// issuer 是发起的设备（来自认证）；调用方必须已经确认它有权这样做（已认证的 owner，或本机命令行经本地 socket）。
func (s *Service) CreatePairingCode(issuer string, roles []string) (code string, expires time.Time, err error) {
	roles, err = normalizeRoles(roles)
	if err != nil {
		return "", time.Time{}, err
	}
	raw := make([]byte, 13)
	if _, err := io.ReadFull(s.random, raw); err != nil {
		return "", time.Time{}, fmt.Errorf("auth: random: %w", err)
	}
	// 20 个 base32 字符（100 位），四组五个，便于手输；二维码里是同一串。
	text := base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(raw)[:20]
	code = text[0:5] + "-" + text[5:10] + "-" + text[10:15] + "-" + text[15:20]
	now := s.now()
	expires = now.Add(s.pairingTTL)
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.usableLocked(issuer) {
		return "", time.Time{}, fmt.Errorf("%w: the issuing device is unknown or revoked", ErrPermissionDenied)
	}
	s.sweepLocked(now)
	// 同时有效的配对码有上限：超出时作废最早的。
	for len(s.pairing) >= maxPairingCodes {
		var oldest [32]byte
		var oldestAt time.Time
		for k, v := range s.pairing {
			if oldestAt.IsZero() || v.created.Before(oldestAt) {
				oldest, oldestAt = k, v.created
			}
		}
		delete(s.pairing, oldest)
	}
	s.pairing[pairingKey(code)] = pairingCode{issuer: issuer, roles: roles, expires: expires, created: now}
	return code, expires, nil
}

// pairingKey：配对码不区分大小写、忽略分隔符与空白。
func pairingKey(code string) [32]byte {
	normalized := strings.Map(func(r rune) rune {
		switch {
		case r == '-' || r == ' ' || r == '\t' || r == '\n' || r == '\r':
			return -1
		case r >= 'a' && r <= 'z':
			return r - 'a' + 'A'
		}
		return r
	}, code)
	return sha256.Sum256([]byte("pair\x00" + normalized))
}

// Pair 用一次性配对码登记一台新设备。配对码无论这次成功与否都只能被出示一次：
// 出示了有效的配对码而公钥不合法时，配对码同样作废（不给试错的机会）。
func (s *Service) Pair(ctx context.Context, code string, publicKey []byte, name, platform string) (Device, error) {
	now := s.now()
	s.mu.Lock()
	s.sweepLocked(now)
	key := pairingKey(code)
	entry, ok := s.pairing[key]
	delete(s.pairing, key)
	s.mu.Unlock()
	if !ok || !now.Before(entry.expires) {
		return Device{}, fmt.Errorf("%w: pairing code is not valid", ErrPermissionDenied)
	}
	return s.register(ctx, entry.issuer, entry.roles, publicKey, name, platform)
}

// register 登记一台配对成功的新设备。issuer 是批准这次配对的设备：它在此刻必须仍然可用。
func (s *Service) register(ctx context.Context, issuer string, roles []string, publicKey []byte, name, platform string) (Device, error) {
	parsed, err := parsePublicKey(publicKey)
	if err != nil {
		return Device{}, err
	}
	id, err := s.secret(8)
	if err != nil {
		return Device{}, err
	}
	fingerprint := sha256.Sum256(publicKey)
	device := Device{
		ID:       "dev-" + id,
		Name:     clip(strings.TrimSpace(name), maxDeviceNameBytes),
		Platform: clip(strings.TrimSpace(platform), maxPlatformBytes),
		Roles:    slices.Clone(roles),
	}
	if device.Name == "" {
		device.Name = device.ID
	}
	if device.Platform == "" {
		device.Platform = "unknown"
	}
	s.deviceMu.Lock()
	defer s.deviceMu.Unlock()
	// 批准之后签发它的设备可能刚被吊销：登记之前再看一次。
	s.mu.Lock()
	usable := s.usableLocked(issuer)
	s.mu.Unlock()
	if !usable {
		return Device{}, fmt.Errorf("%w: pairing code is not valid", ErrPermissionDenied)
	}
	if err := s.store.RegisterDevice(ctx, store.Device{
		ID: device.ID, Name: device.Name, Platform: device.Platform, Roles: device.Roles,
		KeyFingerprint: hex.EncodeToString(fingerprint[:]), PublicKey: slices.Clone(publicKey),
	}, s.now()); err != nil {
		return Device{}, fmt.Errorf("auth: register device: %w", err)
	}
	s.mu.Lock()
	s.devices[device.ID] = newRecord(device, parsed, false)
	s.mu.Unlock()
	return device, nil
}

// GrantRoles 给一台未吊销的设备补上角色（与已有角色取并集），返回之后的角色。立即生效：已签发的令牌按设备的当前角色认证。
//
// 用途：本机 Node 以旧版配对时只申请了 owner，缺少上报需要的 sensor（docs/host-client-architecture.md §8.7）。
// 只补不减，重复调用无副作用。调用方必须已经确认发起者有权这样做（传输层只接受本地令牌，即同机、同一用户）。
func (s *Service) GrantRoles(ctx context.Context, deviceID string, roles []string) ([]string, error) {
	roles, err := normalizeRoles(roles)
	if err != nil {
		return nil, err
	}
	s.deviceMu.Lock()
	defer s.deviceMu.Unlock()
	s.mu.Lock()
	record := s.devices[deviceID]
	if record == nil || record.revoked {
		s.mu.Unlock()
		return nil, fmt.Errorf("%w: the device is unknown or revoked", ErrUnknownDevice)
	}
	current := slices.Clone(record.device.Roles)
	s.mu.Unlock()
	merged, err := normalizeRoles(append(slices.Clone(current), roles...))
	if err != nil {
		return nil, err
	}
	if slices.Equal(merged, current) {
		return merged, nil
	}
	if err := s.store.SetDeviceRoles(ctx, deviceID, merged); err != nil {
		if errors.Is(err, domain.ErrNotFound) {
			return nil, fmt.Errorf("%w: the device is unknown or revoked", ErrUnknownDevice)
		}
		return nil, fmt.Errorf("auth: set device roles: %w", err)
	}
	s.mu.Lock()
	if record := s.devices[deviceID]; record != nil {
		record.device.Roles = slices.Clone(merged)
	}
	s.mu.Unlock()
	return merged, nil
}

func parsePublicKey(raw []byte) (*ecdsa.PublicKey, error) {
	if len(raw) != PublicKeyLength || raw[0] != 0x04 {
		return nil, fmt.Errorf("%w: device public key must be an uncompressed P-256 point (X9.63, 65 bytes)", ErrInvalidArgument)
	}
	key, err := ecdsa.ParseUncompressedPublicKey(elliptic.P256(), raw)
	if err != nil {
		return nil, fmt.Errorf("%w: device public key is not a valid P-256 point", ErrInvalidArgument)
	}
	return key, nil
}

func normalizeRoles(roles []string) ([]string, error) {
	if len(roles) == 0 {
		return nil, fmt.Errorf("%w: at least one role is required", ErrInvalidArgument)
	}
	var out []string
	for _, known := range []string{RoleSensor, RoleOwner} {
		if slices.Contains(roles, known) {
			out = append(out, known)
		}
	}
	for _, r := range roles {
		if r != RoleSensor && r != RoleOwner {
			return nil, fmt.Errorf("%w: unknown role", ErrInvalidArgument)
		}
	}
	return out, nil
}

// MARK: 挑战与登录

// CreateChallenge 给一台设备发一个一次性的 nonce。未知或已吊销的设备同样得到一个随机值（不透露设备是否存在），
// 但它不被记下，之后的登录必然失败——这样没有认证的调用方无法用不存在的设备标识占满挑战表。
func (s *Service) CreateChallenge(deviceID string) ([]byte, error) {
	nonce := make([]byte, nonceLength)
	if _, err := io.ReadFull(s.random, nonce); err != nil {
		return nil, fmt.Errorf("auth: random: %w", err)
	}
	now := s.now()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(now)
	record := s.devices[deviceID]
	if record == nil || record.revoked || record.key == nil {
		return nonce, nil
	}
	// 每台设备同时有效的挑战有上限：超出时作废最早的。
	for {
		count := 0
		var oldest [32]byte
		var oldestAt time.Time
		for k, v := range s.nonces {
			if v.deviceID != deviceID {
				continue
			}
			count++
			if oldestAt.IsZero() || v.created.Before(oldestAt) {
				oldest, oldestAt = k, v.created
			}
		}
		if count < maxNoncesPerDevice {
			break
		}
		delete(s.nonces, oldest)
	}
	s.nonces[sha256.Sum256(nonce)] = challenge{deviceID: deviceID, expires: now.Add(s.nonceTTL), created: now}
	return nonce, nil
}

// Login 校验设备对 nonce 的签名（ECDSA P-256 / SHA-256，DER），签发短期访问令牌。
// nonce 被出示一次就作废，无论签名对不对。各种失败返回同一个错误，不区分原因。
func (s *Service) Login(ctx context.Context, deviceID string, nonce, signature []byte) (token string, ttl time.Duration, err error) {
	denied := fmt.Errorf("%w: unknown challenge, device or signature", ErrUnauthenticated)
	now := s.now()
	s.mu.Lock()
	s.sweepLocked(now)
	key := sha256.Sum256(nonce)
	entry, ok := s.nonces[key]
	delete(s.nonces, key)
	record := s.devices[deviceID]
	var public *ecdsa.PublicKey
	if record != nil && !record.revoked {
		public = record.key
	}
	s.mu.Unlock()
	if !ok || !now.Before(entry.expires) || entry.deviceID != deviceID || public == nil || len(nonce) != nonceLength {
		return "", 0, denied
	}
	digest := sha256.Sum256(nonce)
	if !ecdsa.VerifyASN1(public, digest[:], signature) {
		return "", 0, denied
	}
	token, err = s.secret(32)
	if err != nil {
		return "", 0, err
	}
	s.mu.Lock()
	// 验签期间设备可能被吊销：发令牌之前再看一次。
	if record := s.devices[deviceID]; record == nil || record.revoked {
		s.mu.Unlock()
		return "", 0, denied
	}
	for {
		count := 0
		var oldest [32]byte
		var oldestAt time.Time
		for k, v := range s.tokens {
			if v.deviceID != deviceID {
				continue
			}
			count++
			if oldestAt.IsZero() || v.created.Before(oldestAt) {
				oldest, oldestAt = k, v.created
			}
		}
		if count < maxTokensPerDevice {
			break
		}
		delete(s.tokens, oldest)
	}
	s.tokens[sha256.Sum256([]byte(token))] = session{deviceID: deviceID, expires: now.Add(s.tokenTTL), created: now}
	s.mu.Unlock()
	// 最近活跃时间只是展示用：记不下来不影响登录。
	_ = s.store.TouchDevice(ctx, deviceID, now)
	return token, s.tokenTTL, nil
}

// MARK: 认证

// Authenticate 由请求出示的令牌与连接的对端信息得出调用方。
//
//   - 本地引导令牌：只在 Unix socket 上、且对端是同一用户时接受，得到本机设备（sensor + owner）。
//     它出现在任何其他连接上都拒绝（ErrPermissionDenied），即使值是对的。
//   - 访问令牌：登录得到的短期令牌；过期、设备被吊销后立即失效。
func (s *Service) Authenticate(bearer string, peer Peer) (Caller, error) {
	if bearer == "" {
		return Caller{}, fmt.Errorf("%w: missing token", ErrUnauthenticated)
	}
	now := s.now()
	sum := sha256.Sum256([]byte(bearer))
	s.mu.Lock()
	defer s.mu.Unlock()
	if strings.HasPrefix(bearer, localTokenPrefix) {
		if !peer.SameUser() {
			return Caller{}, fmt.Errorf("%w: the local token is only accepted on the local socket from the same user", ErrPermissionDenied)
		}
		if s.localToken == nil || subtle.ConstantTimeCompare(sum[:], s.localToken) != 1 {
			return Caller{}, fmt.Errorf("%w: invalid token", ErrUnauthenticated)
		}
		record := s.devices[store.LocalDeviceID]
		if record == nil || record.revoked {
			return Caller{}, fmt.Errorf("%w: invalid token", ErrUnauthenticated)
		}
		return callerOf(record.device), nil
	}
	entry, ok := s.tokens[sum]
	if !ok {
		return Caller{}, fmt.Errorf("%w: invalid token", ErrUnauthenticated)
	}
	if !now.Before(entry.expires) {
		delete(s.tokens, sum)
		return Caller{}, fmt.Errorf("%w: token expired", ErrUnauthenticated)
	}
	record := s.devices[entry.deviceID]
	if record == nil || record.revoked {
		delete(s.tokens, sum)
		return Caller{}, fmt.Errorf("%w: invalid token", ErrUnauthenticated)
	}
	return callerOf(record.device), nil
}

func callerOf(d Device) Caller {
	c := Caller{Device: d}
	c.Device.Roles = slices.Clone(d.Roles)
	c.Principal, c.HasPrincipal = d.Principal()
	return c
}

// usableLocked 报告设备已登记且没有被吊销。调用时持有 mu。
func (s *Service) usableLocked(deviceID string) bool {
	record := s.devices[deviceID]
	return record != nil && !record.revoked
}

// Alive 返回一个在设备被吊销时结束的 context。传输层把每个请求绑在它上面：认证只在请求开始时做一次，
// 而流式的方法可以开着很久。设备未知或已经吊销时返回的已经结束，所以在 Authenticate 之后取它没有空档。
func (s *Service) Alive(deviceID string) context.Context {
	s.mu.Lock()
	defer s.mu.Unlock()
	if record := s.devices[deviceID]; record != nil {
		return record.alive
	}
	ended, end := context.WithCancel(context.Background())
	end()
	return ended
}

// Revoke 吊销一台设备，立即生效：它的令牌、挑战与它签发的配对码作废，正在处理的请求中止，之后不能再登录。
// 可以重复执行。吊销不删除它已上报的数据，也不影响其他设备（包括用它签发的配对码早先配对的）。
// 写不进数据库时返回错误，设备仍然有效：只在内存里吊销会在重启后失效，而调用方以为已经吊销了。
func (s *Service) Revoke(ctx context.Context, deviceID string) error {
	s.deviceMu.Lock()
	defer s.deviceMu.Unlock()
	// 不随调用方断开而取消：否则可能已经写进数据库，内存里却还认这台设备。
	if err := s.store.RevokeDevice(context.WithoutCancel(ctx), deviceID, s.now()); err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if record := s.devices[deviceID]; record != nil {
		record.revoke()
	}
	for k, v := range s.pairing {
		if v.issuer == deviceID {
			delete(s.pairing, k)
		}
	}
	for _, r := range s.requests {
		if r.state == PairingApproved && r.approver == deviceID {
			r.close(PairingExpired, s.now())
		}
	}
	for k, v := range s.tokens {
		if v.deviceID == deviceID {
			delete(s.tokens, k)
		}
	}
	for k, v := range s.nonces {
		if v.deviceID == deviceID {
			delete(s.nonces, k)
		}
	}
	return nil
}

// sweepLocked 清掉过期的配对码、配对请求、挑战与令牌。调用时持有 mu。
func (s *Service) sweepLocked(now time.Time) {
	s.sweepPairingRequestsLocked(now)
	for k, v := range s.pairing {
		if !now.Before(v.expires) {
			delete(s.pairing, k)
		}
	}
	for k, v := range s.nonces {
		if !now.Before(v.expires) {
			delete(s.nonces, k)
		}
	}
	for k, v := range s.tokens {
		if !now.Before(v.expires) {
			delete(s.tokens, k)
		}
	}
}

// secret 返回 n 字节随机数的文本形式（URL 安全的 base64，不带填充）。
func (s *Service) secret(n int) (string, error) {
	raw := make([]byte, n)
	if _, err := io.ReadFull(s.random, raw); err != nil {
		return "", fmt.Errorf("auth: random: %w", err)
	}
	if n <= 8 {
		return hex.EncodeToString(raw), nil
	}
	return base64.RawURLEncoding.EncodeToString(raw), nil
}

// writeSecretFile 原子地写一个只有当前用户可读的文件（先写临时文件再改名）。
func writeSecretFile(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".local-token-*")
	if err != nil {
		return err
	}
	name := tmp.Name()
	fail := func(err error) error {
		_ = tmp.Close()
		_ = os.Remove(name)
		return err
	}
	if err := tmp.Chmod(0o600); err != nil && runtime.GOOS != "windows" {
		return fail(err)
	}
	if _, err := tmp.Write(data); err != nil {
		return fail(err)
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(name)
		return err
	}
	if err := os.Rename(name, path); err != nil {
		_ = os.Remove(name)
		return err
	}
	return nil
}

// ReadLocalToken 读出数据目录里的本地引导令牌（同机的命令行与 Node 用）。
func ReadLocalToken(dataDir string) (string, error) {
	data, err := os.ReadFile(filepath.Join(dataDir, LocalTokenFileName))
	if err != nil {
		return "", err
	}
	token := strings.TrimSpace(string(data))
	if token == "" {
		return "", errors.New("auth: the local token file is empty")
	}
	return token, nil
}

func clip(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	s = s[:maxBytes]
	// 不切在一个 UTF-8 字符的中间。
	for len(s) > 0 && s[len(s)-1]&0xC0 == 0x80 {
		s = s[:len(s)-1]
	}
	if len(s) > 0 && s[len(s)-1]&0xC0 == 0xC0 {
		s = s[:len(s)-1]
	}
	return s
}
