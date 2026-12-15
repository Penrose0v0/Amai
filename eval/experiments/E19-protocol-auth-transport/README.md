# E19 · 通信协议、设备认证与同机传输的原型验证

日期：2026-12-15。对应 `docs/host-client-architecture.md` §6.1–§6.3 与验证项 V11。原型代码，与正式代码隔离。

环境：macOS 27.2（Apple M5 Pro），Go 1.27.5，Swift 6.4.2，connect-go v1.21.1，buf 1.76.0。

## 做了什么

- `proto/`：最小契约（配对、挑战、登录、提交批次、订阅），`buf lint` 与 `buf generate` 生成 Go 代码。
- `go/host`：Connect 服务端，同时监听 Unix socket（HTTP/1.1）与回环 TCP（TLS 1.3，自签 P-256 证书，HTTP/2）。
- `go/client`：Go 客户端（connect-go），覆盖正常路径与各拒绝路径。
- `swift/main.swift`：Swift 客户端，**只用系统框架**（Foundation、CryptoKit、Network、Security），不依赖 connect-swift：URLSession 走 TLS 并按证书指纹固定；Network.framework 的 `NWConnection` 走 Unix socket。

## 结果

| 验证点 | Go 客户端 | Swift 客户端 |
|---|---|---|
| 错误的 Host 指纹连不上 | 是 | 是 |
| 错误的配对码、配对码重复使用被拒 | `permission_denied` | — |
| 设备密钥（P-256）对 nonce 签名登录 | 通过 | 通过：CryptoKit 的 DER 签名被 Go 的 `ecdsa.VerifyASN1` 接受 |
| 错误的签名、nonce 重放被拒 | `unauthenticated` | — |
| 没有令牌被拒 | `unauthenticated` | HTTP 401 |
| 同机的本地令牌经 TCP 使用被拒 | `permission_denied` | — |
| Unix socket 上校验对端是同一用户（`LOCAL_PEERCRED`） | 通过 | 通过 |
| 乱序提交后的连续确认水位（先发 2..200，水位 0；补发 1 后水位 200） | 通过 | — |
| 重复提交返回"重复" | 通过 | — |
| 服务端流，客户端中途取消 | 收到 5 条后取消，`canceled` | `URLSession.bytes` 逐条收到 5 条后取消 |

50 KB 负载连续提交 200 次的往返延迟（同机）：

| 传输 | 客户端 | p50 | p95 |
|---|---|---|---|
| TCP + TLS 1.3 + HTTP/2 | Go | 0.25 ms | 0.41 ms |
| Unix socket + HTTP/1.1 | Go | 0.18 ms | 0.36 ms |
| TCP + TLS（URLSession，JSON，负载 base64） | Swift | 0.85 ms | 2.61 ms |
| Unix socket（`NWConnection`，JSON，负载 base64） | Swift | 0.29 ms | 0.49 ms |

Swift 的两行用的是 JSON 编码（负载 base64 后约 68 KB，含编码开销）；换成二进制 protobuf 会更低，没有测。

## 由实测得出的选型

| 选型 | 结论 | 依据 |
|---|---|---|
| 通信协议 | **Protobuf + Connect RPC**（Host 用 connect-go） | 一元调用是普通的 HTTP POST，服务端流是带 5 字节信封的消息序列；Swift 端不需要专门的客户端库就能说这套协议 |
| macOS Client 的传输 | 消息类型用 protobuf 生成；传输自己实现一层薄封装：远程用 URLSession，同机用 `NWConnection` 走 Unix socket | URLSession 没有 Unix socket 的接口（查了 `URLSessionConfiguration` 的公开接口，没有；connect-swift 默认建在 URLSession 上，没有实测它的其他传输） |
| 同机传输 | **Unix socket**，权限 0600，校验对端用户，加本地令牌 | 实测可行，延迟低于回环 TLS；不占用本机其他进程可见的 TCP 端口 |
| 设备认证 | **每设备 P-256 密钥；配对时登记公钥；之后用密钥对 Host 的一次性 nonce 签名，换取短期令牌** | 实测跨语言可行；不需要客户端证书，因此不依赖各平台对客户端证书的支持；P-256 在 Apple 平台可以放进 Secure Enclave（接口相同，没有实测） |
| Host 身份 | **自签证书，客户端按证书指纹固定**；指纹经带外通道（配对码或二维码）传递 | 实测 URLSession 的代理回调里可以完成指纹校验并拒绝不匹配的连接 |
| 配对 | 一次性配对码 + Host 指纹，单次使用 | 实测 |
| Claude Code CLI 的回调 | 回环 TCP + 每次运行的一次性令牌（E18 V6） | CLI 的 MCP 配置只接受 URL |

## 发现的约束

- **Unix socket 的路径不能超过 104 字节**（macOS 的 `sun_path` 上限）。原型第一次启动就因为放在很深的临时目录而失败。正式实现要把 socket 放在短路径下，并在启动时检查长度。
- `buf lint` 的 STANDARD 规则要求流式响应的消息名以 `Response` 结尾；正式契约按规则命名。

## 没有验证的

- connect-swift 库本身、二进制 protobuf 编码下的延迟、Secure Enclave 里的密钥。
- 应用（带 Info.plist）受 App Transport Security 约束时对自签证书连接的要求；命令行工具不受它约束。
- iOS、watchOS、后台会话。跨机器的真实网络。
- 令牌过期与续期、设备吊销（设计见报告，原型没有实现）。

## 复现

```sh
export PATH=$HOME/go/bin:$PATH
buf lint; buf generate
cd go && go build -o /tmp/e19host ./host && go build -o /tmp/e19client ./client
R=$(mktemp -d /tmp/e19.XXXXXX); /tmp/e19host -dir $R &
E19_CODE=$(python3 -c "import json;print(json.load(open('$R/host.json'))['pairing_code'])") /tmp/e19client $R
# Swift 客户端需要一个未用过的配对码：重启 host 后
swiftc -O -o /tmp/e19swift ../swift/main.swift && /tmp/e19swift $R
```
