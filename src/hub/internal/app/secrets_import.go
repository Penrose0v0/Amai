package app

import (
	"net/http"
	"strings"
	"unicode"

	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/secrets"
	"github.com/Penrose0v0/Amai/src/hub/internal/transport"
)

// 接管时把同机 App 钥匙串里的凭据搬进 Host 的凭据存储（docs/host-client-architecture.md §8.4 第 4 步）。
//
// 做法：App 读自己的钥匙串，经本机 socket 上 owner 的管理端点 `POST /v1/admin/secrets/import` 交给 Host。
// 不让 Host 去读 Swift 的钥匙串条目：那些条目的访问控制属于 Amai.app 的签名，Host（经 /usr/bin/security）读它们会弹出
// 钥匙串授权框；而 App 读自己的条目不需要任何授权。契约里的 SetSecret 只认 API Key，ChatGPT 的登录需要 credential 与
// host-id 两项，所以用管理端点（与 mcp-tokens、host-settings 同一类：只在本机、只给 owner）。
//
// 只填空：Host 已经有的一项不覆盖（接管之后以 Host 为准；App 重复调用是安全的）。请求与回复都不进日志，回复里只有名字。
// 凭据不在数据库里，所以也不进任何备份（备份只有数据库快照、图像与对话记录）。

// SecretImport 是一项要导入的凭据。
type SecretImport struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

// SecretImportResult 只有名字。
type SecretImportResult struct {
	Imported []string `json:"imported"`
	Skipped  []string `json:"skipped"`
}

// ImportDeviceSecrets 见本文件开头。
func (h *Host) ImportDeviceSecrets(items []SecretImport) (SecretImportResult, error) {
	result := SecretImportResult{Imported: []string{}, Skipped: []string{}}
	var credential, hostID []byte
	for _, item := range items {
		value := strings.TrimFunc(item.Value, unicode.IsSpace)
		switch item.Name {
		case secrets.NameAnthropic, secrets.NameOpenAI:
			if value == "" {
				result.Skipped = append(result.Skipped, item.Name)
				continue
			}
			if _, ok := secrets.APIKey(h.secrets, item.Name); ok {
				result.Skipped = append(result.Skipped, item.Name)
				continue
			}
			if err := secrets.SetAPIKey(h.secrets, item.Name, value); err != nil {
				return result, err
			}
			result.Imported = append(result.Imported, item.Name)
		case secrets.NameChatGPTCredential:
			credential = []byte(value)
		case secrets.NameChatGPTHostID:
			hostID = []byte(value)
		default:
			result.Skipped = append(result.Skipped, "unknown")
		}
	}
	if credential != nil || hostID != nil {
		imported, err := h.chatgpt.ImportFromDevice(credential, hostID)
		if err != nil {
			return result, err
		}
		result.Imported = append(result.Imported, imported...)
		for _, name := range []string{secrets.NameChatGPTCredential, secrets.NameChatGPTHostID} {
			given := (name == secrets.NameChatGPTCredential && credential != nil) || (name == secrets.NameChatGPTHostID && hostID != nil)
			if given && !contains(imported, name) {
				result.Skipped = append(result.Skipped, name)
			}
		}
	}
	if len(result.Imported) > 0 {
		// 助手与记忆生成按新的凭据重新选模型。
		h.assistant.invalidate()
	}
	return result, nil
}

func contains(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

func (h *Host) registerSecretImport(mux *http.ServeMux, s *transport.Server) {
	mux.Handle("POST /v1/admin/secrets/import", s.Admin("POST /v1/admin/secrets/import", auth.RoleOwner,
		func(r *http.Request, _ auth.Caller) transport.AdminReply {
			var request struct {
				Items []SecretImport `json:"items"`
			}
			if !readJSON(r, &request) || len(request.Items) > 8 {
				return failed(http.StatusBadRequest, "invalid_argument")
			}
			result, err := h.ImportDeviceSecrets(request.Items)
			if err != nil {
				h.log.Error("secret import failed", "error_type", errorType(err))
				return failed(http.StatusInternalServerError, "secret_store")
			}
			h.log.Info("secrets imported from the device", "imported", len(result.Imported), "skipped", len(result.Skipped))
			return ok(result)
		}))
}
