# E32：在日常数据库的副本上换成跨平台 Node 的包，再换回来

2026-12-28，用户同意。问题：日常实例（0.6.0）换成跨平台 Node 的包时，包里的 Hub 也换成集成分支的那一份；它打开日常的数据库会不会改动原有的数据，换回来要不要处理，
删掉的会不会回来。

隔离与清理和 [E28](../E28-daily-copy-rehearsal/README.md) 相同：原数据只读，副本上的 Hub 在沙箱里（没有网络、只能写副本目录、读不到主目录、不能启动别的程序），记忆生成关闭；
只输出数量、耗时、表名与列名；结束时删除副本。结果见 [results.txt](results.txt)。

```sh
python3 run.py --source "$HOME/Library/Application Support/Amai" --old /Applications/Amai.app/Contents/MacOS/amai-hub --new <新包>/Contents/MacOS/amai-hub
```

## 结果

库 1.92 GB、2,523 万行、19.9 万次采集、10.1 万张图像。

- **换上**：直接打开，没有新的迁移，表结构相同；原有的行逐表相同，经接口读到的结果相同。L4 规则从 `rules-2` 到 `rules-3` 只多了几个 Windows 应用，库里没有它们，
  复检没有改任何一行。启动到就绪 0.44 秒，与原来的 Hub 相同。
- **换回**：直接打开，不用处理数据库。带 `rules-3` 的行按旧规则重新检测一遍，隐私等级没有变；换回之前写的都在，删掉的没有回来。
- **强制结束**：删除返回之后立刻强制结束新的 Hub，再打开时完整，删掉的没有回来。

## 局限

- 只演练了 Hub 与数据库。应用本身的接管（配置、偏好、发件箱、钥匙串、登录项）由 `scripts/node/verify-takeover.mjs` 用合成数据与打好的包验证，见 [docs/node-migration.md](../../../docs/node-migration.md)。
- `rules-3` 的行是把最近的 20,000 个内容块改标成那样，不是新的 Node 送来的。
- 记忆生成、助手与 Amai Agent 没有运行。
