package store

import (
	"bytes"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 对外 MCP 的客户端令牌：签发、查找、列出、吊销；数据库里只有哈希。
func TestMCPTokens_IssueLookupRevoke(t *testing.T) {
	s := openStore(t)
	token, record, err := s.IssueMCPToken(ctxBg, "claude-desktop", "", at(0))
	noError(t, err)
	if !strings.HasPrefix(token, mcpTokenPrefix) || len(token) < 40 {
		t.Fatalf("unexpected token shape (length %d)", len(token))
	}
	equal(t, "client", record.Client, "claude-desktop")
	equal(t, "created", record.CreatedAt.Equal(at(0)), true)

	client, ok, err := s.MCPTokenClient(ctxBg, token)
	noError(t, err)
	equal(t, "found", ok, true)
	equal(t, "client", client, "claude-desktop")

	// 未知的、改了一个字符的、没有前缀的、空的令牌都不对应任何客户端。
	for _, bad := range []string{"", "amai_mcp_", token[:len(token)-1] + "x", strings.TrimPrefix(token, mcpTokenPrefix), token + " "} {
		_, ok, err := s.MCPTokenClient(ctxBg, bad)
		noError(t, err)
		equal(t, "bad token accepted", ok, false)
	}

	// 原文不在数据库里，只有哈希。
	raw := count(t, s, "SELECT COUNT(*) FROM mcp_token WHERE token_hash = ?", mcpTokenHash(token))
	equal(t, "hash stored", raw, 1)
	if filesContain(t, s.Directory(), token) {
		t.Fatal("the token text was written to the database files")
	}

	// 同一个客户端的第二个令牌；另一个客户端。
	second, _, err := s.IssueMCPToken(ctxBg, "claude-desktop", "", at(10))
	noError(t, err)
	other, _, err := s.IssueMCPToken(ctxBg, "atd", "", at(20))
	noError(t, err)
	if second == token || bytes.Equal(mcpTokenHash(second), mcpTokenHash(token)) {
		t.Fatal("two issues returned the same token")
	}

	tokens, err := s.MCPTokens(ctxBg)
	noError(t, err)
	equal(t, "listed", len(tokens), 3)
	equal(t, "order", tokens[0].ID, record.ID)
	equal(t, "order", tokens[2].Client, "atd")

	// 吊销一个：立即失效；另一个照常。重复吊销返回 false。
	revoked, err := s.RevokeMCPToken(ctxBg, record.ID, at(30))
	noError(t, err)
	equal(t, "revoked", revoked, true)
	_, ok, _ = s.MCPTokenClient(ctxBg, token)
	equal(t, "revoked token accepted", ok, false)
	_, ok, _ = s.MCPTokenClient(ctxBg, second)
	equal(t, "second token", ok, true)
	again, err := s.RevokeMCPToken(ctxBg, record.ID, at(40))
	noError(t, err)
	equal(t, "revoked twice", again, false)
	missing, err := s.RevokeMCPToken(ctxBg, "t-nope", at(40))
	noError(t, err)
	equal(t, "revoke missing", missing, false)

	// 按客户端吊销：只动这个客户端的有效令牌。
	n, err := s.RevokeMCPClient(ctxBg, "claude-desktop", at(50))
	noError(t, err)
	equal(t, "revoked for client", n, 1)
	_, ok, _ = s.MCPTokenClient(ctxBg, second)
	equal(t, "second after client revoke", ok, false)
	client, ok, _ = s.MCPTokenClient(ctxBg, other)
	equal(t, "other client", ok && client == "atd", true)

	tokens, err = s.MCPTokens(ctxBg)
	noError(t, err)
	if tokens[0].RevokedAt == nil || !tokens[0].RevokedAt.Equal(at(30)) || tokens[2].RevokedAt != nil {
		t.Fatal("revocation times are wrong")
	}
}

func TestMCPTokens_ClientNames(t *testing.T) {
	s := openStore(t)
	for _, good := range []string{"default", "claude-desktop", "atd", "a.b_c-1", "客户端", strings.Repeat("x", 64)} {
		if !ValidMCPClientName(good) {
			t.Fatalf("%q rejected", good)
		}
	}
	for _, bad := range []string{"", " ", "a b", "../x", "a:b", "x/y", strings.Repeat("x", 65), "emoji😀"} {
		if ValidMCPClientName(bad) {
			t.Fatalf("%q accepted", bad)
		}
		_, _, err := s.IssueMCPToken(ctxBg, bad, "", at(0))
		expectError(t, err, domain.ErrInvalidWrite)
	}
	equal(t, "nothing issued", count(t, s, "SELECT COUNT(*) FROM mcp_token"), 0)
}

// 令牌在重新打开之后仍然有效（存在数据库里，不在内存里）。
func TestMCPTokens_SurviveReopen(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	token, _, err := s.IssueMCPToken(ctxBg, "atd", "", at(0))
	noError(t, err)
	noError(t, s.Close())
	reopened := openStoreAt(t, dir)
	client, ok, err := reopened.MCPTokenClient(ctxBg, token)
	noError(t, err)
	equal(t, "after reopen", ok && client == "atd", true)
}

// 令牌记在签发给的设备名下；同一个客户端在两台设备上各有一份，吊销一份不影响另一份。
func TestMCPTokens_RecordTheDeviceTheyWereIssuedTo(t *testing.T) {
	s := openStore(t)
	here, local, err := s.IssueMCPToken(ctxBg, "claude-code", "", at(0))
	noError(t, err)
	_, remote, err := s.IssueMCPToken(ctxBg, "claude-code", "laptop", at(1))
	noError(t, err)
	tokens, err := s.MCPTokens(ctxBg)
	noError(t, err)
	equal(t, "tokens", len(tokens), 2)
	equal(t, "local device", tokens[0].DeviceID, "")
	equal(t, "remote device", tokens[1].DeviceID, "laptop")
	equal(t, "fingerprint", tokens[0].Fingerprint, local.Fingerprint)
	equal(t, "fingerprint from the token", tokens[0].Fingerprint, mcpTokenFingerprint(mcpTokenHash(here)))
	equal(t, "fingerprint length", len(tokens[0].Fingerprint), 16)

	_, err = s.RevokeMCPToken(ctxBg, remote.ID, at(2))
	noError(t, err)
	_, ok, err := s.MCPTokenClient(ctxBg, here)
	noError(t, err)
	equal(t, "the other device's token", ok, true)
}
