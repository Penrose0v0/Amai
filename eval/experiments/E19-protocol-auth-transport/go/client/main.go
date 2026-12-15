// E19 原型 Go 客户端：对 host 做配对、登录、提交、订阅，以及各项拒绝路径；测量两种传输的延迟。
package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"time"

	"connectrpc.com/connect"

	e19v1 "amai.local/e19/gen/amai/e19/v1"
	"amai.local/e19/gen/amai/e19/v1/e19v1connect"
)

type hostInfo struct {
	TCP         string `json:"tcp"`
	Fingerprint string `json:"fingerprint"`
	PairingCode string `json:"pairing_code"`
	Socket      string `json:"socket"`
	LocalToken  string `json:"local_token"`
}

func pinned(fp string) *http.Client {
	return &http.Client{Transport: &http.Transport{ForceAttemptHTTP2: true, TLSClientConfig: &tls.Config{
		InsecureSkipVerify: true, // 不走公共 CA；改为固定证书指纹
		VerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {
			sum := sha256.Sum256(raw[0])
			if hex.EncodeToString(sum[:]) != fp {
				return errors.New("host fingerprint mismatch")
			}
			return nil
		}}}}
}

func bearer(tok string) connect.ClientOption {
	return connect.WithInterceptors(connect.UnaryInterceptorFunc(func(next connect.UnaryFunc) connect.UnaryFunc {
		return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
			if tok != "" {
				req.Header().Set("Authorization", "Bearer "+tok)
			}
			return next(ctx, req)
		}
	}))
}

func pct(d []time.Duration, p float64) time.Duration {
	sort.Slice(d, func(i, j int) bool { return d[i] < d[j] })
	return d[int(float64(len(d)-1)*p)]
}

func main() {
	dir := os.Args[1]
	raw, _ := os.ReadFile(filepath.Join(dir, "host.json"))
	var h hostInfo
	json.Unmarshal(raw, &h)
	ctx := context.Background()
	base := "https://" + h.TCP

	// 1. 错误的指纹必须连不上
	_, err := e19v1connect.NewPairingServiceClient(pinned("00"), base).Challenge(ctx, connect.NewRequest(&e19v1.ChallengeRequest{}))
	fmt.Println("wrong fingerprint rejected:", err != nil)

	hc := pinned(h.Fingerprint)
	pair := e19v1connect.NewPairingServiceClient(hc, base)
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	pub := elliptic.Marshal(elliptic.P256(), key.X, key.Y) //nolint:staticcheck

	// 2. 错误的配对码
	_, err = pair.Pair(ctx, connect.NewRequest(&e19v1.PairRequest{PairingCode: "nope", DevicePublicKey: pub}))
	fmt.Println("bad pairing code:", connect.CodeOf(err))
	pr, err := pair.Pair(ctx, connect.NewRequest(&e19v1.PairRequest{PairingCode: os.Getenv("E19_CODE"), DevicePublicKey: pub, DeviceName: "go-client"}))
	if err != nil {
		fmt.Println("pair failed (配对码已被另一个客户端用掉时属预期):", connect.CodeOf(err))
		return
	}
	dev := pr.Msg.DeviceId
	fmt.Println("paired as", dev)
	_, err = pair.Pair(ctx, connect.NewRequest(&e19v1.PairRequest{PairingCode: os.Getenv("E19_CODE"), DevicePublicKey: pub}))
	fmt.Println("pairing code reuse:", connect.CodeOf(err))

	// 3. 登录：对 nonce 签名
	ch, _ := pair.Challenge(ctx, connect.NewRequest(&e19v1.ChallengeRequest{DeviceId: dev}))
	_, err = pair.Login(ctx, connect.NewRequest(&e19v1.LoginRequest{DeviceId: dev, Nonce: ch.Msg.Nonce, Signature: []byte{1, 2, 3}}))
	fmt.Println("bad signature:", connect.CodeOf(err))
	ch, _ = pair.Challenge(ctx, connect.NewRequest(&e19v1.ChallengeRequest{DeviceId: dev}))
	d := sha256.Sum256(ch.Msg.Nonce)
	sig, _ := ecdsa.SignASN1(rand.Reader, key, d[:])
	lr, err := pair.Login(ctx, connect.NewRequest(&e19v1.LoginRequest{DeviceId: dev, Nonce: ch.Msg.Nonce, Signature: sig}))
	if err != nil {
		panic(err)
	}
	_, err = pair.Login(ctx, connect.NewRequest(&e19v1.LoginRequest{DeviceId: dev, Nonce: ch.Msg.Nonce, Signature: sig}))
	fmt.Println("nonce replay:", connect.CodeOf(err))
	tok := lr.Msg.AccessToken

	// 4. 没有令牌
	_, err = e19v1connect.NewIngestServiceClient(hc, base).SubmitBatch(ctx, connect.NewRequest(&e19v1.SubmitBatchRequest{BatchId: "x"}))
	fmt.Println("no token:", connect.CodeOf(err))
	// 本地令牌经 TCP 使用必须被拒
	_, err = e19v1connect.NewIngestServiceClient(hc, base, bearer(h.LocalToken)).SubmitBatch(ctx, connect.NewRequest(&e19v1.SubmitBatchRequest{BatchId: "x"}))
	fmt.Println("local token over TCP:", connect.CodeOf(err))

	payload := make([]byte, 50*1024)
	rand.Read(payload)
	run := func(name string, c e19v1connect.IngestServiceClient, prefix string) {
		var lat []time.Duration
		var last *e19v1.SubmitBatchResponse
		// 乱序：先发 2..N，再发 1
		order := []int64{}
		for i := int64(2); i <= 200; i++ {
			order = append(order, i)
		}
		order = append(order, 1)
		for _, seq := range order {
			t0 := time.Now()
			r, err := c.SubmitBatch(ctx, connect.NewRequest(&e19v1.SubmitBatchRequest{BatchId: fmt.Sprintf("%s-%d", prefix, seq), DeviceSeq: seq, Payload: payload}))
			if err != nil {
				panic(err)
			}
			lat = append(lat, time.Since(t0))
			last = r.Msg
			if seq == 200 {
				fmt.Printf("  %s: 乱序提交 2..200 之后的连续确认水位 = %d（期望 0）\n", name, r.Msg.ContiguousAck)
			}
		}
		dup, _ := c.SubmitBatch(ctx, connect.NewRequest(&e19v1.SubmitBatchRequest{BatchId: prefix + "-7", DeviceSeq: 7, Payload: payload}))
		fmt.Printf("%s: device=%s ack=%d dup=%v  50KB×200  p50=%v p95=%v\n", name, last.DeviceId, last.ContiguousAck, dup.Msg.Disposition, pct(lat, 0.5).Round(time.Microsecond), pct(lat, 0.95).Round(time.Microsecond))
	}
	run("TCP+TLS(h2)+设备令牌", e19v1connect.NewIngestServiceClient(hc, base, bearer(tok)), "tcp")
	uds := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", h.Socket)
	}}}
	run("Unix socket+本地令牌", e19v1connect.NewIngestServiceClient(uds, "http://amai-host", bearer(h.LocalToken)), "uds")

	// 5. 服务端流与取消
	sc := e19v1connect.NewStatusServiceClient(hc, base, connect.WithInterceptors(streamAuth(tok)))
	sctx, cancel := context.WithCancel(ctx)
	st, err := sc.Watch(sctx, connect.NewRequest(&e19v1.WatchRequest{Count: 1000, IntervalMs: 20}))
	n := 0
	for err == nil && st.Receive() {
		n++
		if n == 5 {
			cancel()
		}
	}
	fmt.Println("server stream: received", n, "events then cancelled; err =", connect.CodeOf(st.Err()))
}

type streamAuth string

func (t streamAuth) WrapUnary(next connect.UnaryFunc) connect.UnaryFunc { return next }
func (t streamAuth) WrapStreamingClient(next connect.StreamingClientFunc) connect.StreamingClientFunc {
	return func(ctx context.Context, spec connect.Spec) connect.StreamingClientConn {
		c := next(ctx, spec)
		c.RequestHeader().Set("Authorization", "Bearer "+string(t))
		return c
	}
}
func (t streamAuth) WrapStreamingHandler(next connect.StreamingHandlerFunc) connect.StreamingHandlerFunc {
	return next
}
