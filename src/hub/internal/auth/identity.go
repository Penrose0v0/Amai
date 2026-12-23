// Package auth 是 Hub 的设备认证：Hub 自己的身份、设备的登记与吊销、配对码、挑战与登录、短期令牌，
// 以及同机连接的本地引导令牌（docs/host-client-architecture.md §5.4、§6.2；E19 的实测结论）。
//
// 这个包不解析请求体里的任何身份声明：设备只由令牌得出，令牌只由"用登记过的密钥对 Hub 的一次性 nonce 签名"
// 或"同机 Unix socket 上同一用户出示本地令牌"得到。访问主体（domain.Principal）由设备的角色得出。
package auth

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"time"
)

const (
	// IdentityDirName 是数据目录里 Hub 身份（TLS 私钥与证书）的目录名。
	IdentityDirName = "identity"
	hubKeyFileName  = "host-key.pem"
	hubCertFileName = "host-cert.pem"
	// certificateLifetime：Node 按指纹固定证书，不做链校验与有效期之外的信任判断；到期前需要重新生成并重新配对。
	certificateLifetime = 10 * 365 * 24 * time.Hour
)

// HubIdentity 是 Hub 的身份：一把 P-256 密钥与它的自签证书。Node 按证书指纹固定（指纹经配对信息带外传递）。
type HubIdentity struct {
	// Certificate 供 TLS 监听使用。
	Certificate tls.Certificate
	// Fingerprint 是证书 DER 的 SHA-256（小写十六进制）。
	Fingerprint string
	// NotAfter 是证书的到期时间。
	NotAfter time.Time
}

// LoadOrCreateIdentity 读出 dataDir 里的 Hub 身份；还没有时生成并保存（私钥文件权限 0600）。
//
// 只有"两个文件都不存在"才生成：只剩一个、读不出来、或证书与私钥对不上时返回错误，不悄悄换一个身份——
// 换身份会让所有已配对的设备连不上（指纹变了），这必须是用户明确的操作。
func LoadOrCreateIdentity(dataDir string, now time.Time) (*HubIdentity, error) {
	dir := filepath.Join(dataDir, IdentityDirName)
	keyPath, certPath := filepath.Join(dir, hubKeyFileName), filepath.Join(dir, hubCertFileName)
	_, keyErr := os.Stat(keyPath)
	_, certErr := os.Stat(certPath)
	switch {
	case keyErr == nil && certErr == nil:
		return loadIdentity(keyPath, certPath)
	case errors.Is(keyErr, os.ErrNotExist) && errors.Is(certErr, os.ErrNotExist):
		return createIdentity(dir, keyPath, certPath, now)
	case keyErr != nil && !errors.Is(keyErr, os.ErrNotExist):
		return nil, fmt.Errorf("auth: hub key: %w", keyErr)
	case certErr != nil && !errors.Is(certErr, os.ErrNotExist):
		return nil, fmt.Errorf("auth: hub certificate: %w", certErr)
	default:
		return nil, fmt.Errorf("auth: hub identity in %s is incomplete (one of %s, %s is missing); restore it or remove both to create a new identity (all devices must pair again)",
			dir, hubKeyFileName, hubCertFileName)
	}
}

func loadIdentity(keyPath, certPath string) (*HubIdentity, error) {
	// 私钥文件的权限被放宽过（复制、恢复备份）时收紧回 0600；收紧不了就不用它。
	if info, err := os.Stat(keyPath); err == nil && runtime.GOOS != "windows" && info.Mode().Perm()&0o077 != 0 {
		if err := os.Chmod(keyPath, 0o600); err != nil {
			return nil, fmt.Errorf("auth: hub key is readable by other users and cannot be restricted: %w", err)
		}
	}
	keyPEM, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, fmt.Errorf("auth: hub key: %w", err)
	}
	certPEM, err := os.ReadFile(certPath)
	if err != nil {
		return nil, fmt.Errorf("auth: hub certificate: %w", err)
	}
	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return nil, fmt.Errorf("auth: hub identity is unusable: %w", err)
	}
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		return nil, fmt.Errorf("auth: hub certificate: %w", err)
	}
	if key, ok := cert.PrivateKey.(*ecdsa.PrivateKey); !ok || key.Curve != elliptic.P256() {
		return nil, errors.New("auth: hub key is not a P-256 key")
	}
	cert.Leaf = leaf
	return identityOf(cert, leaf), nil
}

func createIdentity(dir, keyPath, certPath string, now time.Time) (*HubIdentity, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("auth: identity directory: %w", err)
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, fmt.Errorf("auth: generate hub key: %w", err)
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 126))
	if err != nil {
		return nil, fmt.Errorf("auth: generate serial: %w", err)
	}
	template := &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: "amai-hub"},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(certificateLifetime),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		// 名称只为让 TLS 握手带得上 SNI；信任来自指纹，不来自名称。
		DNSNames:              []string{"amai-hub", "localhost"},
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1"), net.ParseIP("::1")},
		BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		return nil, fmt.Errorf("auth: create hub certificate: %w", err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return nil, fmt.Errorf("auth: encode hub key: %w", err)
	}
	// 先写私钥再写证书：中途失败留下的是"只有一个文件"，下次启动会报错而不是用半个身份。
	if err := writeFileExclusive(keyPath, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}), 0o600); err != nil {
		return nil, fmt.Errorf("auth: write hub key: %w", err)
	}
	if err := writeFileExclusive(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o644); err != nil {
		_ = os.Remove(keyPath)
		return nil, fmt.Errorf("auth: write hub certificate: %w", err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, err
	}
	return identityOf(tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key, Leaf: leaf}, leaf), nil
}

func identityOf(cert tls.Certificate, leaf *x509.Certificate) *HubIdentity {
	sum := sha256.Sum256(cert.Certificate[0])
	return &HubIdentity{Certificate: cert, Fingerprint: hex.EncodeToString(sum[:]), NotAfter: leaf.NotAfter}
}

// writeFileExclusive 新建文件并写入；文件已存在时失败（不覆盖已有的身份）。
func writeFileExclusive(path string, data []byte, mode os.FileMode) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(path)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(path)
		return err
	}
	return f.Close()
}

// DeriveKey 从 Hub 的私钥导出一把用于别的用途的密钥（HMAC-SHA256，label 区分用途）：重启之后不变，
// 不需要另存一份秘密，也推不回私钥。换了身份（重新生成密钥）时随之改变。
func (h *HubIdentity) DeriveKey(label string) ([]byte, error) {
	private, ok := h.Certificate.PrivateKey.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("auth: hub key is not a P-256 key")
	}
	der, err := x509.MarshalECPrivateKey(private)
	if err != nil {
		return nil, fmt.Errorf("auth: derive key: %w", err)
	}
	mac := hmac.New(sha256.New, der)
	mac.Write([]byte("amai derived key: " + label))
	return mac.Sum(nil), nil
}
