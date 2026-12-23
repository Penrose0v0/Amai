package mcpserver

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"slices"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 权限限制的提示（ADR-0024）：只说明规则与这个客户端自己的授权，不说明这一次有没有内容被略去。
// 提示只要随被略去的内容变化，就等于承认它存在。所以：
//   - 每次成功的返回都带同一个 access 字段，由授权表算出，不看任何数据；
//   - 没有授权、不存在、等级不够、尚未分类，一律用同一句话回答；
//   - 内容块的标识不是数据库里的自增整数：连续的编号里缺一个，就说明有一块被略去。

// messageUnavailable 是读不到时唯一的回答。带上客户端自己的名字：用户据此知道在设置里改哪一个。
func messageUnavailable(principal domain.Principal) string {
	return "Nothing here is available to this client (" + principal.Identifier() + "). It may not exist, or it may not be open to this client; Amai does not say which. The user can review this client's access in Amai's settings."
}

// accessNote 是 access 字段里固定的说明。
const accessNote = "Results cover only what the user has opened to this client. Anything else may not exist or may not be open to it; Amai does not say which. memory_categories also applies to activity and screen history: what touches any other category, or has not been checked for categories yet, is left out the same way. The user can review this in Amai's settings."

// accessUnjudged 在现在不能判定类别时接在 accessNote 之后。这是配置状态：每次返回都一样，不说明有没有内容因此被略去。
const accessUnjudged = " Amai cannot check categories at the moment because no usable model is configured."

// access 是这个客户端的授权概况。只由授权表与配置决定。
func (s *Server) access(ctx context.Context, principal domain.Principal) (object, error) {
	categories := []string{}
	for _, category := range store.MemoryCategories() {
		granted, err := s.store.HasAccess(ctx, principal, domain.ScopeMemory(category))
		if err != nil {
			return nil, err
		}
		if granted {
			categories = append(categories, category)
		}
	}
	activity, err := s.store.HasAccess(ctx, principal, domain.ScopeActivity)
	if err != nil {
		return nil, err
	}
	screen, err := s.store.HasAccess(ctx, principal, domain.ScopeObservation)
	if err != nil {
		return nil, err
	}
	note := accessNote
	if (activity || screen) && len(categories) < len(store.MemoryCategories()) && (s.classifier == nil || !s.classifier.JudgesTopics(ctx)) {
		note += accessUnjudged
	}
	return object{"memory_categories": categories, "activity": activity, "screen_history": screen, "note": note}, nil
}

// success 是一次成功的返回：结果加上 access 字段。
func (s *Server) success(ctx context.Context, principal domain.Principal, result object) (*mcp.CallToolResult, error) {
	access, err := s.access(ctx, principal)
	if err != nil {
		return nil, err
	}
	result["access"] = access
	return &mcp.CallToolResult{Content: []mcp.Content{&mcp.TextContent{Text: encodeSwiftJSON(result)}}}, nil
}

// blockIdentifier 是交给客户端的内容块标识：以 Hub 的密钥对（客户端，内部编号）做 HMAC，取前 64 位。
// 同一客户端里同一个块的标识不变（重启之后也不变），可以对照 get_evidence 与 get_observation；
// 看不出先后与缺号，两个客户端拿到的也对不上。没有工具接受它作为参数。
func (s *Server) blockIdentifier(principal domain.Principal, id int64) string {
	mac := hmac.New(sha256.New, s.identifierKey)
	var number [8]byte
	binary.BigEndian.PutUint64(number[:], uint64(id))
	mac.Write(number[:])
	mac.Write([]byte(principal.Identifier()))
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil)[:8])
}

// evidenceResults 把证据写成返回的格式。存储层按内部编号排列内容块；相邻的块改按交出去的标识排，不带出先后。
func (s *Server) evidenceResults(principal domain.Principal, links []store.EvidenceLink) []object {
	out := make([]object, 0, len(links))
	isBlock := func(item object) bool { return item["kind"] == "block" }
	for _, link := range links {
		id := link.Target.StorageID()
		if block, ok := link.Target.BlockID(); ok {
			id = s.blockIdentifier(principal, block)
		}
		out = append(out, object{"kind": link.Target.Kind(), "id": id, "role": string(link.Role)})
	}
	for start := 0; start < len(out); start++ {
		end := start
		for end < len(out) && isBlock(out[end]) && out[end]["role"] == out[start]["role"] {
			end++
		}
		if end > start {
			slices.SortFunc(out[start:end], func(a, b object) int { return strings.Compare(a["id"].(string), b["id"].(string)) })
			start = end - 1
		}
	}
	return out
}
