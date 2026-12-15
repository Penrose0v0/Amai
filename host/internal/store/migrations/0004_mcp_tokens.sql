-- 对外 MCP 的客户端令牌（ADR-0019，docs/host-client-architecture.md §6.9、§7.6）。
-- 取代 Swift 时代 `amai-mcp --client <名称>` 的自报身份：客户端名由令牌决定，访问主体是 external:mcp:<客户端名>。
-- 授权（范围与等级上限）仍在 access_grant 里，与这张表无关；吊销令牌不删除授权，删除授权也不吊销令牌。
--
-- 只存令牌的 SHA-256，不存原文：原文只在签发时交给用户一次。
-- id：给界面与命令行用的短标识（列出、吊销），不是凭据。
-- revoked_at：吊销时间；吊销的行保留，用于列出与审计。
CREATE TABLE mcp_token (
    id TEXT PRIMARY KEY NOT NULL,
    client TEXT NOT NULL,
    token_hash BLOB NOT NULL UNIQUE,
    created_at REAL NOT NULL,
    revoked_at REAL
);

CREATE INDEX mcp_token_client ON mcp_token (client);
