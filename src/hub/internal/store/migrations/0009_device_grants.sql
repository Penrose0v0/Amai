-- 设备操控的授权（ADR-0031）：哪个外部 Agent 可以在哪台设备上用哪项能力。
--
-- 与 access_grant 分开：那里管能读到用户的哪些内容，这里管能在哪台设备上做什么，两者互不包含。
-- 没有行就是没有授权。吊销设备时删掉它的行。
CREATE TABLE device_grant (
    principal TEXT NOT NULL,
    device_id TEXT NOT NULL REFERENCES device(id) ON DELETE CASCADE,
    capability TEXT NOT NULL,
    mode TEXT NOT NULL,
    updated_at REAL NOT NULL,
    PRIMARY KEY (principal, device_id, capability)
);
