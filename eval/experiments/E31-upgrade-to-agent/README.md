# E31：从 0.5.0 升级到助手由 Amai Agent 驱动的版本，再退回

2026-12-27。问题：日常实例（0.5.0 的 `452baba`）换成这个分支的包，会不会动到原有的数据；要退回时怎样做，升级之后的数据才不丢。

两个都是真实的正式包（`scripts/switch/build-official.sh`），在 /tmp 下的替身布局里用 `scripts/switch/switch-daily.sh` 升级 → 退回 → 再升级，
每一步都启动 App。数据是合成的，做法与 [E27](../E27-upgrade-rollback/README.md) 相同。结果见 [results.txt](results.txt)。

```sh
python3 run.py --old <0.5.0 的 Amai.app> --new <新的 Amai.app> --fixture <仓库>/src/node/macos/Tests/AmaiBenchmarkTests/Fixtures/frozen-v0.3-store/amai.sqlite.gz
```

## 结果

- **升级**：只多一张空表 `device_grant`（迁移 `0009`）；原有的行逐表相同，包括记忆、外部 Agent 的令牌与授权、原来给内置助手的授权。
  内置助手的旧对话读得到，没有谁自动得到操作设备的权限。
- **只换回旧包**：0.5.0 的 Hub 拒绝打开新库，数据库的内容不变。
- **退回**：换回旧包（不启动）→ [reverse-0009.sql](reverse-0009.sql) → 启动。表结构与升级前相同，升级后写的都在、删掉的没有回来，
  内置助手的旧对话与原来选的模型还在，马上可以接着用。失去的只有设备操控的授权。
- 之后可以再升级。

步骤写在 [docs/switch-to-host.md](../../../docs/switch-to-host.md)。

## 彩排中发现并修复的

- App 每次启动会把"没有本机文件"的 MCP 令牌当作丢失，换发新的、作废原来的（0.5.0 就有）。照 [docs/mcp.md](../../../docs/mcp.md) 把令牌交给
  另一台机器、删掉本机那份的用户，下次启动 App 之后那边就读不到个人记忆了。新版不再作废它。退回 0.5.0 时仍会遇到，那边要重新签发一次。

## 局限

- 合成库只有几条感知数据。`0009` 只建一张空表，耗时与数据量无关。
- 没有在日常数据库的副本上运行过。正式标识符的权限（屏幕录制、辅助功能）与钥匙串是否沿用，部署时核对；两个包的签名身份相同。
