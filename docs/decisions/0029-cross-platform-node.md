# 0029 · 跨平台 Node：共享核心用 Rust，界面共享一套网页，macOS 感知保留 Swift

- 状态：**Proposed**（待用户确认）
- 日期：2026-12-26
- 关联：ADR-0019（1 Hub + N Nodes）、ADR-0020、ADR-0022、ADR-0023；[技术报告](../cross-platform-node-plan.md)；实验 [E29](../../eval/experiments/E29-windows-node-bindings/README.md)。

## 背景

Node 现在只有 macOS 的 Swift 实现，其他平台的技术栈一直没有决定（ADR-0022）。用户决定以 Windows 为新增的首个平台，兼顾 Linux 与移动端，并已确定：保留 Go Hub 与现有契约；Node 内部前后端分离；界面用 React + TypeScript；后端是共享核心加平台适配层，语言在 Go 与 Rust 之间选择。

## 决策（提议）

1. **共享核心与 Windows / Linux 适配层用 Rust。** 核心包括触发与调度、排除判定、脱敏与封装、发件箱、上传、连接与配对，不调用系统 API。
2. **macOS 继续用现有的 Swift 实现。** 是否换用共享核心，等它在 Windows 上稳定之后单独决定。
3. **一台设备一个 Node 进程。** 像素不跨进程；网页视图只在窗口打开时存在。
4. **主窗口的界面共享一套网页实现**；托盘、快捷键、浮动窗口、权限与系统对话框保持原生。Windows 的外壳用 Tauri v2，macOS 用现有 App 加 `WKWebView`。
5. **页面不持有任何凭据**，经 Node 转发访问 Hub；界面与 Node 之间的接口用 `amai.node.v1` 描述。
6. **契约只做追加**：L4 规则 `rules-3`、中立的控件角色、图像端点可选返回 JPEG。
7. **一致性向量是跨语言规则的唯一规格**；改规则要同时更新全部实现并升版本，先升级 Hub。

## 备选方案

- **Go 核心**：能复用 Hub 约 1–1.5 千行代码，少一种语言，隐私规则少一份实现；原生感知在 Go 里有先例。没有选它，是因为 Windows 绑定要自己维护、编译器查不出错误（E29 遇到一处不报错的参数缺陷），嵌入 Swift 会多约 10 MB 内存与 10 个以上的线程。
- **每个平台各写一套**：约 1 万行语言中立的逻辑（隐私规则、离线语义）要反复重写。
- **把 macOS 感知也改成 Rust**：没有收益，要重新承担已经解决的内存与线程问题；Screenpipe 用 Rust 调用 macOS 接口时反复遇到泄漏。
- **全部平台用 Tauri**：macOS 的助手面板、菜单栏与权限流程已经是原生的，换掉只会退步。

## 取舍与风险

- 脱敏与 L4 规则变成三份实现（Swift、Go、Rust）。
- Rust 的 Connect 实现未到 1.0；只在一个模块里使用，可以换成手写客户端。
- **Windows 上的运行行为还没有验证**：截屏排除、OCR 质量、UIA 的影响。真机验证是开发之前的第一道关卡。

## 影响

- ADR-0019 没有采用"Rust 核心 + 各平台的壳"，理由是选择进程边界而不是语言间的调用边界。这里不改变 Hub 与 Node 之间的进程边界，Windows 上也没有语言间调用。
- 接受之后更新 `AGENTS.md` §4、§11，`product.md` §5.5，`architecture.md`，`roadmap.md`。
