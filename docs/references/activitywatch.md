# ActivityWatch

> 基本信息（截至 2026-12-26，提交 `f8904a9`）：<https://github.com/ActivityWatch/activitywatch>；开源的活动时间记录，只记窗口标题与空闲，不截屏。

为跨平台 Node 研究，完整记录（含 Cap、Windrecorder、awatcher 与若干 Go 项目）见 [activitywatch-and-others.md 审计](../audits/2026-12-26-cross-platform-node/activitywatch-and-others.md)。

- **借鉴**：客户端侧合并相邻事件、先落盘再上传的队列；被排除的窗口会打断合并；Linux 上按运行时探测选择后端；前台应用用低权限接口查询，并解析 UWP 的真实进程。
- **避免**：每个 watcher 一个进程（孤儿进程、丢数据、约 2,300 行监管代码）；隐藏而不销毁的网页视图；本机端口默认没有认证。
- **与 Amai 的差异**：它不处理屏幕内容，没有脱敏、隐私等级与记忆；平台代码与共享代码的比例不能直接类比。
