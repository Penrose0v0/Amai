# Amai Host（Go）

Host 是 Amai 的中心权威数据源：摄入与复检、去重、主数据库、记忆生成、检索、人物、隐私分类、访问控制、对外接口（ADR-0019）。设计见 `docs/host-client-architecture.md` §7。

- 模块路径：`github.com/Penrose0v0/Amai/host`。Go 1.27。
- 只有 `internal/store` 可以导入数据库驱动；模型调用只经 `internal/llm`。
- 与 Client 必须一致的确定性逻辑在 `internal/textrules`，一致性由仓库根目录 `spec/` 下的向量测试保证。

```sh
cd host && go vet ./... && go test ./...
```
