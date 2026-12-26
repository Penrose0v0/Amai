-- 把主数据库从迁移 0008 撤回到 0006（v0.4.0），保留升级之后记录的全部数据。只在 Hub 停着、另存一份之后执行（docs/switch-to-host.md）。
-- 两条迁移都只是加了一列。旧版不认识"限于一台设备"：留着会被当成对全部设备生效，所以先去掉这样的墓碑与其他设备的令牌
--（v0.4.0 没有其他设备）。墓碑日志 tombstones.journal 里带 "device" 的行也要去掉，这个文件不在数据库里。
BEGIN IMMEDIATE;
DELETE FROM tombstone WHERE device_id IS NOT NULL;
DELETE FROM mcp_token WHERE device_id IS NOT NULL;
ALTER TABLE tombstone DROP COLUMN device_id;
ALTER TABLE mcp_token DROP COLUMN device_id;
DELETE FROM host_migration WHERE version IN (7, 8);
COMMIT;
