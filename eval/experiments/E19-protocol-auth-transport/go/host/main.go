// E19 原型 Host：Connect RPC（connect-go）同时监听 Unix socket 与回环 TCP（TLS，自签证书）。
// 验证：带外配对（一次性配对码 + Host 证书指纹）、设备密钥（P-256）签名换短期令牌、
// 同机 Unix socket 的对端用户校验 + 本地令牌、幂等提交与连续确认水位、服务端流。
package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"connectrpc.com/connect"
	"golang.org/x/sys/unix"

	e19v1 "amai.local/e19/gen/amai/e19/v1"
	"amai.local/e19/gen/amai/e19/v1/e19v1connect"
)

type device struct {
	id  string
	pub *ecdsa.PublicKey
}

type state struct {
	mu          sync.Mutex
	pairingCode string
	devices     map[string]*device
	nonces      map[string]string // nonce(hex) -> device id
	tokens      map[string]string // token -> device id
	localToken  string
	seen        map[string]bool           // batch id
	received    map[string]map[int64]bool // device -> seqs
	ack         map[string]int64          // device -> contiguous ack
}

func randHex(n int) string { b := make([]byte, n); rand.Read(b); return hex.EncodeToString(b) }

type ctxKey struct{}

// 认证拦截器：摄入与状态服务要求 bearer 令牌；设备身份由令牌得出，不由请求体声明。
func (s *state) auth() connect.Interceptor {
	check := func(ctx context.Context, procedure string, h http.Header) (context.Context, error) {
		if strings.Contains(procedure, "PairingService") {
			return ctx, nil
		}
		tok := strings.TrimPrefix(h.Get("Authorization"), "Bearer ")
		s.mu.Lock()
		dev, ok := s.tokens[tok]
		if !ok && tok != "" && tok == s.localToken {
			dev, ok = "local", true
		}
		s.mu.Unlock()
		if !ok {
			return ctx, connect.NewError(connect.CodeUnauthenticated, errors.New("missing or invalid token"))
		}
		if dev == "local" {
			// 本地令牌只在 Unix socket 上、且对端是同一用户时接受。
			if peer, _ := ctx.Value(peerKey{}).(*peerInfo); peer == nil || !peer.unix || peer.uid != uint32(os.Getuid()) {
				return ctx, connect.NewError(connect.CodePermissionDenied, errors.New("local token outside the local socket"))
			}
		}
		return context.WithValue(ctx, ctxKey{}, dev), nil
	}
	return &interceptor{check}
}

type interceptor struct {
	check func(context.Context, string, http.Header) (context.Context, error)
}

func (i *interceptor) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc {
	return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
		ctx, err := i.check(ctx, req.Spec().Procedure, req.Header())
		if err != nil {
			return nil, err
		}
		return next(ctx, req)
	}
}
func (i *interceptor) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return next
}
func (i *interceptor) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return func(ctx context.Context, conn connect.StreamingHandlerConn) error {
		ctx, err := i.check(ctx, conn.Spec().Procedure, conn.RequestHeader())
		if err != nil {
			return err
		}
		return next(ctx, conn)
	}
}

func (s *state) Pair(ctx context.Context, req *connect.Request[e19v1.PairRequest]) (*connect.Response[e19v1.PairResponse], error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.pairingCode == "" || req.Msg.PairingCode != s.pairingCode {
		return nil, connect.NewError(connect.CodePermissionDenied, errors.New("bad pairing code"))
	}
	x, y := elliptic.Unmarshal(elliptic.P256(), req.Msg.DevicePublicKey) //nolint:staticcheck // 原型
	if x == nil {
		return nil, connect.NewError(connect.CodeInvalidArgument, errors.New("bad public key"))
	}
	s.pairingCode = "" // 单次使用
	id := "dev-" + randHex(6)
	s.devices[id] = &device{id: id, pub: &ecdsa.PublicKey{Curve: elliptic.P256(), X: x, Y: y}}
	return connect.NewResponse(&e19v1.PairResponse{DeviceId: id}), nil
}

func (s *state) Challenge(ctx context.Context, req *connect.Request[e19v1.ChallengeRequest]) (*connect.Response[e19v1.ChallengeResponse], error) {
	n := make([]byte, 32)
	rand.Read(n)
	s.mu.Lock()
	s.nonces[hex.EncodeToString(n)] = req.Msg.DeviceId
	s.mu.Unlock()
	return connect.NewResponse(&e19v1.ChallengeResponse{Nonce: n}), nil
}

func (s *state) Login(ctx context.Context, req *connect.Request[e19v1.LoginRequest]) (*connect.Response[e19v1.LoginResponse], error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	key := hex.EncodeToString(req.Msg.Nonce)
	devID, ok := s.nonces[key]
	delete(s.nonces, key) // 单次使用
	dev := s.devices[req.Msg.DeviceId]
	if !ok || dev == nil || devID != dev.id {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("unknown challenge or device"))
	}
	digest := sha256.Sum256(req.Msg.Nonce)
	if !ecdsa.VerifyASN1(dev.pub, digest[:], req.Msg.Signature) {
		return nil, connect.NewError(connect.CodeUnauthenticated, errors.New("bad signature"))
	}
	tok := randHex(24)
	s.tokens[tok] = dev.id
	return connect.NewResponse(&e19v1.LoginResponse{AccessToken: tok, ExpiresInSeconds: 900}), nil
}

func (s *state) SubmitBatch(ctx context.Context, req *connect.Request[e19v1.SubmitBatchRequest]) (*connect.Response[e19v1.SubmitBatchResponse], error) {
	dev, _ := ctx.Value(ctxKey{}).(string)
	s.mu.Lock()
	defer s.mu.Unlock()
	disp := e19v1.SubmitBatchResponse_DISPOSITION_STORED
	if s.seen[req.Msg.BatchId] {
		disp = e19v1.SubmitBatchResponse_DISPOSITION_DUPLICATE
	}
	s.seen[req.Msg.BatchId] = true
	if s.received[dev] == nil {
		s.received[dev] = map[int64]bool{}
	}
	s.received[dev][req.Msg.DeviceSeq] = true
	for s.received[dev][s.ack[dev]+1] {
		s.ack[dev]++
	}
	return connect.NewResponse(&e19v1.SubmitBatchResponse{Disposition: disp, ContiguousAck: s.ack[dev], DeviceId: dev}), nil
}

func (s *state) Watch(ctx context.Context, req *connect.Request[e19v1.WatchRequest], stream *connect.ServerStream[e19v1.WatchEvent]) error {
	for i := int32(1); i <= req.Msg.Count; i++ {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(req.Msg.IntervalMs) * time.Millisecond):
		}
		if err := stream.Send(&e19v1.WatchEvent{Seq: int64(i), Text: fmt.Sprintf("event %d 事件", i)}); err != nil {
			return err
		}
	}
	return nil
}

type peerKey struct{}
type peerInfo struct {
	unix bool
	uid  uint32
}

func connContext(ctx context.Context, c net.Conn) context.Context {
	p := &peerInfo{}
	if uc, ok := c.(*net.UnixConn); ok {
		p.unix = true
		if raw, err := uc.SyscallConn(); err == nil {
			raw.Control(func(fd uintptr) {
				if cred, err := unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED); err == nil {
					p.uid = cred.Uid
				}
			})
		}
	}
	return context.WithValue(ctx, peerKey{}, p)
}

func main() {
	dir := flag.String("dir", "", "运行目录（写入 host.json、socket）")
	flag.Parse()
	os.MkdirAll(*dir, 0o700)
	s := &state{pairingCode: randHex(8), devices: map[string]*device{}, nonces: map[string]string{}, tokens: map[string]string{},
		localToken: randHex(24), seen: map[string]bool{}, received: map[string]map[int64]bool{}, ack: map[string]int64{}}

	// Host 身份：P-256 密钥 + 自签证书；指纹 = 证书 DER 的 SHA-256。
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "amai-host"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(10, 0, 0),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames: []string{"amai-host"}, IPAddresses: []net.IP{net.ParseIP("127.0.0.1")}}
	der, _ := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	fp := sha256.Sum256(der)

	opts := connect.WithInterceptors(s.auth())
	mux := http.NewServeMux()
	mux.Handle(e19v1connect.NewPairingServiceHandler(s, opts))
	mux.Handle(e19v1connect.NewIngestServiceHandler(s, opts))
	mux.Handle(e19v1connect.NewStatusServiceHandler(s, opts))

	sock := filepath.Join(*dir, "host.sock")
	os.Remove(sock)
	ul, err := net.Listen("unix", sock)
	if err != nil {
		panic(err)
	}
	os.Chmod(sock, 0o600)
	tl, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{MinVersion: tls.VersionTLS13,
		Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}, NextProtos: []string{"h2", "http/1.1"}})
	if err != nil {
		panic(err)
	}
	info, _ := json.Marshal(map[string]any{"tcp": tl.Addr().String(), "fingerprint": hex.EncodeToString(fp[:]),
		"pairing_code": s.pairingCode, "socket": sock, "local_token": s.localToken})
	os.WriteFile(filepath.Join(*dir, "host.json"), info, 0o600)
	fmt.Println("ready", string(info))
	go (&http.Server{Handler: mux, ConnContext: connContext}).Serve(ul)
	panic((&http.Server{Handler: mux, ConnContext: connContext}).Serve(tl))
}
