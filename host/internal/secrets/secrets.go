// Package secrets 是凭据的存取：API Key、ChatGPT 的令牌记录与本机 ID。它们不写配置文件、不进日志
// （ADR-0004 / ADR-0005）。
//
// 对应 Sources/AmaiCloud/KeychainStore.swift 的 SecretStore 协议与三种实现：
//   - Keyring：操作系统的凭据存储（macOS 钥匙串、Windows 凭据管理器、Linux 的 Secret Service），
//     条目的命名与 Swift 的 KeychainStore 相同，所以 Host 能读到现有 App 存的 API Key；
//   - File：没有凭据存储的环境（无界面的 Linux 等）回退到权限 0600 的文件；
//   - Memory：测试用。
package secrets

import (
	"errors"
	"strings"
	"sync"
	"unicode"
)

// Store 是按名称存取的小块机密数据。实现必须可以并发使用。对应 SecretStore。
//
// 与 Swift 的一处差别：Swift 的 `data(_:)` 把一切失败（包括用户拒绝、钥匙串锁定）都折叠成 nil，
// 上层表现为"未设置 Key"。这里把"没有这个条目"（ErrNotFound）与其他失败分开。
type Store interface {
	// Get 返回条目的内容；没有这个条目时返回 ErrNotFound。
	Get(name string) ([]byte, error)
	Set(name string, data []byte) error
	// Delete 删除条目；条目本来就不存在不算错误。
	Delete(name string) error
}

// ErrNotFound：没有这个条目。
var ErrNotFound = errors.New("secrets: not found")

// 条目的名称。前两个是 CloudProvider 的 rawValue，后两个是 ChatGPTSession.credentialName / hostIdName。
const (
	NameAnthropic = "anthropic"
	NameOpenAI    = "openai"
	// NameEmbedding：外部向量服务的 API Key（可以没有）。
	NameEmbedding         = "embedding"
	NameChatGPTCredential = "chatgpt.credential"
	NameChatGPTHostID     = "chatgpt.host-id"
)

// validName：名称只能是小写字母、数字、`.`、`-`、`_`，且不以 `.` 开头。
// 名称会成为文件名与凭据存储的服务名的一部分，不接受别的字符。
func validName(name string) bool {
	if name == "" || name[0] == '.' {
		return false
	}
	for _, r := range name {
		if !(r >= 'a' && r <= 'z') && !(r >= '0' && r <= '9') && r != '.' && r != '-' && r != '_' {
			return false
		}
	}
	return true
}

// ErrInvalidName：名称里有不允许的字符。
var ErrInvalidName = errors.New("secrets: invalid name")

// Memory 是内存实现，只用于测试。对应 InMemorySecretStore。
type Memory struct {
	mu    sync.Mutex
	items map[string][]byte
}

// NewMemory 创建一个空的内存存储。
func NewMemory() *Memory { return &Memory{items: map[string][]byte{}} }

func (m *Memory) Get(name string) ([]byte, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	data, ok := m.items[name]
	if !ok {
		return nil, ErrNotFound
	}
	return append([]byte(nil), data...), nil
}

func (m *Memory) Set(name string, data []byte) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.items[name] = append([]byte(nil), data...)
	return nil
}

func (m *Memory) Delete(name string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.items, name)
	return nil
}

// APIKey 读取一个 Provider（NameAnthropic / NameOpenAI）的 API Key；没有设置、为空或读取失败时返回 false。
// 对应 KeychainStore.apiKey(for:)。
func APIKey(store Store, provider string) (string, bool) {
	data, err := store.Get(provider)
	if err != nil || len(data) == 0 {
		return "", false
	}
	return string(data), true
}

// SetAPIKey 保存 API Key，去掉首尾的空白与换行。对应 KeychainStore.setAPIKey。
func SetAPIKey(store Store, provider, key string) error {
	return store.Set(provider, []byte(strings.TrimFunc(key, unicode.IsSpace)))
}

// DeleteAPIKey 对应 KeychainStore.deleteAPIKey。
func DeleteAPIKey(store Store, provider string) error { return store.Delete(provider) }

// Masked 给出界面上显示的 Key：只有末 4 位。对应 KeychainStore.masked。
func Masked(key string) string {
	runes := []rune(key)
	if len(runes) > 4 {
		return "••••" + string(runes[len(runes)-4:])
	}
	return "••••"
}
