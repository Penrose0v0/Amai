-- 对外 MCP 的令牌签发给哪台设备（ADR-0026：每台设备、每个 Agent 独立授权、独立吊销）。
--
-- 同一个客户端名可以在几台设备上各有令牌；设备只补签、替换自己的那一份，不动别的设备的。
-- device_id 为 NULL：Hub 所在的机器（此前签发的，以及经本机令牌签发的）。
-- 没有外键：吊销设备不连带吊销它的 Agent 的令牌，这一列只说明来源。
ALTER TABLE mcp_token ADD COLUMN device_id TEXT;
