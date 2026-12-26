package store

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 对外 MCP 的客户端令牌（ADR-0019，host-client-architecture §6.9）。
//
// Swift 时代客户端名由 `amai-mcp --client <名称>` 自报（Sources/AmaiMCPServer/main.swift:39），存储层信任它。
// Hub 化之后由 Hub 为每个外部客户端签发令牌：令牌决定客户端名，访问主体是 external:mcp:<客户端名>。
// 授权（范围与等级上限）仍在 access_grant 里，这里只管"这个请求是哪个客户端"。
//
//   - 只存 SHA-256：原文只在签发时返回一次，数据库被读走也得不到可用的令牌。
//   - 吊销立即生效：每个请求都查这张表，不在内存里缓存。
//   - 同一个客户端可以有多个有效令牌（换令牌时先签新的、再吊销旧的）。

//go:embed migrations/0004_mcp_tokens.sql
var mcpTokensSQL string

// applyMCPTokens 是第四条迁移：mcp_token 表。
func applyMCPTokens(tx *sql.Tx, _ float64) error {
	for _, st := range splitSchema(mcpTokensSQL) {
		if _, err := tx.Exec(st.sql); err != nil {
			return fmt.Errorf("mcp-tokens statement %q: %w", firstLine(st.sql), err)
		}
	}
	return nil
}

// applyMCPTokenDevice 是第八条迁移：令牌签发给哪台设备。
func applyMCPTokenDevice(tx *sql.Tx, _ float64) error {
	for _, st := range splitSchema(mcpTokenDeviceSQL) {
		if _, err := tx.Exec(st.sql); err != nil {
			return fmt.Errorf("mcp-token-device statement %q: %w", firstLine(st.sql), err)
		}
	}
	return nil
}

// mcpTokenPrefix 让令牌在日志、配置文件里一眼可认（便于用户发现误贴的位置）。
const mcpTokenPrefix = "amai_mcp_"

// MaxMCPClientNameLength 是客户端名的最大长度（与 Swift 的 `--client` 截断长度相同）。
const MaxMCPClientNameLength = 64

// MCPToken 是一个已签发的令牌的记录。不含令牌原文与哈希。
type MCPToken struct {
	// ID 是短标识，用于列出与吊销；不是凭据。
	ID     string
	Client string
	// DeviceID 是签发给哪台设备；为空表示 Hub 所在的机器。只说明来源，吊销设备不影响它（ADR-0026）。
	DeviceID string
	// Fingerprint 是令牌 SHA-256 的前 8 个字节（十六进制）：持有令牌的一方据此认出哪一条记录是自己手里的。
	// 令牌有 256 位随机数，这几个字节推不出它。
	Fingerprint string
	// CreatedAt 是签发时间。
	CreatedAt time.Time
	// RevokedAt 为 nil 表示仍然有效。
	RevokedAt *time.Time
}

// ValidMCPClientName 报告客户端名是否可用：1–64 个字符，只有字母、数字与 `-_.`。
// 与 Swift 对 `--client` 的过滤规则相同（main.swift:39）：它会成为授权表里的主体名，也会出现在给用户看的提示里。
// 这里不静默过滤，不合规的名称直接拒绝签发。
func ValidMCPClientName(name string) bool {
	if name == "" || utf8.RuneCountInString(name) > MaxMCPClientNameLength {
		return false
	}
	for _, r := range name {
		if !unicode.IsLetter(r) && !unicode.IsNumber(r) && !strings.ContainsRune("-_.", r) {
			return false
		}
	}
	return true
}

func mcpTokenHash(token string) []byte {
	sum := sha256.Sum256([]byte(token))
	return sum[:]
}

func mcpTokenFingerprint(hash []byte) string { return hex.EncodeToString(hash[:min(8, len(hash))]) }

// IssueMCPToken 为客户端签发一个新令牌，返回令牌原文（只此一次）与它的记录。deviceID 为空表示 Hub 所在的机器。
// 客户端名不合规时返回 domain.ErrInvalidWrite。
func (s *Store) IssueMCPToken(ctx context.Context, client, deviceID string, now time.Time) (string, MCPToken, error) {
	if !ValidMCPClientName(client) {
		return "", MCPToken{}, domain.InvalidWrite("mcp client name must be 1-64 letters, digits, '-', '_' or '.'")
	}
	var secret [32]byte
	var id [8]byte
	if _, err := rand.Read(secret[:]); err != nil {
		return "", MCPToken{}, err
	}
	if _, err := rand.Read(id[:]); err != nil {
		return "", MCPToken{}, err
	}
	token := mcpTokenPrefix + base64.RawURLEncoding.EncodeToString(secret[:])
	record := MCPToken{ID: "t-" + hex.EncodeToString(id[:]), Client: client, DeviceID: deviceID, Fingerprint: mcpTokenFingerprint(mcpTokenHash(token)),
		CreatedAt: fromUnix(toUnix(now))}
	err := s.write(ctx, func(tx *sql.Tx) error {
		_, err := tx.Exec("INSERT INTO mcp_token (id, client, token_hash, created_at, device_id) VALUES (?, ?, ?, ?, NULLIF(?, ''))",
			record.ID, record.Client, mcpTokenHash(token), toUnix(now), record.DeviceID)
		return err
	})
	if err != nil {
		return "", MCPToken{}, err
	}
	return token, record, nil
}

// MCPTokenClient 返回令牌对应的客户端名。令牌不存在或已吊销时 ok 为 false。
func (s *Store) MCPTokenClient(ctx context.Context, token string) (client string, ok bool, err error) {
	if !strings.HasPrefix(token, mcpTokenPrefix) {
		return "", false, nil
	}
	err = s.read(ctx, func(tx *sql.Tx) error {
		err := tx.QueryRow("SELECT client FROM mcp_token WHERE token_hash = ? AND revoked_at IS NULL", mcpTokenHash(token)).Scan(&client)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err == nil {
			ok = true
		}
		return err
	})
	if err != nil || !ok {
		return "", false, err
	}
	return client, true, nil
}

// MCPTokens 列出全部令牌（包括已吊销的），按签发时间。
func (s *Store) MCPTokens(ctx context.Context) ([]MCPToken, error) {
	var out []MCPToken
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryRows(tx, func(rows *sql.Rows) (MCPToken, error) {
			var t MCPToken
			var created float64
			var revoked sql.NullFloat64
			var device sql.NullString
			var hash []byte
			if err := rows.Scan(&t.ID, &t.Client, &created, &revoked, &device, &hash); err != nil {
				return t, err
			}
			t.DeviceID, t.Fingerprint = device.String, mcpTokenFingerprint(hash)
			t.CreatedAt = fromUnix(created)
			if revoked.Valid {
				at := fromUnix(revoked.Float64)
				t.RevokedAt = &at
			}
			return t, nil
		}, "SELECT id, client, created_at, revoked_at, device_id, token_hash FROM mcp_token ORDER BY created_at, id")
		return err
	})
	return out, err
}

// RevokeMCPToken 吊销一个令牌。已吊销或不存在时返回 false。
func (s *Store) RevokeMCPToken(ctx context.Context, id string, now time.Time) (bool, error) {
	var changed int64
	err := s.write(ctx, func(tx *sql.Tx) error {
		result, err := tx.Exec("UPDATE mcp_token SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL", toUnix(now), id)
		if err != nil {
			return err
		}
		changed, err = result.RowsAffected()
		return err
	})
	return changed > 0, err
}

// RevokeMCPClient 吊销一个客户端的全部有效令牌，返回吊销的个数。授权表不受影响。
func (s *Store) RevokeMCPClient(ctx context.Context, client string, now time.Time) (int, error) {
	var changed int64
	err := s.write(ctx, func(tx *sql.Tx) error {
		result, err := tx.Exec("UPDATE mcp_token SET revoked_at = ? WHERE client = ? AND revoked_at IS NULL", toUnix(now), client)
		if err != nil {
			return err
		}
		changed, err = result.RowsAffected()
		return err
	})
	return int(changed), err
}
