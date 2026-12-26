package textrules

import (
	"strconv"
	"strings"
)

// L4RulesVersion 是 L4 规则集的版本，写进每个内容块的 cloud_check。
//
// 每个 Node 上报自己用的版本：Hub 接受不比自己新的（internal/ingest），并用自己的规则复检，所以先升级 Hub、再升级 Node。
// 改了规则就升级它（连同 l4RulesNumber），同时更新 Swift、Rust 的实现与一致性向量 src/proto/conformance/textrules/l4apps.json。
const L4RulesVersion = "rules-3"

// l4RulesNumber 是 L4RulesVersion 里的数字。
const l4RulesNumber = 3

// credentialTextSince 是凭据字样（IsCredentialText）最近一次变化的版本：从它起各版本对文字的判定相同，之后的版本只增加了应用。
// 改动凭据字样时把它改成新的版本号，已经保存的内容就会全部重新检测。
const credentialTextSince = 2

// RedactionVersion 是凭据脱敏规则集的版本。
const RedactionVersion = 2

// localOnlyApp 是一个密码或密钥管理应用：里面的内容绝不发给云端模型。
type localOnlyApp struct {
	// id 是平台内的应用标识，比较时不分大小写；以 "." 结尾的是前缀。
	// macOS 是 bundle id；Windows 是可执行文件名，打包应用是 AUMID（<包名>_<发布者散列>!<应用>）。
	id string
	// since：从哪一版规则起在名单里。
	since int
}

// localOnlyApps 是各平台共用的一张表：不看内容来自哪个平台，几种标识的形式不会相撞。
//
// Windows 的打包应用按包名里的发布者前缀匹配，不写发布者散列：同一个应用从商店安装与从官网安装时散列不同。
var localOnlyApps = []localOnlyApp{
	{"com.1password.", 2}, {"com.agilebits.", 2}, {"com.bitwarden.", 2}, {"com.lastpass.", 2}, {"com.dashlane.", 2},
	{"org.keepassxc.", 2}, {"com.apple.keychainaccess", 2}, {"com.apple.Passwords", 2}, {"com.apple.systempreferences.Passwords", 2},

	{"1Password.exe", 3}, {"Agilebits.", 3}, {"Bitwarden.exe", 3}, {"8bitSolutionsLLC.", 3},
	{"LastPass.", 3}, {"LastPass for Desktop.exe", 3}, {"Dashlane.exe", 3}, {"KeePassXC.exe", 3}, {"KeePass.exe", 3},
}

// matchesApp 报告应用标识（已转成小写）是不是名单里的这一条，或它的下级。
func matchesApp(id, entry string) bool {
	e := strings.ToLower(entry)
	if strings.HasSuffix(e, ".") {
		return strings.HasPrefix(id, e)
	}
	return id == e || strings.HasPrefix(id, e+".")
}

// isLocalOnly 报告应用（已转成小写）在不在第 version 版的名单里。
func isLocalOnly(id string, version int) bool {
	for _, app := range localOnlyApps {
		if app.since <= version && matchesApp(id, app.id) {
			return true
		}
	}
	return false
}

// IsCloudProhibited 对应 RuleCloudProhibitionDetector.isCloudProhibited：
// 应用是密码管理器（或用户追加的应用），或文字命中凭据字样。
func IsCloudProhibited(text, appID string, additionalApps []string) bool {
	if appID != "" {
		id := strings.ToLower(appID)
		if isLocalOnly(id, l4RulesNumber) {
			return true
		}
		for _, entry := range additionalApps {
			if matchesApp(id, entry) {
				return true
			}
		}
	}
	return IsCredentialText(text)
}

// EarlierRules 是一个较早的规则版本，它对文字的判定与当前版本相同，只是应用名单短一些。
type EarlierRules struct{ number int }

// EarlierRulesWithSameText 列出这样的版本。由它们检测过的内容，只有 Misses 的应用里的需要重新检测。
func EarlierRulesWithSameText() []EarlierRules {
	var out []EarlierRules
	for n := credentialTextSince; n < l4RulesNumber; n++ {
		out = append(out, EarlierRules{n})
	}
	return out
}

// Version 是它的版本号（cloud_check 里的写法）。
func (r EarlierRules) Version() string { return "rules-" + strconv.Itoa(r.number) }

// Misses 报告应用在当前的名单里、而在它的名单里还没有。
func (r EarlierRules) Misses(appID string) bool {
	id := strings.ToLower(appID)
	return isLocalOnly(id, l4RulesNumber) && !isLocalOnly(id, r.number)
}
