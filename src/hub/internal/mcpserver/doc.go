// Package mcpserver 是对外的 MCP 服务：外部 Agent（Claude Desktop、Atd、Claude Code 等）经它检索、读取用户的记忆、
// 活动与屏幕记录（ADR-0008、ADR-0015；docs/mcp.md）。对应 Swift 的 Sources/AmaiMCP（数据库来源的部分）与
// Sources/AmaiMCPServer/main.swift。
//
//   - Server：六个只读工具（search_memory、get_timeline、get_memory、get_evidence、search_observations、get_observation）。
//     工具名、注解、返回的 JSON 写法与 Swift 逐字节一致，有意的差别见下（testdata/spec/mcp/tools.json；
//     testdata/swift-mcp-golden.jsonl 是 Swift amai-mcp 在同一份数据库上的返回）。
//   - 设备工具（devices.go，ADR-0031）：只列给得到了设备授权的客户端；授权、批准与执行都在 internal/control。
//   - 访问主体是 external:mcp:<客户端名>，全部读取经 store 进行，由存储层按授权表过滤（范围、等级上限；未分类与 L4 不交付；
//     人物没有工具）。这里不做任何权限判断。
//   - 按需分类：交付之前对命中的未分类内容调用 Hub 里唯一的 privacy.Service（以 Classifier 接口注入），语义照 Swift：
//     候选以用户本人读取，分类、写回，再以外部主体重读。分类失败的内容保持未分类、不交付。
//   - 总开关 `mcp.enabled` 以 Settings 接口注入，每次调用询问；关闭或读不出来时全部工具拒绝（fail closed）。
//   - 传输：Streamable HTTP，无状态模式（Handler / Serve）。2026-07-28 的客户端（server/discover，每个请求带版本头）与
//     2025-11-25 及更早的客户端（initialize 握手）都能用。每个请求校验 Host、Origin 与令牌。
//   - 客户端身份由令牌决定（取代 Swift 自报的 `--client`）：Hub 为每个外部客户端签发可吊销的令牌，存储层只存哈希
//     （store/mcp_tokens.go）；没有令牌、令牌无效或已吊销一律 401，吊销立即生效。
//   - stdio 入口（Forward）：外部 Agent 以子进程启动 `amai-hub mcp`，它只把帧转发到运行中的 Hub，不打开数据库、
//     不读模型配置、不调用模型。
//
// 与 Swift 的有意差别：
//   - 权限限制的提示（ADR-0024，access.go）：每次成功的返回带同一个 access 字段，没有 partial；读不到时只有一种回答；
//     内容块的标识是不透明的；get_memory 的参数说明列出 social。
//   - 只有主数据库来源；Markdown 来源（迁移之前的 0.2.x 行为）不移植，也没有 `--memory-source`。
//   - 客户端名由令牌决定；名称不合规的令牌不签发（Swift 静默过滤 `--client` 的字符）。
//   - Hub 总有主数据库，"observation store is not available" 只在存储层报告不可用时出现。
//   - 未预期的内部错误回给客户端的是固定文字（"Amai could not read its memory: internal error"），
//     不附带错误描述（Swift 附上 localizedDescription）。
//   - serverInfo.version 由 Hub 注入（Swift 取 App 包的版本号，开发构建为 "dev"）。
//
// 日志只有结构信息（工具名、拒绝的原因类别、错误类型、耗时），不含查询、参数、结果与令牌。
package mcpserver
