import Foundation

// Efficiency：处理屏幕活动要花多少资源。五个评价项共用一批读数：
// 各阶段在同一个进程里顺序运行，进程级的读数按阶段切开，就是那一层的消耗（`ResourceMeter`）。
// 归不到某一层的（进程外的模型、子进程）单独列出或标为不可测，不编造模块级的数字。

enum EfficiencyEvaluator {
    /// 按阶段合并各场景的读数。
    static func stages(_ ctx: EvalContext) -> [(stage: String, rows: [(run: ScenarioRun, r: StageResources)])] {
        var order: [String] = []
        var groups: [String: [(ScenarioRun, StageResources)]] = [:]
        for run in ctx.runs {
            for r in run.resources {
                if groups[r.stage] == nil { order.append(r.stage) }
                groups[r.stage, default: []].append((run, r))
            }
        }
        return order.map { ($0, groups[$0]!.map { (run: $0.0, r: $0.1) }) }
    }

    /// 资源读数（CPU、GPU、内存、能耗）的运行条件，带上评测方法（docs/benchmark.md §7.7）。
    /// 条件不同的测量 `compare` 标为不可比：方法 2 的资源读数不与方法 1（结果里没有这段说明）的比较；其余指标的条件不变。
    /// 压力实验在评测进程里运行时（没有设 `stressWorker`：单元测试与参照测试）条件保持原样，参照不随之改变。
    /// 评价另一个进程里的 Node 时也写明：感知的读数是那个进程的，不与在评测进程里采集的比较。
    static func resourceConditions(_ ctx: EvalContext, _ base: String) -> String {
        let base = hasNodeProcess(ctx) ? "\(base)；感知在独立的 Node 进程" : base
        guard ctx.options.stressWorker != nil else { return base }
        return "\(base)；评测方法 \(BenchResult.currentMethod)：压力实验在独立进程，场景结束即关闭 Host"
    }

    /// 被评价的 Node 在另一个进程里（docs/benchmark.md §7.13）。
    static func hasNodeProcess(_ ctx: EvalContext) -> Bool { ctx.options.driver?.node != nil }
    /// 这一阶段量的是那个进程：不含画合成画面的开销，只含收下画面的。
    static func measuresNode(_ ctx: EvalContext, _ stage: String) -> Bool { hasNodeProcess(ctx) && stage.hasPrefix("perception") }

    static func hours(_ rows: [(run: ScenarioRun, r: StageResources)]) -> Double {
        rows.reduce(0) { $0 + ($1.r.contentSeconds ?? $1.run.contentSeconds) } / 3600
    }

    static func compute(_ ctx: EvalContext) {
        let stages = stages(ctx)
        guard !stages.isEmpty else {
            for s in MetricCatalog.specs(for: .compute) { ctx.add(MetricWriter(s).missing("没有运行任何场景")) }
            return
        }
        var anyGPU = false
        for (stage, rows) in stages {
            let h = hours(rows)
            let ids = rows.map(\.run.datasetId)
            let variant = "阶段=\(stage)"
            let cpu = rows.reduce(0) { $0 + $1.r.cpuSeconds }
            let harness = stage.hasPrefix("perception") ? rows.reduce(0) { $0 + $1.run.trace.harnessSeconds } : 0
            let isolated = measuresNode(ctx, stage)
            let conditions = resourceConditions(ctx, "每小时屏幕活动；评测机器上测得")
            ctx.add(MetricWriter(MetricCatalog.cpuSeconds, datasets: ids, conditions: conditions).value(
                h > 0 ? cpu / h : cpu, n: rows.count, variant: variant,
                note: harness > 0 ? "含评测装置\(isolated ? "经管道送来合成画面" : "画合成画面")的约 \(String(format: "%.0f", harness / max(h, 1e-9))) 秒/小时（墙钟，单线程，上界）；扣除后约 \(String(format: "%.0f", max(0, cpu - harness) / max(h, 1e-9))) 秒/小时" : nil
            ))
            let child = rows.reduce(0) { $0 + $1.r.childCpuSeconds }
            if child > 0.5 {
                ctx.add(MetricWriter(MetricCatalog.cpuSeconds, datasets: ids, conditions: conditions).value(
                    h > 0 ? child / h : child, n: rows.count, variant: "\(variant)（子进程）", note: "这一阶段内结束的子进程（Claude Code CLI）；模型推理在云端，不在其中"
                ))
            }
            let gpu = rows.compactMap(\.r.gpuSeconds)
            if !gpu.isEmpty {
                anyGPU = true
                ctx.add(MetricWriter(MetricCatalog.gpuSeconds, datasets: ids, conditions: conditions).value(h > 0 ? gpu.reduce(0, +) / h : gpu.reduce(0, +), n: rows.count, variant: variant))
            }
            let wall = rows.reduce(0) { $0 + $1.r.wallSeconds }
            ctx.add(MetricWriter(MetricCatalog.memoryAverage, datasets: ids, conditions: resourceConditions(ctx, "进程 phys_footprint，每 100 ms 采样")).value(
                wall > 0 ? rows.reduce(0) { $0 + $1.r.averageFootprintMB * $1.r.wallSeconds } / wall : 0, n: rows.count, variant: variant,
                note: stage.hasPrefix("perception") ? "含评测装置的合成画面（每块屏幕一张 2 倍分辨率的位图\(isolated ? "，经管道收到的那一份" : "")）" : nil
            ))
            ctx.add(MetricWriter(MetricCatalog.memoryPeak, datasets: ids, conditions: resourceConditions(ctx, "进程 phys_footprint，每 100 ms 采样")).value(
                rows.map(\.r.peakFootprintMB).max() ?? 0, n: rows.count, variant: variant
            ))
        }
        if !anyGPU {
            ctx.add(MetricWriter(MetricCatalog.gpuSeconds).notApplicable(
                (hasNodeProcess(ctx) ? "读不到 Node 进程的 GPU 时间；其余阶段：" : "") + "内核的进程 GPU 时间读数为 0：无法区分「没有用到 GPU」与「这台机器不上报」，不记为 0。Apple Vision 的识别可能用到 GPU / ANE，本机模型推理肯定用到——需要 powermetrics（root）才能测"
            ))
        }
        // 按进程分列（另外的指标；上面几项不变，量的仍是评测进程）。
        for (stage, rows) in stages { processCompute(ctx, stage: stage, rows: rows) }
    }

    /// 没有 Hub 进程时 Hub 一项的说明。
    static let noHubProcess = "进程内驱动：被测系统与评测在同一个进程里，没有单独的 Host 进程"

    static func processVariant(_ stage: String, _ process: String) -> String { "阶段=\(stage)；进程=\(process)" }

    static func clientNote(_ ctx: EvalContext, _ stage: String) -> String {
        measuresNode(ctx, stage) ? "Node 进程（含收下合成画面的开销；评测装置在另一个进程里）" : "评测进程自己（感知与评测装置在其中）"
    }

    /// CPU 与内存按进程分列：Node（评测进程，感知在其中）、Hub（被测系统所在的进程）、合计。
    static func processCompute(_ ctx: EvalContext, stage: String, rows: [(run: ScenarioRun, r: StageResources)]) {
        let h = hours(rows)
        let ids = rows.map(\.run.datasetId)
        func perHour(_ seconds: Double) -> Double { h > 0 ? seconds / h : seconds }
        let hosts = rows.compactMap(\.r.hub)
        let hasHub = hosts.count == rows.count && !rows.isEmpty
        let wall = rows.reduce(0) { $0 + $1.r.wallSeconds }
        func weighted(_ value: ((run: ScenarioRun, r: StageResources)) -> Double) -> Double { wall > 0 ? rows.reduce(0) { $0 + value($1) * $1.r.wallSeconds } / wall : 0 }

        let cpu = MetricWriter(MetricCatalog.processCpuSeconds, datasets: ids, conditions: resourceConditions(ctx, "每小时屏幕活动；评测机器上测得"))
        let client = rows.reduce(0) { $0 + $1.r.cpuSeconds }, children = rows.reduce(0) { $0 + $1.r.childCpuSeconds }
        ctx.add(cpu.value(perHour(client), n: rows.count, variant: processVariant(stage, "Client"), note: clientNote(ctx, stage)))
        if hasHub {
            let hub = hosts.reduce(0) { $0 + $1.cpuSeconds + ($1.childCpuSeconds ?? 0) }
            ctx.add(cpu.value(perHour(hub), n: rows.count, variant: processVariant(stage, "Host"),
                              note: hosts.contains { $0.childCpuSeconds == nil } ? "Host 没有报告它的子进程的 CPU 时间：不含在内" : "含 Host 报告的已结束子进程"))
            ctx.add(cpu.value(perHour(client + children + hub), n: rows.count, variant: processVariant(stage, "合计"),
                              note: measuresNode(ctx, stage) ? "Client + Host" : "Client + 评测进程已结束的子进程 + Host"))
        } else {
            ctx.add(cpu.notApplicable(noHubProcess, variant: processVariant(stage, "Host")))
            ctx.add(cpu.value(perHour(client + children), n: rows.count, variant: processVariant(stage, "合计"), note: "没有 Host 进程：评测进程与它已结束的子进程"))
        }

        let conditions = resourceConditions(ctx, "phys_footprint，每 100 ms 采样")
        let average = MetricWriter(MetricCatalog.processMemoryAverage, datasets: ids, conditions: conditions)
        let peak = MetricWriter(MetricCatalog.processMemoryPeak, datasets: ids, conditions: conditions)
        let clientAverage = weighted { $0.r.averageFootprintMB }, clientPeak = rows.map(\.r.peakFootprintMB).max() ?? 0
        ctx.add(average.value(clientAverage, n: rows.count, variant: processVariant(stage, "Client")))
        ctx.add(peak.value(clientPeak, n: rows.count, variant: processVariant(stage, "Client")))
        if hasHub {
            ctx.add(average.value(weighted { $0.r.hub?.averageFootprintMB ?? 0 }, n: rows.count, variant: processVariant(stage, "Host")))
            ctx.add(peak.value(hosts.map(\.peakFootprintMB).max() ?? 0, n: rows.count, variant: processVariant(stage, "Host")))
            ctx.add(average.value(weighted { $0.r.hub?.combinedAverageFootprintMB ?? 0 }, n: rows.count, variant: processVariant(stage, "合计")))
            ctx.add(peak.value(hosts.map(\.combinedPeakFootprintMB).max() ?? 0, n: rows.count, variant: processVariant(stage, "合计"), note: "同一采样时刻两边之和的最大值"))
        } else {
            ctx.add(average.notApplicable(noHubProcess, variant: processVariant(stage, "Host")))
            ctx.add(peak.notApplicable(noHubProcess, variant: processVariant(stage, "Host")))
            ctx.add(average.value(clientAverage, n: rows.count, variant: processVariant(stage, "合计"), note: "没有 Host 进程：就是评测进程"))
            ctx.add(peak.value(clientPeak, n: rows.count, variant: processVariant(stage, "合计"), note: "没有 Host 进程：就是评测进程"))
        }
    }

    static func energy(_ ctx: EvalContext) {
        let stages = stages(ctx)
        var any = false
        for (stage, rows) in stages {
            let energies = rows.compactMap(\.r.energyJoules)
            guard energies.count == rows.count, !rows.isEmpty else { continue }
            any = true
            let seconds = hours(rows) * 3600
            ctx.add(MetricWriter(MetricCatalog.extraPower, datasets: rows.map(\.run.datasetId), conditions: resourceConditions(ctx, "内核按进程记账的能耗（proc_pid_rusage ri_energy_nj），评测机器上测得")).value(
                seconds > 0 ? energies.reduce(0, +) / seconds : 0, n: rows.count, variant: "阶段=\(stage)",
                note: "阶段能耗合计 \(MeasureUnit.joules.format(energies.reduce(0, +)))，对应 \(String(format: "%.0f", seconds)) 秒屏幕活动；只含\(measuresNode(ctx, stage) ? "Node 进程" : "本进程") CPU 侧的估算，不含 GPU / ANE、屏幕与云端"
                    + (stage.hasPrefix("perception") ? "；含评测装置\(measuresNode(ctx, stage) ? "经管道送来" : "画")合成画面的开销" : "")
            ))
        }
        if !any {
            ctx.add(MetricWriter(MetricCatalog.extraPower).notApplicable("这台机器的内核没有给出进程能耗记账（读数为 0）"))
            ctx.add(MetricWriter(MetricCatalog.processExtraPower).notApplicable("这台机器的内核没有给出进程能耗记账（读数为 0）"))
        }
        // 按进程分列（另外的指标；上面一项不变，量的仍是评测进程）。
        for (stage, rows) in stages {
            let energies = rows.compactMap(\.r.energyJoules)
            guard energies.count == rows.count, !rows.isEmpty else { continue }
            let seconds = hours(rows) * 3600
            func power(_ joules: Double) -> Double { seconds > 0 ? joules / seconds : 0 }
            let w = MetricWriter(MetricCatalog.processExtraPower, datasets: rows.map(\.run.datasetId), conditions: resourceConditions(ctx, "内核按进程记账的能耗（proc_pid_rusage ri_energy_nj），评测机器上测得"))
            let client = energies.reduce(0, +)
            ctx.add(w.value(power(client), n: rows.count, variant: processVariant(stage, "Client"), note: clientNote(ctx, stage)))
            let hosts = rows.compactMap(\.r.hub)
            if hosts.count == rows.count {
                let hubEnergies = hosts.compactMap(\.energyJoules)
                if hubEnergies.count == hosts.count {
                    ctx.add(w.value(power(hubEnergies.reduce(0, +)), n: rows.count, variant: processVariant(stage, "Host")))
                    ctx.add(w.value(power(client + hubEnergies.reduce(0, +)), n: rows.count, variant: processVariant(stage, "合计")))
                } else {
                    ctx.add(w.notApplicable("内核没有给出 Host 进程的能耗记账（读数为 0）", variant: processVariant(stage, "Host")))
                    ctx.add(w.notApplicable("内核没有给出 Host 进程的能耗记账：合计不完整，不给出", variant: processVariant(stage, "合计")))
                }
            } else {
                ctx.add(w.notApplicable(noHubProcess, variant: processVariant(stage, "Host")))
                ctx.add(w.value(power(client), n: rows.count, variant: processVariant(stage, "合计"), note: "没有 Host 进程：就是评测进程"))
            }
        }
    }

    static func storage(_ ctx: EvalContext) {
        let runs = ctx.runs
        guard !runs.isEmpty else {
            for s in MetricCatalog.specs(for: .storage) { ctx.add(MetricWriter(s).missing("没有运行任何场景")) }
            return
        }
        let perception = ctx.perceptionRuns
        let pool = perception.isEmpty ? runs : perception
        let h = pool.reduce(0) { $0 + $1.contentSeconds } / 3600
        let ids = pool.map(\.datasetId)
        let w = MetricWriter(MetricCatalog.storageGrowth, datasets: ids, conditions: perception.isEmpty ? "按构造入库：没有图像" : "正式采集器，保存脱敏后的图像（HEIC）")
        func perHour(_ bytes: Double) -> Double { h > 0 ? bytes / h : bytes }
        ctx.add(w.value(perHour(Double(pool.reduce(0) { $0 + $1.storeBytes })), n: pool.count, note: "主数据库目录：数据库文件（含索引、WAL）与图像"))
        let stats = pool.compactMap(\.statistics)
        if stats.count == pool.count {
            ctx.add(w.value(perHour(Double(stats.reduce(0) { $0 + $1.blockBytes + $1.axBlockBytes })), n: pool.count, variant: "文字块", note: "识别文字与辅助功能文字的块字节"))
            let index = stats.compactMap(\.indexBytes)
            if index.count == stats.count { ctx.add(w.value(perHour(Double(index.reduce(0, +))), n: pool.count, variant: "全文索引")) }
            ctx.add(w.value(perHour(Double(stats.reduce(0) { $0 + $1.imageBytes })), n: pool.count, variant: "图像"))
        }
        if !perception.isEmpty {
            ctx.add(w.value(perHour(Double(perception.reduce(0) { $0 + $1.trace.rawSpoolBytes })), n: perception.count, variant: "原始缓冲",
                            note: "未脱敏的整屏视频分段，72 小时 / 2 GB 上限内自动删除，不是长期存储"))
        }
        // 重复数据：不同的块里完全相同的文字。
        var total = 0, unique = 0
        var groups: [(String, Double, Double)] = []
        for run in runs {
            var blocks: [Int64: String] = [:]
            for o in run.observations.values { for b in o.blocks { blocks[b.id] = b.text } }
            let bytes = blocks.values.reduce(0) { $0 + $1.utf8.count }
            let distinct = Set(blocks.values).reduce(0) { $0 + $1.utf8.count }
            total += bytes
            unique += distinct
            groups.append((run.datasetId, Double(bytes - distinct), Double(bytes)))
        }
        ctx.add(MetricWriter(MetricCatalog.duplicateShare, datasets: runs.map(\.datasetId)).ratio(
            total - unique, total, note: "分子分母是字节数；同一行文字在不同窗口 / 不同上下文里各存一份属于设计（按上下文去重）",
            breakdowns: [Breakdown(by: "scenario", counts: groups, direction: .lowerIsBetter)]
        ))
    }

    static func latency(_ ctx: EvalContext) {
        let perception = ctx.perceptionRuns
        let pids = perception.map(\.datasetId)
        // 采集延迟与信息可用延迟。
        var delays: [Double] = [], availability: [Double] = []
        for run in perception {
            let ticks = run.trace.ticks
            for t in ctx.traces(run) {
                guard let d = t.captureDelay else { continue }
                delays.append(d)
                // 那一批从截图到入库完成的实测耗时。
                let seen = t.sightings.map(\.start).min()!
                let processing = ticks.first { $0.outcome == "captured" && $0.time >= seen.addingTimeInterval(d - 0.3) }?.milliseconds ?? 0
                availability.append(d + processing / 1000)
            }
        }
        let captureWriter = MetricWriter(MetricCatalog.captureDelay, datasets: pids, conditions: "场景时间；事件触发 + 定时兜底")
        ctx.add(delays.isEmpty ? captureWriter.missing("没有走正式采集器的场景") : captureWriter.samples(delays, note: "只统计被采到的事实；没采到的见 Capture"))
        let availabilityWriter = MetricWriter(MetricCatalog.availabilityDelay, datasets: pids, conditions: "采集延迟（场景时间）+ 该批识别与入库耗时（实测）")
        ctx.add(availability.isEmpty ? availabilityWriter.missing("没有走正式采集器的场景") : availabilityWriter.samples(availability))

        let ocr = perception.flatMap(\.trace.recognitionMilliseconds)
        let recognition = MetricWriter(MetricCatalog.recognitionTime, datasets: pids, conditions: "单个窗口的裁剪图，Apple Vision .accurate，真实时钟，评测机器上测得")
        ctx.add(ocr.isEmpty ? recognition.missing("没有走正式采集器的场景") : recognition.samples(ocr, useMedian: true))
        ctx.add(recognition.notApplicable("场景里的辅助功能节点是直接给出的，没有向真实应用查询：读取耗时在合成评测里测不了（实机数字见 E3）", variant: "辅助功能读取"))

        for mode in ["perception", "direct"] {
            let runs = ctx.runs.filter { $0.mode == mode }
            let values = runs.flatMap { $0.trace.batches.map(\.ingestMs) }
            guard !values.isEmpty else { continue }
            ctx.add(MetricWriter(MetricCatalog.ingestTime, datasets: runs.map(\.datasetId), conditions: mode == "perception" ? "WindowBatchIngest：脱敏、L4 检测、去重、写入，图像另行排队" : "ObservationBridge（按构造入库，没有图像）")
                .samples(values, variant: mode == "perception" ? nil : "按构造入库", useMedian: true))
        }
        if !ctx.runs.contains(where: { !$0.trace.batches.isEmpty }) { ctx.add(MetricWriter(MetricCatalog.ingestTime).missing("没有运行任何场景")) }

        let overview = ctx.runs.flatMap { $0.overviews.map(\.milliseconds) }
        let overviewWriter = MetricWriter(MetricCatalog.overviewTime, datasets: ctx.datasetIds, conditions: "perceptionOverview，\(ctx.runs.first?.overviews.first?.budget ?? 6000) 字符预算")
        ctx.add(overview.isEmpty ? overviewWriter.missing("没有运行任何场景") : overviewWriter.samples(overview, useMedian: true))
        let search = ctx.runs.flatMap { $0.searches.map(\.milliseconds) }
        let searchWriter = MetricWriter(MetricCatalog.searchTime, datasets: ctx.datasetIds, conditions: "searchObservations，前 10 条")
        ctx.add(search.isEmpty ? searchWriter.missing("场景里没有带检索词的题目") : searchWriter.samples(search, useMedian: true))

        let generated = ctx.runs.filter { $0.generation != nil }
        let generationWriter = MetricWriter(MetricCatalog.generationTime, datasets: generated.map(\.datasetId), conditions: generated.first.map { "引擎 \($0.generation!.engine)" })
        if generated.isEmpty {
            ctx.add(generationWriter.missing("没有选择记忆生成引擎（--engine claude）"))
        } else {
            for mode in ["incremental", "day_close"] {
                let seconds = generated.flatMap { $0.generation!.runs.filter { $0.mode == mode }.map(\.seconds) }
                if !seconds.isEmpty { ctx.add(generationWriter.samples(seconds, variant: mode == "incremental" ? "增量运行" : "日终运行")) }
            }
        }
        MCPLatencyEvaluator.latency(ctx)
    }

    static func model(_ ctx: EvalContext) {
        MCPLatencyEvaluator.model(ctx)
        let runs = ctx.runs.filter { $0.generation != nil }
        guard !runs.isEmpty else {
            for s in MetricCatalog.specs(for: .model) where s.id != MetricCatalog.mcpModelCalls.id { ctx.add(MetricWriter(s).missing("没有选择记忆生成引擎（--engine claude）")) }
            return
        }
        let ids = runs.map(\.datasetId)
        let all = runs.flatMap { $0.generation!.runs }
        let h = runs.reduce(0) { $0 + $1.contentSeconds } / 3600
        let engine = runs[0].generation!.engine
        let conditions = "引擎 \(engine)；每小时屏幕活动（含日终运行）；\(all.count) 次运行"
        func sum(_ k: KeyPath<AgentRunStat, Int>) -> Int { all.reduce(0) { $0 + $1[keyPath: k] } }
        func perHour(_ v: Int) -> Double { h > 0 ? Double(v) / h : Double(v) }
        func w(_ s: MetricSpec) -> MetricWriter { MetricWriter(s, datasets: ids, conditions: conditions) }
        ctx.add(w(MetricCatalog.inputTokens).value(perHour(sum(\.inputTokens)), n: all.count, note: "合计 \(sum(\.inputTokens))；每步重发全部上下文，是累计值"))
        ctx.add(w(MetricCatalog.outputTokens).value(perHour(sum(\.outputTokens)), n: all.count,
                                                    note: "合计 \(sum(\.outputTokens))" + (engine.hasPrefix("claude-code") ? "；Claude Code 逐条消息上报的 output_tokens 不可靠，只作参考" : "")))
        ctx.add(w(MetricCatalog.cacheHit).ratio(sum(\.cachedInputTokens), sum(\.inputTokens), note: "分子分母是 token 数"))
        ctx.add(w(MetricCatalog.modelCalls).value(perHour(sum(\.steps)), n: all.count, note: "合计 \(sum(\.steps)) 步"))
        ctx.add(w(MetricCatalog.toolCalls).value(perHour(sum(\.toolCalls)), n: all.count, note: "合计 \(sum(\.toolCalls)) 次"))
        ctx.add(w(MetricCatalog.toolCalls).ratio(sum(\.invalidToolCalls), sum(\.toolCalls), variant: "无效调用比例"))
        let completed = all.filter { $0.status == "completed" }.count
        ctx.add(w(MetricCatalog.modelCalls).ratio(all.count - completed, all.count, variant: "未正常结束的运行比例", note: "超限、超时、失败、没做完都算"))
        ctx.add(w(MetricCatalog.toolCalls).ratio(sum(\.writesRejected), sum(\.writesAccepted) + sum(\.writesRejected), variant: "写入被校验拒绝的比例"))
        // 读后分类：App 里它与记忆生成用同一个模型，是模型用量的一部分。
        let usage = runs.compactMap { $0.generation?.classification }
        if !usage.isEmpty {
            let input = usage.reduce(0) { $0 + $1.inputTokens }, requests = usage.reduce(0) { $0 + $1.requests }
            ctx.add(w(MetricCatalog.inputTokens).value(perHour(input), n: requests, variant: "读后分类", note: "合计 \(input)；Agent 读到的未分类内容由同一个模型定级（与 App 相同）。不含在上面的记忆生成输入里"))
            ctx.add(w(MetricCatalog.outputTokens).value(perHour(usage.reduce(0) { $0 + $1.outputTokens }), n: requests, variant: "读后分类"))
            ctx.add(w(MetricCatalog.cacheHit).ratio(usage.reduce(0) { $0 + $1.cachedInputTokens }, input, variant: "读后分类"))
            ctx.add(w(MetricCatalog.modelCalls).value(perHour(requests), n: requests, variant: "读后分类的请求", note: "合计 \(requests) 次，其中失败或不完整 \(usage.reduce(0) { $0 + $1.failed }) 次；结束时仍未分类的内容块 \(usage.reduce(0) { $0 + $1.unclassifiedBlocks }) 个（没有被读到的）"))
        } else {
            ctx.note("这次运行没有开启读后分类：Agent 读到的屏幕内容保持未分类，助手（下游）读不到屏幕历史里未分类的部分。")
        }
        ctx.add(w(MetricCatalog.inferenceCost).notApplicable(
            engine.hasPrefix("claude-code") ? "Claude 订阅按额度计费，不按 token 计价；运行记录里也没有费用字段。按 API 价目折算需要一张价目表，仓库里没有，不估算"
                : "本机模型没有按量计费的推理费用（电费见 Energy）"
        ))

        // 包含重试在内的全部实际消耗（另外的指标；上面几项与它们的条件不变）。
        // 上面几项的条件里写着运行次数：多重试一次就与基线不可比。这几项不写运行次数，把每一次运行（含失败后重试的）、
        // 被测系统在运行内部重试的模型调用（它上报时）与读后分类都计入。
        let retries = all.filter { ($0.attempt ?? 1) > 1 }.count
        func actual(_ own: KeyPath<AgentRunStat, Int>, _ inner: KeyPath<SUTTokenUsage, Int>) -> Int {
            all.reduce(0) { $0 + ($1.allAttempts?[keyPath: inner] ?? $1[keyPath: own]) }
        }
        let classificationInput = usage.reduce(0) { $0 + $1.inputTokens }, classificationOutput = usage.reduce(0) { $0 + $1.outputTokens }
        let classificationRequests = usage.reduce(0) { $0 + $1.requests }
        let totalConditions = "引擎 \(engine)；每小时屏幕活动（含日终运行）；含失败后重试的运行、运行内部重试的模型调用与读后分类"
        func total(_ s: MetricSpec) -> MetricWriter { MetricWriter(s, datasets: ids, conditions: totalConditions) }
        let breakdown = "\(all.count) 次运行，其中重试 \(retries) 次" + (all.contains { $0.allAttempts != nil } ? "；含被测系统上报的运行内部重试" : "；被测系统没有上报运行内部的重试")
        let input = actual(\.inputTokens, \.inputTokens), output = actual(\.outputTokens, \.outputTokens), calls = actual(\.steps, \.modelCalls)
        ctx.add(total(MetricCatalog.totalInputTokens).value(perHour(input + classificationInput), n: all.count,
                                                            note: "合计 \(input + classificationInput)：记忆生成 \(input)（\(breakdown)），读后分类 \(classificationInput)"))
        ctx.add(total(MetricCatalog.totalOutputTokens).value(perHour(output + classificationOutput), n: all.count,
                                                             note: "合计 \(output + classificationOutput)：记忆生成 \(output)，读后分类 \(classificationOutput)"))
        ctx.add(total(MetricCatalog.totalModelCalls).value(perHour(calls + classificationRequests), n: all.count,
                                                           note: "合计 \(calls + classificationRequests)：记忆生成 \(calls) 步，读后分类 \(classificationRequests) 次请求"))
        ctx.add(total(MetricCatalog.generationRetries).value(Double(retries), n: all.count, note: retries == 0 ? "每一段都只运行了一次" : "\(breakdown)；条件里写着运行次数的几项会因此与基线不可比"))
    }
}
