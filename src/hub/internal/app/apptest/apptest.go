// Package apptest 是端到端测试里"Client 一侧"的夹具：按指纹固定证书的 TLS 客户端、走本机通道的客户端、
// 设备密钥、带令牌与协议版本头的 Connect 客户端。它只说契约里的协议，不碰 Hub 的内部。
package apptest

import (
	"bytes"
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
	"io"
	"net"
	"net/http"
	"os"
	"runtime"
	"strconv"
	"testing"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/gen/amai/v1/amaiv1connect"
	"github.com/Penrose0v0/Amai/src/hub/internal/ingest/ingesttest"
	"github.com/Penrose0v0/Amai/src/hub/internal/localipc"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// LocalEndpoint 是这个测试独占的本机通道端点（internal/localipc）。
func LocalEndpoint(t testing.TB) string { return localipc.Default(ShortDir(t)) }

// ShortDir 建一个路径很短的临时目录，放 Unix socket 用：t.TempDir() 在 macOS 上太深，超过 sun_path 的 104 字节。
func ShortDir(t testing.TB) string {
	t.Helper()
	root := "/tmp"
	if runtime.GOOS == "windows" {
		root = "" // 管道名与目录的深度无关
	}
	dir, err := os.MkdirTemp(root, "amh-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

// LocalClient 返回经本机通道说 HTTP/1.1 的客户端。
func LocalClient(endpoint string) *http.Client {
	return &http.Client{
		Timeout: 30 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) { return localipc.Dial(ctx, endpoint) },
		},
	}
}

// LocalBaseURL 是经本机通道访问时用的基地址（主机名只是占位）。
const LocalBaseURL = "http://amai-host"

// PinnedClient 返回按证书指纹固定 Hub 的 TLS 客户端（TLS 1.3，HTTP/2）：不看证书链与名称，只认指纹。
func PinnedClient(fingerprint string) *http.Client {
	return &http.Client{
		Timeout: 30 * time.Second,
		Transport: &http.Transport{
			ForceAttemptHTTP2: true,
			TLSClientConfig: &tls.Config{
				MinVersion: tls.VersionTLS13,
				// 自签证书：关掉默认的链校验，换成指纹校验。
				InsecureSkipVerify: true,
				VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
					if len(rawCerts) == 0 {
						return errors.New("no certificate")
					}
					sum := sha256.Sum256(rawCerts[0])
					if hex.EncodeToString(sum[:]) != fingerprint {
						return errors.New("hub certificate fingerprint mismatch")
					}
					return nil
				},
			},
		},
	}
}

// Endpoint 是一条到 Hub 的通路：HTTP 客户端与基地址。
type Endpoint struct {
	HTTP    *http.Client
	BaseURL string
}

// headers 是给每个请求加上令牌与协议版本头的 Connect 拦截器。
func headers(token string, version int) connect.Interceptor {
	return connect.UnaryInterceptorFunc(func(next connect.UnaryFunc) connect.UnaryFunc {
		return func(ctx context.Context, req connect.AnyRequest) (connect.AnyResponse, error) {
			if token != "" {
				req.Header().Set("Authorization", "Bearer "+token)
			}
			if version > 0 {
				req.Header().Set(transport.ProtocolVersionHeader, strconv.Itoa(version))
			}
			return next(ctx, req)
		}
	})
}

// Session 返回会话服务的客户端（不带令牌）。
func (e Endpoint) Session() amaiv1connect.SessionServiceClient {
	return amaiv1connect.NewSessionServiceClient(e.HTTP, e.BaseURL, connect.WithInterceptors(headers("", transport.ProtocolVersion)))
}

// Ingest 返回摄入服务的客户端，带令牌与当前的协议版本。
func (e Endpoint) Ingest(token string) amaiv1connect.IngestServiceClient {
	return e.IngestWithVersion(token, transport.ProtocolVersion)
}

// IngestWithVersion 返回声明了指定协议版本的摄入客户端；version 为 0 时不带版本头。
func (e Endpoint) IngestWithVersion(token string, version int) amaiv1connect.IngestServiceClient {
	return amaiv1connect.NewIngestServiceClient(e.HTTP, e.BaseURL, connect.WithInterceptors(headers(token, version)))
}

// Do 发一个普通的 HTTP 请求（图像端点、管理端点），返回状态码与响应体。
func (e Endpoint) Do(method, path, token, contentType string, body []byte) (int, []byte, error) {
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	req, err := http.NewRequest(method, e.BaseURL+path, reader)
	if err != nil {
		return 0, nil, err
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	req.Header.Set(transport.ProtocolVersionHeader, strconv.Itoa(transport.ProtocolVersion))
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	resp, err := e.HTTP.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	return resp.StatusCode, data, err
}

// Upload 上传一张图像，返回 HTTP 状态码。
func (e Endpoint) Upload(token string, img *ingesttest.Image) (int, error) {
	status, _, err := e.Do(http.MethodPut, "/v1/blobs/"+img.SHA256, token, img.ContentType, img.Data)
	return status, err
}

// PairingCode 经管理端点取一个配对码（调用方须是 owner：本机 socket 上的本地令牌，或 owner 设备的令牌）。
func (e Endpoint) PairingCode(token string, roles ...string) (transport.PairingInfo, error) {
	var info transport.PairingInfo
	body, _ := json.Marshal(map[string][]string{"roles": roles})
	status, data, err := e.Do(http.MethodPost, "/v1/admin/pairing-codes", token, "application/json", body)
	if err != nil {
		return info, err
	}
	if status != http.StatusOK {
		return info, fmt.Errorf("pairing code: HTTP %d %s", status, data)
	}
	return info, json.Unmarshal(data, &info)
}

// Device 是一台模拟的设备：一把 P-256 密钥，配对后有设备标识。
type Device struct {
	Key   *ecdsa.PrivateKey
	ID    string
	Roles []string
}

// NewDevice 生成设备密钥。
func NewDevice() (*Device, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	return &Device{Key: key}, nil
}

// PublicKey 返回 X9.63 未压缩格式的公钥。
func (d *Device) PublicKey() []byte {
	raw, err := d.Key.PublicKey.Bytes()
	if err != nil {
		panic(err)
	}
	return raw
}

// Pair 用配对码登记这台设备。
func (d *Device) Pair(ctx context.Context, e Endpoint, code, name string) error {
	response, err := e.Session().Pair(ctx, connect.NewRequest(&amaiv1.PairRequest{
		PairingCode: code, DevicePublicKey: d.PublicKey(), DeviceName: name, Platform: "macos",
	}))
	if err != nil {
		return err
	}
	d.ID, d.Roles = response.Msg.GetDeviceId(), response.Msg.GetRoles()
	return nil
}

// Login 取挑战、签名、换令牌。
func (d *Device) Login(ctx context.Context, e Endpoint) (string, error) {
	session := e.Session()
	challenge, err := session.CreateChallenge(ctx, connect.NewRequest(&amaiv1.CreateChallengeRequest{DeviceId: d.ID}))
	if err != nil {
		return "", err
	}
	nonce := challenge.Msg.GetNonce()
	digest := sha256.Sum256(nonce)
	signature, err := ecdsa.SignASN1(rand.Reader, d.Key, digest[:])
	if err != nil {
		return "", err
	}
	login, err := session.Login(ctx, connect.NewRequest(&amaiv1.LoginRequest{DeviceId: d.ID, Nonce: nonce, Signature: signature}))
	if err != nil {
		return "", err
	}
	return login.Msg.GetAccessToken(), nil
}
