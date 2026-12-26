# 跨平台 Node：审计与源码研究的原始记录（2026-12-26）

[技术报告](../../cross-platform-node-plan.md)的依据。五份记录都只读代码，没有运行被研究的项目；其中的测量数字是各项目作者自报的。与报告不一致时以报告为准。

| 文件 | 内容 |
|---|---|
| [node-backend-audit.md](node-backend-audit.md) | macOS Node 后端逐模块的平台依赖、可复用逻辑、迁移成本；契约里的 macOS 假设；隐私不变式 |
| [frontend-audit.md](frontend-audit.md) | SwiftUI 界面清单、前后端接口、RPC 划分、迁移顺序（英文） |
| [atd.md](atd.md) | Atd 的原生外壳与网页界面（英文） |
| [screenpipe.md](screenpipe.md) | Screenpipe 的 Windows / Linux 感知与已知问题 |
| [activitywatch-and-others.md](activitywatch-and-others.md) | ActivityWatch、Cap、Windrecorder，以及用 Go 做 Windows 感知的项目（英文） |

**更正**：`node-backend-audit.md` §A 说 Rust 没有同等成熟的 Connect 实现。之后查到官方组织的 `connectrpc/connect-rust`（0.10，未到 1.0），并在 [E29](../../../eval/experiments/E29-windows-node-bindings/README.md) 里对真实的 Hub 验证可用。
