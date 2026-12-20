# 经 Host 入库的冻结参照

`host-ingest-equivalence/` 是 `HostIngestEquivalenceTests` 的参照：同一份合成采集流（`EquivalenceStream`）走**进程内**路径
（`ObservationBridge` + `WindowBatchIngest` + `DeferredRecognizer`，补写交给 Bridge → 本机主数据库）写下的结果。

- `projection.json.gz`：主数据库按表的投影（`Projection.tables` 的列与顺序，另有 `blob-files`：图像的像素摘要、文件路径与字节数），
  gzip 压缩（`gzip -9 -n`）。
- `blobs/`：进程内写下的图像文件（HEIC），布局与主数据目录里的 `blobs/` 相同。测试按像素摘要与 Host 写下的文件配对，
  逐字节相同或解码后在有损误差之内（`DecodedImageComparison`）。

在提交 `171ff95`（分支 `refactor/project-structure`）上录制，2026-12-20，macOS 27.2.1；录制时核对过经发件箱到 Host 的结果与它逐行相同
（原来的测试就是这两条路径的对照，允许的差异见测试的注释）。**录制它的进程内路径已随 Swift 后端删除**，不能重新生成。
它与 `src/node/macos/Tests/AmaiBridgeTests/Fixtures/ingest-equivalence.json` 不是同一份流（组成相近，但批次、补写与统计都不同），不共用。
