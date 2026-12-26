-- 把主数据库从迁移 0009 撤回到 0008（0.5.0 的 452baba），保留升级之后记录的全部数据。只在 Hub 停着、另存一份之后执行（docs/switch-to-host.md）。
-- 0009 只加了一张表：哪个 Agent 可以操作哪台设备。旧版没有设备操控，去掉它不影响别的；再升级时要重新授权。
BEGIN IMMEDIATE;
DROP TABLE device_grant;
DELETE FROM host_migration WHERE version = 9;
COMMIT;
