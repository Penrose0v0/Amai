package memorygen

import (
	"errors"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 读取类工具共用的小件。工具只做三件事：把参数变成查询、带着这次运行的访问主体去查、把结果排成紧凑的文本
// （ObservationTools.swift:6-10）。权限不在工具里判断：存储层按访问主体过滤，工具拿到的已经是这个主体有权看到的内容；
// 工具负责把"披露了什么等级的内容"记到 RunReadLedger。

// toolLocation 是工具里的"本地时间"所在的时区；没有给时按 time.Local（Swift 的默认值 TimeZone.current）。
func toolLocation(environment ToolEnvironment) *time.Location {
	if environment.Location != nil {
		return environment.Location
	}
	return time.Local
}

// isAccessDenied：存储层报告"这个主体没有这个范围的授权"（Swift 的 StoreError.accessDenied）。
// 工具把它变成给模型的失败说明；其余的错误原样返回，模型只会看到"工具内部出错"。
func isAccessDenied(err error) bool {
	return errors.Is(err, domain.ErrAccessDenied)
}

// intArgument 对应 `arguments.int(key) ?? fallback`。取值范围已由 schema 限定。
func intArgument(arguments toolloop.Arguments, key string, fallback int) int {
	if value, ok := arguments.Int(key); ok {
		return int(value)
	}
	return fallback
}

// matchArgument 对应 `arguments.string("match") == "any" ? .any : .all`。
func matchArgument(arguments toolloop.Arguments) store.MatchMode {
	if value, ok := arguments.String("match"); ok && value == "any" {
		return store.MatchAny
	}
	return store.MatchAll
}

// boolArgument 对应 `arguments.bool(key) == true`。
func boolArgument(arguments toolloop.Arguments, key string) bool {
	value, ok := arguments.Bool(key)
	return ok && value
}

// recordRead 把一次读取披露的等级记进账本。
func recordRead(environment ToolEnvironment, disclosure store.Disclosure) {
	if environment.Ledger != nil {
		environment.Ledger.Record(disclosure)
	}
}

// userOrigin、importOrigin 是 origin 列里的固定取值（WriteAuthor.user / .importer 的 storageValue）。
var (
	userOrigin   = domain.AuthorUser().StorageValue()
	importOrigin = domain.AuthorImporter().StorageValue()
)

// toolActivityID 对应 ActivityTools.activityID（ActivityTools.swift:137-141）：模型常把方括号里的前缀一起抄过来。
// 不是 UUID 时 ok 为 false。raw 没有给时传 present = false。
func toolActivityID(raw string, present bool) (id string, ok bool) {
	if !present {
		return "", false
	}
	id = trimWhitespace(raw)
	if hasCharacterPrefix(id, "a:") {
		id = id[2:]
	}
	return normalizeUUID(id)
}

// 记忆与人物的标识用 writer_people.go 的 writeMemoryID（MemoryTools.memoryID）与 writePersonID（PersonTools.personID）：
// 读取工具与写入共用同一份容错规则。
