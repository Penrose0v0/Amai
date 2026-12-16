# Host–Client 重构后的内存占用调查（2026-12-16）

> 只调查，没有修改产品代码。测量用的临时插桩放在临时 git worktree（`dd1ea52` 与 `fe59156a` 各一个）里，结束后已删除；
> 临时程序与原始测量数据在会话的 scratchpad 里（`mem/`、`tools/`），不进仓库。没有发起任何真实模型调用：记忆生成、问答与分类
> 全部用测试构建里的脚本模型（Host 一侧 `AMAI_HOST_TEST_*=scripted`，进程内一侧是 `HostModelItemsTests` 同一份脚本的副本）。
> 对日常实例只做了 `footprint` / `vmmap --summary`（各 1–2 次，`vmmap` 耗时 1.5 s）；没有打开 `~/Library/Application Support/Amai` 下的任何文件。

## 0. 结论

1. **20–85% 里大约一半是评测程序自己的泄漏，不是架构开销。** Host 驱动下评测进程（"Client" 列）第 2、3 次重复比第 1 次高 30–38 MB，
   原因是 `AmaiHostClient.HostClient.withTimeout` 每次调用留下一个被取消、但要等到时限才释放的 `Task.sleep`，而 `HostSUT` 把时限设成了
   24 小时：压力实验（只在第 1 次重复里跑）发出约 3.9 万次调用，留下约 4.2 万个任务栈与计时器，约 25–30 MB，一直留到评测结束。
   **第 1 次重复里，两种驱动的"Client"列相同**（概览 64.1 对 64.1 MB）。
2. **扣掉泄漏，重构多出来的就是 Host 进程本身：26–37 MB**（第 1 次重复的"合计"增幅：感知 +12%、记忆生成 +29%、概览 / 检索 / 问答 +48–54%）。
   其中约 19 MB 是空库空闲时就有的（Go 运行时 + amai-host 的初始化），约 8–19 MB 随数据与请求增长，主要是 modernc SQLite 的页缓存（Go 堆之外的 C 内存）。
3. **没有重复计算共享内存**：Benchmark 量的是 `phys_footprint`，不含共享库与干净的文件映射；Host 用 `pread` 读 SQLite、不做 mmap。
   但有一个**结构性的不对称**：Swift 用的系统 SQLite 把页缓存放在可清除（purgeable）内存里，不算进 footprint；Go 的 modernc 页缓存是普通脏页，全额计入。
4. **原 0.3.0 → 本分支进程内的 +14–20% 在受控对照里复现不出来**：同一台机器、交替运行各 3 次（不带模型），感知阶段 190.7 对 190.1 MB。
   "封装时总是编码图像"在 footprint 上看不出差别。带模型的两次运行之间的差别来源没有确定（推测与运行时的机器状态有关）。
5. 另一个口径问题：`phys_footprint` 包含已经 `free` 但 malloc 还没有归还内核的内存。感知之后的几个阶段读数主要取决于"感知结束后过了多久"，
   同一份代码可以是 59 MB 也可以是 120 MB。

## 1. 统计口径

### 1.1 量的是什么

| 项 | 实现 | 位置 |
|---|---|---|
| 指标 | `phys_footprint`：本进程 `task_info(TASK_VM_INFO)`；Host 进程 `proc_pid_rusage(RUSAGE_INFO_V6).ri_phys_footprint` | `Sources/AmaiBenchmark/Common/ResourceMeter.swift:113-133` |
| 采样 | 阶段开始与结束各一次，中间每 100 ms 一次（detached Task） | 同上 `init` / `record` / `stop` |
| 平均 | 每个阶段样本的算术平均；多个场景、多天按墙钟时长加权 | `ResourceMeter.stop`、`ScenarioRunner.merge`、`Efficiency.swift:85` |
| 峰值 | 样本最大值 | 同上 |
| "Host" | `hostProcessIdentifiers()` 给出的进程之和；`HostSUT` 只给**当前场景**那一个 `amai-host` 的 pid | `HostSUT.swift:784` |
| "合计" | **同一采样时刻**评测进程与 Host 进程之和，再取平均 / 最大（不是两个峰值相加） | `ResourceMeter.swift:185-191` |
| 每次重复 | 三次重复在同一个 `amai-bench` 进程里顺序运行；压力实验只在第 1 次重复的评价阶段里跑 | `Bench.swift:47-70` |

`phys_footprint` 是内核的"这个进程该为多少物理内存负责"：私有脏页 + 被压缩 / 换出的私有页 + IOKit / GPU 归属的内存，
**不含**干净的共享页（dyld shared cache、各二进制的 `__TEXT`、干净的文件映射）。它不是 RSS。

### 1.2 "Client" 列是评测程序 `amai-bench`

确认：`StageResources` 的字段量的是评测进程自己（`ResourceMeter.swift:7`）。它与真实 Client 的差别：

- **链接**：`amai-bench` 链接了全部模块（AmaiStore、AmaiMemory、AmaiAgent、AmaiInference/MLX、Vision……）加上 swift-protobuf、AmaiHostClient、测试控制服务的生成代码。
  只链接不初始化，对 footprint 的影响很小：只链接 Client 侧模块（AmaiCore、AmaiSealing、AmaiProtocol、AmaiHostClient）的最小程序启动后 1.8 MB，
  编译脱敏与 L4 规则后 2.6 MB（§3.3）。
- **Host 模式下没有初始化进程内的存储与记忆**：`HostSUT` 不建 `AmaiDatabase`；Host 驱动下评测进程堆里 GRDB / sqlite 相关的类 0 个（进程内驱动 16 类），
  没有 "SQLite Page Cache" 区域。
- **评测装置自己的占用**：合成屏幕（每块屏幕一张 2 倍分辨率位图）、场景时钟与 Apple Vision 识别都在评测进程里。感知阶段这部分很大：
  一次快照里 GPU 归属内存 52 MB、IOSurface 22 MB、Vision/Espresso 的模型对象 6 MB（两种驱动相同）。
- 结论：用"Client"列去推断真实 Client 的内存会高估很多；它适合比较"两种驱动下评测进程的差别"，前提是评测装置本身没有随驱动不同而泄漏（实际上有，见 §2）。

### 1.3 共享内存有没有被重复计算

没有（量化如下）。

| 进程 | RSS | phys_footprint | 差额（共享 / 干净页） | 方法 |
|---|---|---|---|---|
| 空 Go 程序 | 4.7 MB | 3.2 MB | 1.5 MB | `proc_pid_rusage`，3 个样本 |
| amai-host（测试构建，空库，空闲 30 s） | 35.3 MB | 19.2 MB | 16.1 MB | 同上；`vmmap` 显示 `__TEXT` 驻留 168 MB、脏 0 |

- Host 的 SQLite：modernc 用 `pread` 读页、页缓存在进程私有内存里；`mmap_size` 没有设（缺省 0）。`vmmap` 里 mapped file 只有 140 KB 驻留 / 12 KB 脏，
  shared memory（WAL 的 `-shm`）32 KB。Host 驱动下只有 Host 打开数据库，Client 不打开，不存在两份文件映射。
- 如果用 RSS 相加，每个进程会多算约 16 MB 共享页；`phys_footprint` 没有这个问题。
- **不对称**：Swift 进程里系统 SQLite 的页缓存在 "SQLite Page Cache" 区域（可清除内存），不在使用时为 volatile-empty，不计入 footprint：
  日常实例这一项 34.4 MB 全部是 EMPTY；进程内评测进程 5.4 MB 虚拟、0 脏。Go Host 的 modernc 页缓存是普通的 malloc 式内存（modernc libc 自己 mmap），全额计入。
  同样大小的缓存，换到 Go 一侧就"变贵"了。

### 1.4 `phys_footprint` 包含已释放、未归还的 malloc 内存

用一个 C 程序分配再释放 150 MB（1 MB 一块与 8 MB 一块各测一次），释放后 18 s 内 footprint 一直是 147 / 139 MB；
外部运行 `footprint`、`vmmap`、`heap` 都不会让它下降（各 1 次）。评测进程的读数里有一大块是这种内存：
`footprint` 的 Malloc Small / Large 行同时列出 41–48 MB 脏与 50–81 MB "Reclaimable"。

后果：感知之后的阶段读数取决于离感知结束有多久、中间有没有别的分配活动。同一份代码（本分支进程内驱动）：

| 运行 | 概览阶段平均 |
|---|---|
| 不带模型，感知后直接进入概览（3 次） | 116–120 MB |
| 脚本模型，阶段之间有几秒快照（1 次） | 59 MB |
| 真实模型（记忆生成约 70 s 后进入概览，第 1 次重复） | 64 MB |

## 2. 20–85% 的拆解

### 2.1 按重复拆开（原结果文件，无需重跑）

带模型的两次运行（`20261216-035007-baseline-hc-inprocess-r3`、`20261216-042437-hc-host-r3`）的 `perRepeat`，平均内存，MB：

| 阶段 | 进程内 r1 / r2 / r3 | Host 驱动 Client r1 / r2 / r3 | Host 进程 r1 / r2 / r3 |
|---|---|---|---|
| 感知 + 入库 | 219.9 / 234.4 / 226.2 | 220.8 / 255.4 / 254.4 | 26.6 / 26.3 / 26.6 |
| 记忆生成 | 91.4 / 104.2 / 100.1 | 87.5 / 138.5 / 132.0 | 30.0 / 28.3 / 29.8 |
| 概览 | 64.1 / 70.4 / 70.0 | 64.1 / 102.1 / 105.1 | 31.0 / 30.5 / 31.5 |
| 检索 | 66.8 / 70.6 / 69.4 | 64.1 / 97.9 / 110.1 | 36.2 / 35.1 / 36.9 |
| 问答 | 67.4 / 70.7 / 70.1 | 65.8 / 99.6 / 106.0 | 36.7 / 36.7 / 37.4 |

第 1 次重复两种驱动的 Client 相同（差 −3.9 到 +0.9 MB）；第 2、3 次 Host 驱动的 Client 高 21–41 MB。

### 2.2 复现与定位（脚本模型，同一份数据，两种驱动）

隔离运行：本分支 + 临时插桩，`--engine claude --engine-model scripted --repeat 2`，全部场景与压力实验，每个阶段结束时对两个进程做
`footprint`、`vmmap --summary`、`heap`，对 Host 取 Go 的 `runtime.MemStats` 与 pprof。各 1 次运行。

| 阶段 | 进程内 r1 / r2 | Host 驱动 Client r1 / r2 | Host 进程 r1 / r2 |
|---|---|---|---|
| 感知 + 入库 | 190.5 / 206.5 | 189.9 / 229.6 | 27.5 / 26.4 |
| 记忆生成 | 81.5 / 97.5 | 84.4 / 119.8 | 30.3 / 30.0 |
| 概览 | 58.9 / 71.9 | 58.2 / 98.0 | 32.6 / 32.0 |
| 检索 | 63.5 / 70.7 | 67.8 / 99.8 | 36.9 / 36.1 |
| 问答 | 59.9 / 70.0 | 63.4 / 98.4 | 36.7 / 35.6 |

模式与带模型的运行一致。不带模型、只跑感知与读取的运行（每种驱动 1 次，`--repeat 2`）同样：Host 驱动 Client 第 2 次 +38 MB，进程内 +13 MB；
压力实验期间 Host 驱动的 Client 比进程内高 10–35 MB。

**定位**：对 Host 驱动的评测进程做 `heap` 差分（workday 问答阶段，第 1 次 → 第 2 次重复）：

| 类 | 第 1 次 | 第 2 次 |
|---|---|---|
| `Task stack` | 3,716 个（1.1 MB） | 42,438 个（13.0 MB） |
| `dispatch_source_t` | 3,769 个（0.5 MB） | 42,490 个（5.2 MB） |
| non-object | — | +8.5 MB |

进程内驱动的评测进程这两类始终是 18–31 个与 77–84 个。

原因：`HostClient.withTimeout`（`Sources/AmaiHostClient/HostClient.swift:278-289`）每次调用在任务组里放一个 `Task.sleep(时限)`，
操作完成后 `cancelAll()`。被取消的 sleep 的任务与计时器要到原定时限才释放。`HostSUT` 用 `defaultTimeout: 24 * 3600`（`HostSUT.swift:172`），
所以每次调用留下约 0.7 KB，24 小时内不回收。独立复现（`tools/tsleep`，同样的 `withTimeout`，4 万次调用）：

| 时限 | 调用后 | 等过时限后 |
|---|---|---|
| 86,400 s | +27.3 MB | +27.3 MB（不释放） |
| 5 s | +27.6 MB | 降到 +11.2 MB（剩下的是 malloc 未归还的空闲内存） |

对产品的影响：App 用的缺省时限是 30 s，所以常驻量 ≈ 调用速率 × 30 s × 0.7 KB，有上限（例如每秒 10 次约 0.2 MB）。
只链接 Client 侧模块的最小程序以 60 s 时限连续调用 2,000 次检索：footprint 2.6 → 5.1 MB，同样来自这里。

### 2.3 Benchmark 报告的增幅拆成可加总的分项

按三次重复的平均（与对比报告相同的口径），MB：

| 阶段 | 进程内合计 | Host 驱动合计 | 增量 | = Host 进程 | + Client 之差 |
|---|---|---|---|---|---|
| 感知 + 入库 | 226.8 | 270.1 | +43.3 | +26.5 | +16.7 |
| 记忆生成 | 98.6 | 148.7 | +50.1 | +29.4 | +20.8 |
| 概览 | 68.2 | 121.5 | +53.3 | +31.0 | +22.3 |
| 检索 | 68.9 | 126.8 | +57.9 | +36.1 | +21.8 |
| 问答 | 69.4 | 127.4 | +58.0 | +36.9 | +21.1 |

"Client 之差"是两种驱动下评测进程三次平均之差：第 1 次重复的差在 −3.9 到 +0.9 MB 之间，其余全部来自第 2、3 次重复，由 §2.2 的计时器解释。

只看第 1 次重复（没有泄漏）的"合计"增幅：感知 +12%、记忆生成 +29%、概览 +48%、检索 +50%、问答 +52%，全部等于 Host 进程本身。

### 2.4 评测期间没有计入的 Host 进程

`ScenarioRun` 持有 `sut`，场景结束时 Host 不退出，要等这一次重复的全部评价跑完才释放。压力实验期间同时有 3 个 `amai-host` 在运行，
合计 80–100 MB（外部每 250 ms 采样）。指标只计当前场景的那一个，所以这部分没有进数字，但评测机器上是真实占用的。
另外，机器上有 3 个从 23:29 起就在运行的 `amai-host-test`（`amai-hostsut-adopted-*` 数据目录，RSS 约 21 MB 各），是更早一次测试留下的孤儿进程，我没有动它们。

## 3. 各进程、各场景的实际内存

### 3.1 重构前：日常实例（`vmmap` 报告版本 0.3.0，正式数据，约 1.2 GB 的库）

只读测量：`footprint -p`（2 次，相隔约 10 分钟）、`vmmap --summary`（1 次）。当时在做什么由用户的实际使用决定，无法区分场景。

| 项 | MB |
|---|---|
| phys_footprint（总） | 15,300–15,700 |
| 其中 IOAccelerator (graphics)：已加载的本机 MLX 模型 | 约 14,900–15,360（`footprint` 只给到 GB 精度） |
| **除模型之外** | **383–384** |
| 其中 Malloc Small / Large（脏） | 226 / 117 |
| IOSurface / CG Raster | 12 / 7 |
| SQLite Page Cache（可清除，未计入） | 34.4（EMPTY） |
| `amai-mcp` 子进程 | 10 |

与合成数据不可直接比较：库的规模、运行时长、窗口与 UI 都不同。

### 3.2 重构后：隔离环境（合成数据，Benchmark 场景 update-3day + workday）

真实 App 在开关打开时需要屏幕录制授权才能采集，不能非交互地运行；而且启动 App 会读写真实的数据目录。所以 Client 用评测程序代替（差别见 §1.2），
另用只链接 Client 侧模块的最小程序量 Client 的下限（§3.3）。记忆生成与问答用脚本模型。

| 场景 | Client（评测程序，第 1 次重复） | amai-host | amai-inference | 方法与样本 |
|---|---|---|---|---|
| 空闲（空库，启动后 3 s / 30 s） | —（最小 Client 1.8–2.6） | 19.2（正式构建 18.4） | 3.9–4.0（未加载模型） | `proc_pid_rusage` / `footprint`，各 2 个时点 |
| 采集（感知 + 入库） | 190–195 平均，259–268 峰值 | 25–28 平均，28–30 峰值 | — | 不带模型 3 次 + 脚本模型 1 次 |
| 记忆生成（脚本模型） | 84（感知的残留） | 30 | — | 1 次 |
| 概览 | 58（快照之后）/ 116–123（感知后直接进入） | 28–33 | — | 4 次 |
| 检索 | 68 / 86–97 | 32–37 | — | 4 次 |
| 问答（脚本模型） | 63 | 36–37 | — | 1 次 |

进程内驱动在同样的条件下：采集 187–192、记忆生成 82、概览 59 / 116–120、检索 64 / 86–95、问答 60（与 Host 驱动的 Client 相同，单进程）。

带模型时 Host 一侧还会起 Claude Code 子进程（云端模型），它的内存两种驱动都没有计入，这次没有量。

### 3.3 对照组：两种运行时的固定开销

| 程序 | phys_footprint | 方法 |
|---|---|---|
| 空 Go 程序（`time.Sleep`） | 3.2 MB（RSS 4.7）；`Sys` 7.8、`HeapInuse` 0.6、`HeapReleased` 3.1 MB | 3 个样本 + `footprint` + `vmmap` |
| 空 Swift 程序（Darwin） | 1.3 MB | 同上 |
| 空 Swift 程序（import Foundation） | 1.7 MB | 同上 |
| 只链接 Client 侧模块（AmaiCore、AmaiSealing、AmaiProtocol、AmaiHostClient），编译脱敏与 L4 规则后 | 2.6 MB | 程序内 `task_info`，1 次 |
| amai-host 空库空闲 | 19.2 MB | 见上 |

## 4. 逐项检查

### 4.1 Go 运行时

Host 在 workday 各阶段末（插桩构建，`runtime.MemStats` 与 `vmmap`，1 次运行）：

| 时点 | footprint | Untagged（Go 堆 + modernc 内存） | Go `Sys` | HeapInuse | HeapIdle | HeapReleased | 空闲未归还 | 栈 | GCSys | BuckHashSys | 推算的 Go 之外（modernc/SQLite） |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 第 1 天入库后 | 24.6 | 19.4 | 23.8 | 6.5 | 8.2 | 6.0 | 2.2 | 1.3 | 3.8 | 1.4 | ≈1.5 |
| 概览后 | 34.9 | 29.6 | 28.4 | 7.5 | 10.5 | 8.7 | 1.8 | 2.0 | 4.2 | 1.5 | ≈9.9 |
| 检索后 | 37.7 | 32.4 | 28.4 | 8.2 | 9.8 | 8.2 | 1.6 | 2.0 | 4.3 | 1.5 | ≈12.1 |
| 问答后 | 38.2 | 32.9 | 28.4 | 7.9 | 10.0 | 7.4 | 2.6 | 2.1 | 4.3 | 1.5 | ≈11.9 |

"推算的 Go 之外" = Untagged − (Sys − HeapReleased)，是估算（Sys 里有一部分只是保留未触碰）。

- **Go 堆很小**：活跃堆 4–8 MB，`gctrace` 里堆目标最大 17 MB（一个压力档位到 35 MB）；GC 很频繁（一个压力档位的 Host 58 s 里 1,255 次），
  `GCCPUFraction` 0.014%。pprof 的常驻对象里 protobuf 描述符约 1 MB。
- **未归还的 Go 堆**（HeapIdle − HeapReleased）只有 1.5–2.6 MB。`GODEBUG=madvdontneed=1` 的效果在噪声内（−1 MB，1 次）。
- **GOGC / GOMEMLIMIT**（每种 1 次，update-3day + workday，脚本模型）：

| 设置 | Host 平均（感知 / 生成 / 概览 / 检索 / 问答） | Host 峰值 | Host CPU 合计 |
|---|---|---|---|
| 缺省 | 27.7 / 30.7 / 32.0 / 37.3 / 36.3 | 38.3 | 2.06 s |
| GOGC=50 | 26.1 / 28.7 / 30.3 / 34.6 / 34.1 | 35.6 | 2.36 s |
| GOMEMLIMIT=12MiB | 23.4 / 26.6 / 27.4 / 30.8 / 30.6 | 31.8 | **19.28 s** |
| madvdontneed=1 | 27.1 / 29.6 / 30.8 / 35.2 / 34.5 | 36.0 | — |

  GOMEMLIMIT 压到 12 MiB 能省约 6 MB，但 GC 抖动让 Host CPU 变成 9 倍，不可取。
- `BuckHashSys` 1.4–1.6 MB 是内存剖析的桶（`MemProfileRate` 缺省开启），与 pprof 监听无关；设 `runtime.MemProfileRate = 0` 可以省下（推测，没有测）。
- pprof 监听本身的开销：插桩 Host 与未插桩 Host 在问答阶段 36.7 对 36.3 MB（各 1 次），在噪声内。

### 4.2 Swift 一侧的框架

- 评测进程（两种驱动）都加载了 Vision / Espresso（OCR）、ImageIO / VideoToolbox（HEIC）、Metal；这些是感知的一部分，与驱动无关。
- 真实 App 在开关打开时：不打开本机主数据库、不打开 `assistant-recall.sqlite`、不创建记忆生成与按需分类（`AppModel.swift:284`、`:474`、`:524`，读代码）；
  `MLXTextEmbedder` 是惰性的（`init` 只记模型标签），助手检索在 Host，推测不会加载。没有在真实 App 上验证。

### 4.3 SQLite 缓存

- Go Host：主库 1 写 + 最多 4 读（`store.go:101-149`），检索索引同样 1 + 4（`recall_index.go:211-225`），会话库 1，最多 11 个连接；
  每个连接缺省 `cache_size = -2000`（约 2 MB），读连接池 `SetMaxIdleConns(readers)` 不关闭空闲连接。页缓存在 modernc libc 自己 mmap 的内存里，**不在 Go 堆**。
  实测"Go 之外"的内存随数据从 1.5 MB 长到约 12 MB（§4.1）。
- 改缓存与连接数（插桩构建的环境变量，每种 1 次）：

| 设置 | 检索 / 问答阶段 Host 平均 | 峰值 |
|---|---|---|
| 缺省（4 读连接，-2000） | 37.3 / 36.3 | 38.3 |
| cache_size = -500 | 32.5 / 32.1 | 33.0 |
| 读连接 1 | 34.4 / 34.1 | 35.8 |
| -500 且读连接 1 | 28.8 / 28.9 | 29.3 |

  合成数据的库很小，正式规模（约 1.2 GB）下缓存会更满，省得更多也更影响查询速度（都没有量）。
- Swift：GRDB `DatabasePool` 缺省最多 5 个读连接；系统 SQLite 的页缓存是可清除内存，空闲时不计入 footprint（§1.3）。
- 两份缓存？Host 驱动下评测进程不打开任何库（§1.2）；真实 App 在开关打开时只多一个发件箱 `outbox.sqlite`（`DatabaseQueue`，单连接）。

### 4.4 重复初始化

| 内容 | Client | Host | 依据 |
|---|---|---|---|
| 脱敏与 L4 规则 | 编译后 +0.8 MB（最小程序） | Go 的 textrules（入库复检） | 实测 / 读代码；Go 一侧没有单独量 |
| protobuf 描述符 | swift-protobuf（没有单独量） | 约 1 MB（pprof 常驻） | pprof |
| 主数据库、检索索引 | 不打开 | 打开 | heap 里 0 个 GRDB 类 |
| 概览数据、模型目录 | 不缓存（每次 RPC） | 按请求计算 | 读代码 |
| MCP 服务器 | `amai-mcp` 独立进程（10 MB，两种架构都有） | Host 内置 MCP 监听 | 日常实例实测 / 读代码 |
| 本地推理 | 不在 Client | 独立的 `amai-inference`（空闲 4 MB） | 实测 |

没有发现 Client 与 Host 各自持有一份同样的大缓存。

### 4.5 RPC 开销

- **Host 一侧**：概览阶段 Go 共分配 63.5 MB（瞬时，随 GC 回收），其中 protobuf 编码（`connectUnaryMarshaler.Marshal`）约 3 MB、`blockToProto` 2 MB，
  合计约 8%；最大的是存储层组装（`blocksOf` 14 MB）与 modernc 的行读取。检索阶段只分配 4.8 MB。常驻上 Host 的平均与峰值只差 1–4 MB。
- **Client 一侧**：常驻的 RPC 开销就是 §2.2 的计时器（产品里有上限）；连接池在评测里 `maxConcurrentUnary: 1`，一条 Unix socket 连接。
  图像上传在两种驱动下都要先在 Client 编码（进程内是后台队列，Host 驱动是同步），感知阶段两边相同。
- 每个请求的峰值内存没有单独量（100 ms 采样抓不到毫秒级的请求）。

## 5. 原 0.3.0 → 本分支进程内的 +14–20%

受控对照：同一台机器，`fe59156a` 与本分支（`9823721` 的同一份构建）交替运行，不带模型，`--scenario update-3day,workday`，各 3 次：

| 阶段 | 0.3.0 | 本分支进程内 | 本分支 Host 驱动（Client / 合计） |
|---|---|---|---|
| 感知 + 入库 平均 | 189.7 / 189.6 / 192.9（190.7） | 191.8 / 191.2 / 187.3（190.1） | 194.1 / 219.6 |
| 感知 + 入库 峰值 | 265.2 | 259.4 | 266.1 |
| 概览 平均 | 120.4 | 118.4 | 121.0 / 149.5 |
| 检索 平均 | 88.7 | 91.5 | 91.1 / 124.3 |

**差别在 ±3 MB 之内**，"封装时总是编码图像"在 footprint 上看不出来（多花的是 CPU）。

带模型的原结果里，第 1 次重复按场景看：workday 感知 0.3.0 197.9、本分支进程内 231.8、本分支 Host 驱动的 Client 234.3 MB——
本分支两种驱动一样高，而 Host 驱动下记忆生成根本不在评测进程里，所以不是记忆生成留下的；脚本模型下也复现不出来（190.5）。
来源没有确定，推测与两次运行时的机器状态有关（0.3.0 基线在 12-13 运行，新基线在 12-16）。记忆生成阶段的 +20% 跟随感知阶段：
评测进程在记忆生成期间只是等待，读数是感知留下的、还没有归还的 malloc 内存（§1.4；Host 驱动下 Client 不做生成，r1 读数 87.5 与进程内 91.4 相近）。

## 6. 归因表

### 6.1 架构不可避免

| 项 | MB | 依据 |
|---|---|---|
| 第二个进程：Go 运行时 + amai-host 初始化（空库空闲） | 18.4–19.2 | 实测；其中空 Go 程序 3.2 |
| Host 的 SQLite 页缓存与数据相关的 Go 堆（合成数据，读负载下） | 8–19 | 25–27（感知）→ 36–38（检索 / 问答）；其中 modernc 约 10，Go 约 5 |
| 本机推理服务空闲 | 4 | 实测，未加载模型 |
| 系统 SQLite（可清除）换成 modernc（全额计入）的口径差 | 包含在上面 | §1.3 |

### 6.2 实现上可以消除或减小

| 项 | 可省 MB | 依据 |
|---|---|---|
| 评测：`HostSUT` 24 h 时限 + `withTimeout` 留下的计时器（第 2、3 次重复） | 25–35（评测程序） | heap 差分、独立复现 |
| 产品：同一机制，按 30 s 时限 | 速率 × 30 s × 0.7 KB（通常 < 1） | 推算 |
| Host 读连接数与 `cache_size` | 4–8（合成数据） | 每种 1 次 |
| GOGC=50 | 约 2（Host CPU +15%） | 1 次 |
| `MemProfileRate = 0` | 约 1.5 | 推测 |
| 口径：`phys_footprint` 里未归还的 malloc 内存（取决于时序） | Client 读数可差 60 | §1.4 |
| 评测：上一个场景的 Host 不退出（未计入指标） | 机器上 50–75 | 外部采样 |

## 7. 优化建议（按预期节省 / 风险 / 改动范围）

1. **修 `HostClient.withTimeout` 或 `HostSUT` 的时限**：省 25–35 MB（评测的"Client"列与"合计"），产品里也去掉一个随调用量增长的常驻项。
   风险低；改动在 `AmaiHostClient` 一个函数（例如换成不留计时器的超时方式，具体做法要先验证），或只把 `HostSUT` 的时限改成每次调用的合理值。
   不涉及 ADR。修好之后对比报告里的增幅会落到 +12% / +29% / +48–54%。
2. **评测的测量方法**（需要你决定，属于评测标准）：压力实验放到独立进程或最后一次重复之后跑；场景结束就关掉它的 Host；
   报告里写明"Client 是评测程序、读数含已释放未归还的 malloc"，或在阶段开始前等到 footprint 稳定。不改代码就能少掉 20–40 MB 的虚高。
3. **Host 的 SQLite 连接与缓存**：读连接 4 → 1–2、`cache_size` -2000 → -500，或空闲连接定时关闭（`SetConnMaxIdleTime`）：合成数据省 4–8 MB，
   正式规模可能更多。风险中：大库上的查询延迟要用 Benchmark 与正式规模的副本验证。改动在 `host/internal/store`。不改产品行为，不需要 ADR。
4. **Go 运行时调参**：GOGC=50 省约 2 MB、CPU +15%；`MemProfileRate = 0` 约 1.5 MB（推测）。收益小，不建议优先做。
   `GOMEMLIMIT` 只适合作为很宽的安全上限，压到接近实际用量会让 CPU 成倍上升。
5. **不建议**为了内存合并进程或把 Host 改回 Swift：第二个进程的固定成本约 19 MB，是 ADR-0019 的直接代价；要改需要重开 ADR。

## 8. 没有测到的

- 真实 App（开关打开）的 Client：屏幕录制授权与真实数据目录的限制，没有运行；用评测程序与最小程序代替。
- 正式规模数据（约 1.2 GB）下的 Host：没有正式规模的合成库，也不能打开真实数据。SQLite 缓存的上限按 11 个连接 × 2 MB 推算约 22 MB（推测）。
- 带真实模型的记忆生成时序（脚本模型 0 秒完成），以及 Claude Code 子进程与加载了模型的 `amai-inference`。
- 毫秒级单个请求的峰值内存（采样间隔 100–250 ms）。
- Swift 一侧 protobuf 编解码与连接缓冲的单独占用（被 Client 的其他内存淹没）。
- 0.3.0 与本分支带模型运行之间感知阶段 +30 MB 的来源。
- 多数调参实验只有 1 次，差别在 2 MB 以内的结论不可靠。

## 附：测量方法与文件

- 外部采样：自写的 `pidmem`（`proc_pid_rusage`，每 250 ms 采评测进程与它的子进程），与评测日志的时间戳对齐。
- 插桩（临时 worktree，已删除）：`ResourceMeter.stop` 后调用 `footprint` / `vmmap --summary` / `heap`；Host 在环境变量开启时监听 127.0.0.1 的 pprof；
  `AMEM_CACHE_SIZE`、`AMEM_READERS` 改 Host 的 `cache_size` 与读连接数；评测 CLI 在 `AMEM_SCRIPTED=1` 时用脚本模型（引擎名必须是 `scripted`，否则拒绝运行）。
- 运行：不带模型的 Host / 进程内各 1 次（`--repeat 2`，含压力实验）；脚本模型 Host / 进程内各 1 次（`--repeat 2`，含压力实验与快照）；
  调参 7 次；0.3.0 / 本分支进程内 / 本分支 Host 驱动交替各 3 次。测量期间没有同时构建；日常 Amai 照常在后台运行。
