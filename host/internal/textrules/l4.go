package textrules

import "strings"

// L4RulesVersion 是 L4 规则集的版本，写进每个内容块的 cloud_check。
const L4RulesVersion = "rules-2"

// RedactionVersion 是凭据脱敏规则集的版本。
const RedactionVersion = 2

// 内容只留在本机模型范围内的应用：密码与密钥管理。以 "." 结尾的是前缀。
var localOnlyApps = []string{
	"com.1password.", "com.agilebits.", "com.bitwarden.", "com.lastpass.", "com.dashlane.", "org.keepassxc.",
	"com.apple.keychainaccess", "com.apple.Passwords", "com.apple.systempreferences.Passwords",
}

func matchesApp(bundleID string, list []string) bool {
	id := strings.ToLower(bundleID)
	for _, entry := range list {
		e := strings.ToLower(entry)
		if strings.HasSuffix(e, ".") {
			if strings.HasPrefix(id, e) {
				return true
			}
		} else if id == e || strings.HasPrefix(id, e+".") {
			return true
		}
	}
	return false
}

// IsCloudProhibited 对应 RuleCloudProhibitionDetector.isCloudProhibited：
// 应用是密码管理器（或用户追加的应用），或文字命中凭据字样。
func IsCloudProhibited(text, bundleID string, additionalApps []string) bool {
	if bundleID != "" && (matchesApp(bundleID, localOnlyApps) || matchesApp(bundleID, additionalApps)) {
		return true
	}
	return IsCredentialText(text)
}
