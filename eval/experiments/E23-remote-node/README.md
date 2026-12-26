# E23 · 其他设备上的 Node 经 TLS 连接 Hub（阶段 6 的最小 PoC）

日期：2026-12-25（单机）、2026-12-26（双机）。分支 `feat/remote-node-poc`。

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

以上只用回环地址；两台机器上的结果见下面的「双机验收」。

## 发现的问题

1. **已解决（ADR-0025）：只有 sensor 的设备一旦有待执行的删除，上传就永久停住。** 上传器先补做 `EraseRange`，它只给 owner；被拒之后
   每 5 分钟重试，之前不发任何记录。现在这样的设备用 `EraseDeviceRange` 删除自己的数据。
2. **已解决：没有吊销设备的入口。** 现在有 Hub 本机的命令 `amai-hub devices list | revoke <标识>`（host-client-architecture §5.4）。
3. **已解决：App 监管的 Hub 固定 `--listen off`。** 现在可以在运行中打开网络监听（设置的「设备」页）。
4. **已解决：App 还不能连远程 Hub。** 见 [E24](../E24-remote-app/README.md)。
5. 配对的回复在途中丢失时，配对码已用掉，Hub 上留下一台没人持有密钥的设备；重新申请配对码即可，留下的那台可以吊销（显示"从未登录"），记录本身不删除。
6. 上传器对"被吊销 / 需要重新配对 / 证书变了"与网络故障的处理相同，都按退避一直重试（失败类别里能区分登录被拒）；App 的连接监视单独区分并说明原因。
7. **重新配对之后，旧发件箱里的积压传不上来。** 发件流属于开始它的那台设备（Hub 据此拒绝冒用），而重新配对得到的是新的身份，
   续用旧发件箱会一直被拒绝。已解决：保留旧发件箱、由用户确认后恢复（ADR-0026），做法见 [remote-app-plan.md](../../../docs/remote-app-plan.md) §2。

## 双机验收

2026-12-26，两台 Apple Silicon 的 MacBook（macOS 27），经 Tailscale 直连（同一 Wi-Fi，往返约 9 毫秒）。隔离的 Hub 与 Node B 在一台上，
Node A 在另一台上直接连接 Hub 的 Tailscale 地址；数据全部是合成的，没有用到日常实例。

```bash
python3 eval/experiments/E23-remote-node/two_machines.py --ssh <主机> --address <那台的 Tailscale IP> --hub "$PWD/.build/poc/amai-hub" --probe "$PWD/.build/debug/amai-node-probe"
python3 eval/experiments/E23-remote-node/two_machines.py …（同上） --soak-minutes 18
```

另一台只需要能用密钥 SSH 登录，不必装开发工具；脚本把程序拷到它主目录下的临时目录，结束后删除。核对的逻辑与 `run.py` 相同，
不同的是进程真的在两台机器上，**断网是真的关掉 Hub 那台的 Wi-Fi 一分钟**（由它自己的脚本恢复）。

39/39，246 秒（`results-two-machines.json`）；每台 1400 批，A 删除其中 200 批，核对其余 2600 批、3250 个窗口、1170 张图像。与单机不同或新增的部分：

| 场景 | 结果 |
|---|---|
| 连接 | Hub 只监听指定的 Tailscale 地址；从 Hub 一侧看到 A 从另一台的地址直接连接；冒充的 Hub 被拒绝 |
| Hub 那台的 Wi-Fi 断开一分钟 | A 有 63 秒连不上，积压到 235 条，恢复后自动补齐；与 Hub 同机的 B 没有一次失败 |
| A 的进程停住 30 秒再继续 | 自动接着传完 |
| Hub 三次 kill -9、离线补传、重放、删除、完整性 | 与单机相同，全部通过 |
| 吊销远程的 A | 立即停止，剩下的 146 批留在它自己的发件箱里；B 照常传完；Hub 重启之后仍然如此 |
| 连续上传 18 分钟（`results-soak.json`，7/7） | 两台各 1080 批，没有一次失败；令牌在第 12 分钟到期之前自动续期 |

"响应丢失"需要在中间放代理，只在单机的 `run.py` 里测。

**仍没有验证**：

- 真的合盖睡眠与唤醒（用停住进程 30 秒代替，不等于睡眠）；换到另一个网络再换回；Hub 所在机器重启。这几项要有人在机器旁边操作。
- macOS 的"本地网络"权限：这里的程序由终端与 SSH 启动，不能代表 App。两台的防火墙都没有参与（Hub 那台关着）。
- 不经 Tailscale 的局域网地址、IPv6、经中继的慢速链路、明显的时钟偏差；超过 18 分钟的运行；Hub 从备份恢复之后与远程设备的衔接。

手动补做时：用 `two_machines.py --keep` 同样的参数起 Hub，或按 `src/hub/README.md` 用 `amai-hub serve --listen <IP>:47800` 起一个隔离的 Hub，
`amai-hub pair --roles sensor --json` 的输出交给另一台的 `amai-node-probe pair`，再用 `run --interval-ms 200` 持续上传，期间睡眠、换网络、重启，
最后看 `run` 以 `"records":0` 结束、`amai-hub doctor --json` 的 `integrity_problems` 为空。

## 跨平台的 Node

2026-12-27，同一个脚本换成 Rust 的 `amai-node-probe`（`cargo build -p amai-node-probe`，在 `src/node`）：

| 运行 | 结果 |
|---|---|
| 两台都是 Rust | 38/38 |
| 同一个目录每启动一次换一个实现（`--probe <Swift 的> --probe <Rust 的>`）：A 从 Swift 开始，B 从 Rust 开始，各换过十来次 | 38/38 |

后一种核对的是换版本与换回去：一个版本写下的身份、连接、发件箱（包括产生数据途中被 kill -9 的）与待执行的删除，另一个版本原样接着用，
不重新配对，不丢、不重，被删的不会重新出现。
