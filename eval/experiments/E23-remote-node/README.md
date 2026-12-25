# E23 · 其他设备上的 Node 经 TLS 连接 Hub（阶段 6 的最小 PoC）

日期：2026-12-25。分支 `feat/remote-node-poc`。

## 问题

macOS Node 能不能用现有的契约、配对、设备密钥与发件箱连接**另一台机器**上的 Hub，断线、离线、崩溃之后数据不重不漏。
不包括配对界面、自动发现、多设备的记忆生成，也不包括把 App 接到远程 Hub。

## 做之前有什么、缺什么

| 部分 | 状态 |
|---|---|
| Hub 的 TLS 1.3 监听、自签身份、一次性配对码、P-256 挑战登录、短期令牌、角色 | 已有（`internal/auth`、`internal/transport`；`amai-hub serve --listen`、`amai-hub pair`） |
| Hub 的幂等、每流水位、缺口、墓碑、按设备区分的图像去重 | 已有（`internal/ingest`、`internal/store`） |
| Node 的持久化发件箱、上传器、退避重试 | 已有（`AmaiHubIngest`），与传输方式无关，没有改 |
| Node 的设备密钥、用配对码登记 | 已有（`DeviceKeyAuthenticator`、`HubEnrollment.pairingCode`），但没有 TLS 通道可用 |
| **Node 的 TCP/TLS 传输与证书指纹固定** | **缺**：`HubClient` 只会 Unix socket。本次补上（`HubEndpoint.remote`） |

安全模型没有变：仍是 host-client-architecture §6.2 与 E19 确定的方案。实现上有一处与 E19 的建议不同：E19 建议远程用 URLSession，
这里让现有的 `NWConnection` 加上 TLS，连接池、超时、流与错误处理只有一份代码。只接受 TLS 1.3；只认叶证书的 SHA-256；
关闭会话恢复（恢复时不出示证书，校验会被跳过）；没有指纹就构造不出远程地址，不存在"第一次连接时信任"。

## 怎样跑

```bash
swift build --package-path src/node/macos --scratch-path .build --build-system native --product amai-node-probe
(cd src/hub && go build -o ../../.build/poc/amai-hub ./cmd/amai-hub)
python3 eval/experiments/E23-remote-node/run.py --hub "$PWD/.build/poc/amai-hub" --probe "$PWD/.build/debug/amai-node-probe"
```

约 42 秒。一个 Hub 进程（回环 TLS，记忆生成关闭，HOME、数据、凭据都在临时目录），两个 `amai-node-probe` 进程，各有自己的身份、
发件箱与 TCP 代理。`amai-node-probe` 用正式的封装、发件箱、上传器、认证与传输，只有采集换成合成数据；退避缩短为 0.1–1 秒
（正式 1–300 秒）。回归测试在 `HubRemoteNodeTests`。

## 结果

38/38（`results.json`）；每台 720 批，A 删除其中 120 批，核对其余 1320 批、1650 个窗口、594 张图像。

| 场景 | 结果 |
|---|---|
| 配对 | 两台设备身份不同，只有 sensor；配对码不能重用；另一张证书的冒充 Hub 被拒绝，没有收到任何应用数据 |
| 并发上传 | 2×120 批同时上传，全部到达 |
| 断线重连 | A 断线 12 次（一半期间连不上）、B 的网络停住 3 秒，自动恢复 |
| 响应丢失 | Hub 已保存而 Node 没收到回复：重发后判为重复 |
| Hub 崩溃 | 上传途中 kill -9 三次；重启后令牌失效，两台用原来的密钥重新登录并续传 |
| 离线补传 | 各积压 120 批，A 在产生途中 kill -9 三次；先恢复 B，再恢复 A，全部补齐 |
| 幂等 | 旧发件箱在原来的流上与换成新流后各重放一次，数据库逐行不变 |
| 删除 | A 离线时删除自己的 120 批（一半已在 Hub 上、一半在发件箱里）：Hub 恢复后先删除再补传，这段时间一条不剩，上传没有停住；B 同一时间段的 120 批一条不少，也没有收到墓碑；删除之前的旧发件箱重放，被删的没有重新出现 |
| 完整性 | 每批、每个窗口恰好一份，设备、时间、标题、文字、图像字节都对；两台相同的文字只存一份；水位到最后一个序号，没有死信与缺口；线路、日志里没有明文 |
| 吊销 | 两台同时上传途中吊销 A：立即停止，没有送到的留在它自己的发件箱里；B 没有一次失败地传完；Hub 重启之后 A 仍被拒绝、已上报的数据还在，B 重新登录并继续上传；同一台机器用新的配对码可以重新配对，得到新的身份 |

**没有验证**：真实的两台机器与局域网（只用了回环地址）、macOS 的防火墙与"本地网络"权限、睡眠唤醒与换网络、IPv6、时钟偏差、
长时间运行、令牌到期（15 分钟）时的远程续期（有单元测试，没有在 TLS 上等过）、Hub 从备份恢复之后与远程设备的衔接。

## 发现的问题

1. **已解决（ADR-0025）：只有 sensor 的设备一旦有待执行的删除，上传就永久停住。** 上传器先补做 `EraseRange`，它只给 owner；被拒之后
   每 5 分钟重试，之前不发任何记录。现在这样的设备用 `EraseDeviceRange` 删除自己的数据。
2. **已解决：没有吊销设备的入口。** 现在有 Hub 本机的命令 `amai-hub devices list | revoke <标识>`（host-client-architecture §5.4）。
3. **App 监管的 Hub 固定 `--listen off`**，配置文件里写 `listen` 也会被命令行覆盖：远程 Node 只能连单独启动的 `amai-hub serve`。
4. **App 还不能连远程 Hub**：位置设置只有 socket，界面的读取、设置、导出按本机 Hub 与 owner 写成。
5. 配对的回复在途中丢失时，配对码已用掉，Hub 上留下一台没人持有密钥的设备；重新申请配对码即可，留下的那台可以吊销（显示"从未登录"），记录本身不删除。
6. 上传器对"被吊销 / 需要重新配对 / 证书变了"与网络故障的处理相同，都按退避一直重试（失败类别里能区分登录被拒）；将来的界面需要能说明原因。
7. **重新配对之后，旧发件箱里的积压传不上来。** 发件流属于开始它的那台设备（Hub 据此拒绝冒用），而重新配对得到的是新的身份，
   续用旧发件箱会一直被拒绝。现在要用新的目录；怎样把积压转到新的流上（或由用户选择丢弃），留到做配对界面时一起定。

## 双机验收

两台 Mac（Apple Silicon，macOS 15 以上），同一局域网或同一个覆盖网络。不使用日常实例。

1. **Hub 所在的 Mac**：启动隔离的 Hub，监听局域网地址（`<IP>` 换成这台的地址；防火墙询问时允许）：
   ```bash
   mkdir -p ~/amai-poc && touch ~/amai-poc/hub.toml
   AMAI_HUB_SECRETS=file AMAI_HUB_BACKUP_DIR=off .build/poc/amai-hub serve --config ~/amai-poc/hub.toml --data-dir ~/amai-poc/hub \
     --socket ~/amai-poc/h.sock --listen <IP>:47800 --memory-generation=off --mcp-listen off
   ```
2. **同一台**，另一个终端，每台设备申请一份配对信息（5 分钟有效，单次使用；含配对码，经可信的途径传过去）：
   ```bash
   .build/poc/amai-hub pair --config ~/amai-poc/hub.toml --data-dir ~/amai-poc/hub --socket ~/amai-poc/h.sock --roles sensor --json > invite.json
   ```
3. **另一台 Mac**：拷贝 `amai-node-probe` 与 `invite.json`，配对并上传：
   ```bash
   ./amai-node-probe pair --dir ~/amai-node --name laptop < invite.json
   ./amai-node-probe run --dir ~/amai-node --tag B --base $(date +%s) --through 500 --interval-ms 200
   ```
   记下 `--base` 的值，续跑时用同一个。Hub 所在的 Mac 上用另一个目录、`--tag A` 同时运行一个。
4. 上传途中分别：关掉另一台的 Wi-Fi 一分钟；合盖睡眠再唤醒；换一个网络再换回；重启 Hub。每次都应自动恢复。
5. 断网时以 `--no-wait` 继续产生到 1000 批，联网后再跑一次 `run --through 1000`，应补传完并以 `"records":0` 结束。
6. 核对：`amai-hub doctor --json`（参数同第 2 步）的 `integrity_problems` 为空、采集数等于两台之和；两台的 `status` 都没有死信与缺口。
7. 吊销：在 Hub 所在的 Mac 上 `amai-hub devices list`、`amai-hub devices revoke <另一台的标识>`（参数同第 2 步）。另一台的 `run` 应停止上传、
   以 `HubAuthError.unauthenticated` 失败；Hub 所在 Mac 上的那个 Node 照常。
8. 结束后停掉 Hub，删除 `~/amai-poc` 与 `~/amai-node`。
