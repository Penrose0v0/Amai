package secrets

import (
	"bytes"
	"encoding/base64"
	"errors"
	"strconv"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/zalando/go-keyring"
)

// DefaultServicePrefix 是 KeychainStore 的缺省前缀。App 按包标识符取前缀（`com.amai.app.*` 的变体包用自己的）。
const DefaultServicePrefix = "com.amai.app"

// Keyring 是操作系统的凭据存储，经 github.com/zalando/go-keyring 访问。
//
// 条目的命名与 Swift 的 KeychainStore 相同（KeychainStore.query）：
//
//	service = "<前缀>.<名称>"
//	account = "credential"（名称以 `chatgpt` 开头）或 "api-key"
//
// 即 `com.amai.app.anthropic` / `com.amai.app.openai`（账户 `api-key`）、
// `com.amai.app.chatgpt.credential` / `com.amai.app.chatgpt.host-id`（账户 `credential`）。
//
// 与 Swift 的兼容范围（macOS）——这个库不是经 Security 框架、而是经 `/usr/bin/security` 命令访问钥匙串：
//   - **读 App 写的条目**：内容是可打印的单行 ASCII（API Key、hub id、通常的令牌记录）时原样读到。
//     含非 ASCII 字符或换行的内容，`security` 给出的是十六进制，读到的不是原文。
//   - **App 读这里写的条目**：读不到原文。库在写入时把内容包成 `go-keyring-base64:<base64>`，
//     Swift 的 KeychainStore 读到的是这段包装后的文字。Hub 接管凭据之后 App 不再需要读它们；
//     两边并存、都要读写同一个条目的过渡期不能靠这个实现。
//   - 单个条目有长度上限（macOS 上整条命令 4095 字节，Windows 上内容 2560 字节）。ChatGPT 的令牌记录
//     （三个令牌的 JSON）会超过它，所以较大的内容分片保存（见 Set）。分片的条目只有这个实现能读。
//
// 没有验证的事项：另一个二进制（Hub）经 `security` 读取 App 用 SecItemAdd 创建的条目时，系统是否弹出授权框。
type Keyring struct {
	servicePrefix string
	mu            sync.Mutex
}

// NewKeyring 创建凭据存储。servicePrefix 为空时用 DefaultServicePrefix。
func NewKeyring(servicePrefix string) *Keyring {
	if servicePrefix == "" {
		servicePrefix = DefaultServicePrefix
	}
	return &Keyring{servicePrefix: servicePrefix}
}

func (k *Keyring) service(name string) string { return k.servicePrefix + "." + name }

func account(name string) string {
	if strings.HasPrefix(name, "chatgpt") {
		return "credential"
	}
	return "api-key"
}

// 分片保存：主条目的内容是 chunkedPrefix + 片数，各片存在账户 "<账户>#<序号>" 下，内容是 base64。
// 一片 900 字节，base64 之后 1200 个字符，在各平台的上限之内（macOS 上库还会再包一层 base64）。
const (
	chunkedPrefix = "amai-chunked:v1:"
	chunkSize     = 900
	maxChunks     = 64
)

func chunkAccount(name string, index int) string { return account(name) + "#" + strconv.Itoa(index) }

// Available 报告这个环境里有没有可用的凭据存储（读一个不存在的条目：得到"没有"说明存储可用）。
func (k *Keyring) Available() bool {
	_, err := keyring.Get(k.service("availability-probe"), "api-key")
	return err == nil || errors.Is(err, keyring.ErrNotFound)
}

func (k *Keyring) Get(name string) ([]byte, error) {
	if !validName(name) {
		return nil, ErrInvalidName
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	value, err := keyring.Get(k.service(name), account(name))
	if errors.Is(err, keyring.ErrNotFound) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	count, chunked := chunkCount(value)
	if !chunked {
		return []byte(value), nil
	}
	var data []byte
	for index := 1; index <= count; index++ {
		part, err := keyring.Get(k.service(name), chunkAccount(name, index))
		if err != nil {
			// 少了一片：条目不完整，按没有处理不了——说明存储被别的东西动过。
			return nil, errors.New("secrets: a chunk of the entry is missing")
		}
		decoded, err := base64.StdEncoding.DecodeString(part)
		if err != nil {
			return nil, errors.New("secrets: a chunk of the entry is corrupt")
		}
		data = append(data, decoded...)
	}
	return data, nil
}

func chunkCount(value string) (int, bool) {
	if !strings.HasPrefix(value, chunkedPrefix) {
		return 0, false
	}
	count, err := strconv.Atoi(value[len(chunkedPrefix):])
	if err != nil || count < 1 || count > maxChunks {
		return 0, false
	}
	return count, true
}

// existingChunks 返回这个条目现在占了多少片（没有分片或没有条目时为 0）。
func (k *Keyring) existingChunks(name string) int {
	value, err := keyring.Get(k.service(name), account(name))
	if err != nil {
		return 0
	}
	count, _ := chunkCount(value)
	return count
}

// ErrTooLarge：内容超过了分片之后也放不下的长度。
var ErrTooLarge = errors.New("secrets: value is too large for the credential store")

// Set 保存条目。不超过一片、而且是可以原样保存的文字时存成一个条目；否则分片。
func (k *Keyring) Set(name string, data []byte) error {
	if !validName(name) {
		return ErrInvalidName
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	previous := k.existingChunks(name)
	// 恰好以分片标记开头的内容也分片保存，免得读的时候被当成标记。含零字节的也是：Windows 上库会把它当成 UTF-16 解码。
	direct := len(data) <= chunkSize && utf8.Valid(data) && !bytes.Contains(data, []byte{0}) &&
		!strings.HasPrefix(string(data), chunkedPrefix)
	count := 0
	if direct {
		if err := keyring.Set(k.service(name), account(name), string(data)); err != nil {
			return err
		}
	} else {
		count = (len(data) + chunkSize - 1) / chunkSize
		if count > maxChunks {
			return ErrTooLarge
		}
		count = max(count, 1)
		// 先写各片、最后写主条目：中途失败时主条目还指向旧的内容（或还不存在）。
		for index := 1; index <= count; index++ {
			part := data[(index-1)*chunkSize : min(index*chunkSize, len(data))]
			if err := keyring.Set(k.service(name), chunkAccount(name, index), base64.StdEncoding.EncodeToString(part)); err != nil {
				return err
			}
		}
		if err := keyring.Set(k.service(name), account(name), chunkedPrefix+strconv.Itoa(count)); err != nil {
			return err
		}
	}
	// 上一次保存留下的、现在用不到的片。
	for index := count + 1; index <= previous; index++ {
		_ = keyring.Delete(k.service(name), chunkAccount(name, index))
	}
	return nil
}

func (k *Keyring) Delete(name string) error {
	if !validName(name) {
		return ErrInvalidName
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	previous := k.existingChunks(name)
	err := keyring.Delete(k.service(name), account(name))
	if err != nil && !errors.Is(err, keyring.ErrNotFound) {
		return err
	}
	for index := 1; index <= previous; index++ {
		_ = keyring.Delete(k.service(name), chunkAccount(name, index))
	}
	return nil
}

// Open 给出这个环境里应该用的存储：有可用的凭据存储时用它，否则回退到 fallbackDir 下的文件（权限 0600）。
// 第二个返回值报告是否回退到了文件，供启动时写进日志（只是这个事实，没有内容）。
func Open(servicePrefix, fallbackDir string) (store Store, usingFile bool) {
	if ring := NewKeyring(servicePrefix); ring.Available() {
		return ring, false
	}
	return NewFile(fallbackDir), true
}
