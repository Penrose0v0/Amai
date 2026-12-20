-- 设备认证与内容引用（ADR-0019 / 0021，docs/host-client-architecture.md §6.2）。全部是追加。

-- 设备公钥：P-256，X9.63 未压缩格式（65 字节）。登录时用它校验设备对一次性 nonce 的签名。
-- 同机自动登记的设备没有密钥，为 NULL。key_fingerprint 仍是它的 SHA-256（十六进制），用于显示与核对。
ALTER TABLE device ADD COLUMN public_key BLOB;

-- 按内容哈希解析"沿用上一次结果"的引用（TextContent.content_hash / AccessibilityContent.content_hash）：
-- content 原有的唯一索引以 context_id 开头，按哈希查找用不上它。
CREATE INDEX content_kind_hash ON content(kind, hash);
