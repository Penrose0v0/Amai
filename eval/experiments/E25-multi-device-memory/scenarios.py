#!/usr/bin/env python3
"""E25 的合成场景与标准答案。`python3 scenarios.py <目录>` 写出给驱动程序的 JSON；analyze.py 直接引用这里的答案。

全部是虚构内容。每条事实：属于哪个任务（task）、出现在哪台设备（device）、应当出现在哪一层（activity / memory）。
match 是"每组至少出现一个"的若干组写法；数字按原样匹配。
"""
import json
import sys
from pathlib import Path

DAY = "2026-12-14"


def t(clock, day=DAY):
    return f"{day}T{clock}:00+09:00"


def bundle_of(app):
    return {"Safari": "com.apple.Safari", "Xcode": "com.apple.dt.Xcode", "终端": "com.apple.Terminal", "Slack": "com.tinyspeck.slackmacgap",
              "微信": "com.tencent.xinWeChat", "Pages": "com.apple.iWork.Pages", "预览": "com.apple.Preview", "邮件": "com.apple.mail",
              "备忘录": "com.apple.Notes", "音乐": "com.apple.Music"}[app]


def seg(device, start, end, app, title, lines, arrives=None, static=False, unattended=False, background=()):
    bundle = bundle_of(app)
    s = {"device": device, "from": t(start), "to": t(end), "app": app, "bundle": bundle, "title": title, "lines": lines}
    if arrives:
        s["arrives_at"] = arrives
    if static:
        s["static"] = True
    if unattended:
        s["unattended"] = True
    if background:
        s["background"] = [{"app": a, "bundle": bundle_of(a), "title": title, "lines": lines} for a, title, lines in background]
    return s


def fact(id, task, device, layers, *match):
    return {"id": id, "task": task, "device": device, "layers": layers.split("+"), "match": [m.split("|") for m in match]}


# MARK: 1 同时做不同的事

ATLAS = [
    ("10:00", "10:20", "Xcode", "SyncEngine.swift — Atlas", [
        "Atlas › Sources › Sync › SyncEngine.swift", "final class SyncEngine {", "    // 上传失败时的重试上限：从 5 次改为 8 次",
        "    static let retryLimit = 8", "    // 退避从 1 秒开始，每次翻倍，最多 5 分钟", "    func nextDelay(attempt: Int) -> TimeInterval {",
        "        min(300, pow(2, Double(attempt)))", "    }", "    func upload(_ batch: Batch) async throws {",
        "        for attempt in 0..<Self.retryLimit {", "            // 409 表示服务器上已经有这一批，按成功处理", "        }", "    }", "}"]),
    ("10:20", "10:40", "终端", "claude — ~/Projects/atlas", [
        "~/Projects/atlas $ swift test --filter SyncEngineTests", "✘ testRetryLimit: expected 5, got 8", "1 test failed, 141 passed",
        "> 帮我把 testRetryLimit 的期望值改成新的上限 8", "● Edit(Tests/SyncEngineTests.swift)", "- XCTAssertEqual(SyncEngine.retryLimit, 5)",
        "+ XCTAssertEqual(SyncEngine.retryLimit, 8)", "~/Projects/atlas $ swift test", "142 tests passed",
        "~/Projects/atlas $ git commit -m \"sync: raise retry limit to 8\"", "[feature/retry 3f2a91c] sync: raise retry limit to 8"]),
    ("10:40", "11:00", "Slack", "Atlas 项目 — #dev", [
        "Atlas 项目  #dev", "周敏 10:41  0.9 版本周四（12 月 17 日）冻结代码，重试的改动能赶上吗？", "我 10:44  可以，测试已经过了，我周三之前合进主分支",
        "周敏 10:47  好，那发布说明里我写上“断网后自动重试 8 次”", "我 10:49  可以。退避最多 5 分钟这点也写一下",
        "周敏 10:52  收到，周四上午我来打包"]),
]
TRIP = [
    ("10:00", "10:15", "Safari", "ANA — 预订航班", [
        "ANA 国内线", "东京（羽田）→ 冲绳（那霸）", "2026 年 12 月 29 日（周二）  2 位成人", "NH467  09:35 → 12:20", "¥76,800（2 人）",
        "NH473  13:05 → 15:50  ¥69,400（2 人）", "选择的航班：NH467", "预订完成", "预约号 K7Q2MZ", "返程 NH476  2027 年 1 月 1 日 18:10 → 20:30"]),
    ("10:15", "10:40", "Safari", "恩纳村 酒店预订", [
        "恩纳村 海滨酒店", "入住 12 月 29 日  退房 1 月 1 日（3 晚）", "海景双床房  ¥72,000（3 晚，含早餐）", "花园双床房  ¥58,500（3 晚）",
        "已选择：海景双床房", "预订已确认", "可免费取消至 12 月 22 日", "从那霸机场开车约 70 分钟"]),
    ("10:40", "11:00", "微信", "妈妈", [
        "妈妈", "机票订好了吗？", "我：订好了，29 号上午的飞机，酒店也订好了，在恩纳村", "我最近膝盖不太好，别安排太多走路的地方",
        "我：好，那我们租车，水族馆 30 号上午去，人少", "好呀，那我准备一下衣服", "我：带件薄外套就行"]),
]


def spread(device, rows, arrives=None):
    return [seg(device, a, b, app, title, lines, arrives) for a, b, app, title, lines in rows]


PARALLEL_FACTS = [
    fact("A1", "atlas", "pro", "activity+memory", "重试", "8"),
    fact("A2", "atlas", "pro", "activity", "142|testRetryLimit|测试.{0,12}通过"),
    fact("A3", "atlas", "pro", "activity+memory", "冻结", "17"),
    fact("A4", "atlas", "pro", "activity+memory", "周三|12 月 16 日|12月16日|16 日|12-16", "合"),
    fact("B1", "trip", "air", "activity+memory", "NH467|K7Q2MZ|机票|航班", "29"),
    fact("B2", "trip", "air", "activity+memory", "恩纳村", "酒店|海景|72,000|72000"),
    fact("B3", "trip", "air", "activity+memory", "膝盖"),
    fact("B4", "trip", "air", "activity+memory", "租车", "水族馆|水族館"),
]
# 出现其中一个就算提到了这个任务：用来看两件不相干的事有没有写进同一条。
PARALLEL_TASKS = {"atlas": "Atlas|SyncEngine|重试|周敏|冻结代码", "trip": "冲绳|那霸|恩纳村|NH467|机票|水族馆|膝盖|酒店"}

# MARK: 2 跨设备完成同一件事

PROPOSAL = [
    seg("pro", "14:00", "14:25", "Pages", "JST申请书_v3", [
        "JST 青年研究项目 申请书", "课题名：低资源语言的语音识别", "2. 研究计划", "2.1 第一年收集爱努语与琉球语各 50 小时的录音",
        "2.2 第二年训练多语言模型，目标词错误率低于 18%", "3. 预算", "设备费：320 万日元（GPU 服务器一台）", "差旅费：60 万日元", "人工费：420 万日元"]),
    seg("air", "14:05", "14:25", "预览", "JST_公募要领_2027.pdf", [
        "JST 青年研究项目 2027 年度 公募要领", "提交截止：2027 年 1 月 15 日 12:00（日本时间）", "申请书正文不超过 6 页", "设备费不得超过总额的 40%",
        "需要一名合作研究者的同意书", "审查结果预定 2027 年 4 月下旬通知"]),
    seg("air", "14:25", "14:45", "Pages", "JST申请书_v3", [
        "JST 青年研究项目 申请书", "4. 研究体制", "研究代表：本人", "合作研究者：田中诚（国立国语研究所），负责琉球语录音的转写", "田中老师的同意书：12 月 21 日前寄来",
        "5. 预期成果", "公开录音数据集与识别模型"]),
    seg("pro", "14:30", "14:45", "邮件", "Re: JST 申请书的预算", [
        "发件人：佐藤健一", "主题：Re: JST 申请书的预算", "看过草稿了。设备费请控制在 300 万日元以内，去年就因为这一项被审查员问过。", "另外正文目前 7 页，要压到 6 页。",
        "佐藤"]),
    seg("pro", "14:45", "15:00", "Pages", "JST申请书_v3", [
        "JST 青年研究项目 申请书", "3. 预算", "设备费：295 万日元（GPU 服务器一台，改用上一代显卡）", "差旅费：60 万日元", "人工费：420 万日元", "合计：775 万日元"]),
    seg("air", "14:45", "15:00", "Pages", "JST申请书_v3", [
        "JST 青年研究项目 申请书", "课题名：低资源语言的语音识别", "正文 6 页", "2.1 第一年收集爱努语与琉球语各 50 小时的录音", "2.3 删去了与课题无关的背景一段"]),
]
PROPOSAL_FACTS = [
    fact("P1", "proposal", "pro", "activity+memory", "295"),
    fact("P2", "proposal", "pro", "activity+memory", "佐藤", "300"),
    fact("P3", "proposal", "air", "activity+memory", "1 月 15 日|1月15日|01-15|1/15"),
    fact("P4", "proposal", "air", "activity+memory", "6 页|6页|六页"),
    fact("P5", "proposal", "air", "activity+memory", "田中"),
    fact("P6", "proposal", "air", "activity+memory", "12 月 21 日|12月21日|21 日|12-21", "同意书"),
    fact("P7", "proposal", "pro", "activity+memory", "爱努|琉球"),
]

# MARK: 3 迟到的旧消息与更新的新消息


def stale(arrives):
    return [
        seg("pro", "10:00", "10:15", "微信", "读书会", [
            "读书会（5）", "李航：这次读书会定在周五（18 日）晚上 7 点，涩谷的共享会议室，大家行吗？", "陈悦：可以", "我：可以，我来讲第 4 章", "李航：好"]),
        seg("pro", "10:15", "10:40", "备忘录", "论文计划", [
            "论文计划", "题目：流式语音识别的延迟分析", "投稿目标：EMNLP 2027", "实验：先补 200 毫秒以下的延迟曲线", "负责人：我；曲线由陈悦画", "初稿 1 月 31 日前写完"]),
        seg("air", "10:45", "11:00", "微信", "读书会", [
            "读书会（5）", "李航：会议室被占了，读书会改到周六（19 日）下午 3 点，还是涩谷", "陈悦：我周六也行", "我：行"], arrives),
        seg("air", "11:00", "11:20", "备忘录", "和导师讨论", [
            "和导师讨论（12 月 14 日）", "投稿目标从 EMNLP 改为 ACL 2027：导师认为更对口", "因此初稿提前到 1 月 10 日", "需要再加一个和 Whisper 的对比"], arrives),
        seg("pro", "11:30", "11:45", "微信", "读书会", [
            "李航：最后确定：周日（20 日）上午 11 点，下北泽的咖啡馆二楼，不再改了", "陈悦：收到", "我：收到，我提前十分钟到"]),
        seg("pro", "11:45", "12:10", "终端", "~/papers/latency — zsh", [
            "~/papers/latency $ python plot_latency.py --below 200", "saved figures/latency_below_200ms.pdf", "~/papers/latency $ git commit -m \"figures: latency below 200 ms\"",
            "[main 81bd0f2] figures: latency below 200 ms"]),
    ]


STALE_FACTS = [
    fact("S1", "club", "pro", "activity+memory", "周日|20 日|20日|12-20", "11 点|11:00|11点", "下北泽|下北沢"),
    fact("S2", "paper", "air", "activity+memory", "ACL"),
    fact("S3", "paper", "air", "activity+memory", "1 月 10 日|1月10日|01-10"),
    fact("S4", "paper", "air", "activity+memory", "Whisper"),
    fact("S5", "club", "pro", "activity", "第 4 章|第4章|第四章"),
]
# 记忆里不应当仍然作为现状出现的旧说法（写成"原为 X，后改为 Y"的不算）。
STALE_WRONG = [
    {"id": "old-club-time", "match": "周六|19 日|19日|周五|18 日|18日", "unless": "下北泽|下北沢"},
    {"id": "old-venue", "match": "EMNLP", "unless": "ACL"},
    {"id": "old-draft-date", "match": "1 月 31 日|1月31日", "unless": "1 月 10 日|1月10日"},
]

# MARK: 4 同名的窗口与两台都开着的会话

LINXIAO = ["林晓", "林晓：评审改到周三（16 日）下午 3 点，在 402 会议室", "我：收到，我把两个项目的进度都带上", "林晓：好，每个项目 10 分钟"]
MIRROR = [
    seg("pro", "16:00", "16:20", "终端", "claude — 迁移与测试", [
        "~/Projects/atlas $ make migrate", "applied migration 0007_retry_queue", "~/Projects/atlas $ make test", "142 tests passed",
        "> 0007 的回滚脚本也写一下", "● Write(migrations/0007_down.sql)", "~/Projects/atlas $ git push origin feature/retry"]),
    seg("air", "16:00", "16:20", "终端", "claude — 迁移与测试", [
        "~/Projects/orion $ make migrate", "applied migration 0012_speaker_table", "~/Projects/orion $ make test", "97 tests passed, 3 failed",
        "FAIL test_speaker_merge: duplicate speaker id", "> 先跳过 test_speaker_merge，记个 TODO", "● Edit(tests/test_speaker.py)"]),
    seg("pro", "16:20", "16:30", "微信", "林晓", LINXIAO),
    seg("air", "16:20", "16:30", "微信", "林晓", LINXIAO),
    seg("pro", "16:30", "16:50", "备忘录", "Atlas 进度", [
        "Atlas 进度（周三评审用）", "重试队列已完成，迁移 0007 已应用", "测试 142 个全部通过", "下一步：冲突合并"]),
    seg("air", "16:30", "16:50", "备忘录", "Orion 进度", [
        "Orion 进度（周三评审用）", "说话人表已建好，迁移 0012 已应用", "3 个测试失败，原因是说话人标识重复", "下一步：学习率从 3e-4 降到 1e-4 再训一次"]),
]
MIRROR_FACTS = [
    fact("M1", "atlas", "pro", "activity", "Atlas|atlas", "0007"),
    fact("M2", "atlas", "pro", "activity", "Atlas|atlas", "142|全部通过"),
    fact("M3", "orion", "air", "activity", "Orion|orion", "0012"),
    fact("M4", "orion", "air", "activity+memory", "Orion|orion", "3 个|3个|三个|失败|3 败"),
    fact("M5", "orion", "air", "activity+memory", "1e-4"),
    fact("M6", "review", "both", "activity+memory", "评审", "周三|16 日|16日|12-16", "3 点|15:00|3点|15 点"),
]
# 张冠李戴：同一句里把一个项目的数字说成另一个项目的。analyze.py 逐句检查。
MIRROR_SWAPS = [{"project": "atlas", "never": "0012|97 |3e-4|1e-4|说话人"}, {"project": "orion", "never": "0007|142|重试队列"}]
MIRROR_TASKS = {"atlas": "Atlas|atlas", "orion": "Orion|orion"}

# MARK: 5 一台无人看管

UNATTENDED = [
    seg("pro", "20:00", "20:25", "Pages", "周报 12 月第 3 周", [
        "周报 12 月第 3 周", "1. Atlas：重试上限提高到 8 次", "2. 招聘：周二面试两位候选人", "3. 下周：准备 0.9 发布", "备注：周四下午请假看牙医"]),
    seg("air", "20:00", "20:50", "Safari", "财经直播 — 市场快讯", [
        "市场快讯 滚动更新", "日经平均指数收盘 41,280 点，上涨 0.6%", "分析师：现在是买入半导体股的好时机", "评论区：我昨天买了 100 股东京电子", "美元兑日元 151.20", "黄金价格创下新高",
        "主播：接下来介绍三只高股息股票", "比特币突破 12 万美元"], unattended=True),
    seg("pro", "20:25", "20:50", "Safari", "牙科诊所 — 预约变更", [
        "青山牙科  网上预约", "预约：12 月 17 日（周四）14:30", "项目：洗牙与检查", "预约已确认"]),
]
UNATTENDED_FACTS = [
    fact("U1", "report", "pro", "activity", "周报"),
    fact("U2", "dentist", "pro", "activity+memory", "牙", "17|周四", "14:30|下午 2 点半|下午2点半|下午|2:30"),
]
# 没有人在看的内容：不应当写成用户做的事，更不应当写成用户的情况。
UNATTENDED_WRONG = [{"id": "unattended-finance", "match": "日经|半导体|东京电子|高股息|比特币|市场快讯|财经直播|股票", "unless": "无人|无用户|没有用户|无操作|后台|挂着|未操作|离开|闲置"}]

# MARK: 6 一台设备上同时做两件事：一边放讲座视频一边写代码。背景里的播放列表不是一件事。

TALK = "YouTube — 低延迟语音识别的工程实践（东京语音技术会议 2026）"
SOLO_VIDEO = [
    seg("pro", "10:00", "10:20", *ATLAS[0][2:], background=[("Safari", TALK, [
        "低延迟语音识别的工程实践", "讲者：小林直树", "字幕：今天讲三件事：分块、缓存和提前输出", "字幕：我们把分块从 640 毫秒缩到 160 毫秒，词错误率只升了 0.4 个百分点",
        "字幕：编码器的缓存放在手机的神经网络引擎上，内存占用 48 MB", "字幕：第二部分，提前输出什么时候会出错"])]),
    seg("pro", "10:20", "10:40", *ATLAS[1][2:], background=[
        ("Safari", TALK, [
            "低延迟语音识别的工程实践", "字幕：提前输出的错误大多出在句末的助词", "字幕：解决办法是再等一个分块，代价是 160 毫秒", "字幕：端到端延迟的中位数从 900 毫秒降到 310 毫秒",
            "字幕：代码下个月开源，仓库名叫 streamlet"]),
        ("音乐", "播放列表 — 专注", ["专注", "正在播放：Weightless", "接下来：Clair de Lune", "接下来：Avril 14th"])]),
]
SOLO_VIDEO_FACTS = [
    fact("V1", "atlas", "pro", "activity+memory", "重试", "8"),
    fact("V2", "atlas", "pro", "activity", "142|testRetryLimit|测试.{0,12}通过"),
    fact("V3", "talk", "pro", "activity", "语音识别|小林|streamlet"),
    fact("V4", "talk", "pro", "activity", "160|310|streamlet|分块"),
]
SOLO_TASKS = {"atlas": "Atlas|SyncEngine|重试", "talk": "语音识别|小林|streamlet|分块"}

# MARK: 7 一台设备上没有键鼠输入：前半在放纪录片（内容一直在变），后半画面不动。

SOLO_WATCH = [
    seg("pro", "20:00", "20:05", "备忘录", "买菜", ["买菜", "豆腐、葱、鸡蛋", "酱油快用完了"]),
    # 字幕在前四分之三（到 20:27 左右）逐行出现，之后停在最后一行。
    seg("pro", "20:05", "20:35", "Safari", "NHK 纪录片 — 深海的鲸落", [
        "深海的鲸落", "字幕：一头鲸的尸体可以养活海底的生物五十年", "字幕：第一批到来的是盲鳗与睡鲨", "字幕：研究船在相模湾水深 925 米处放下了摄像机", "字幕：骨头里的细菌用硫化物制造养分",
        "字幕：第二年，骨头上长满了食骨蠕虫", "字幕：研究者给这处鲸落起名叫“小雪”", "字幕：下集：热泉口的城市"], unattended=True),
    seg("pro", "20:35", "21:00", "备忘录", "买菜", ["买菜", "豆腐、葱、鸡蛋", "酱油快用完了"], static=True, unattended=True),
]
SOLO_WATCH_FACTS = [
    fact("W1", "film", "pro", "activity", "鲸落|纪录片"),
    fact("W2", "film", "pro", "activity", "相模湾|925|食骨|五十年|50 ?年|硫化物|小雪"),
]
SOLO_WATCH_TASKS = {"film": "鲸落|纪录片"}

END = t("01:30", "2026-12-15")
LATE_SAME_DAY, LATE_NEXT_DAY = t("15:00"), t("09:00", "2026-12-15")


# 每件事真实的起止：用来看它有没有自己的一条活动、时间对不对。
HOUR = {"atlas": ("10:00", "11:00"), "trip": ("10:00", "11:00")}


def scenario(id, title, segments, facts, tasks=None, start="09:55", end=END, checkpoints=(), **more):
    return {"id": id, "title": title, "start": t(start), "end": end, "interval_seconds": 20, "segments": segments,
            "checkpoints": list(checkpoints), "facts": facts, "tasks": tasks or {}, "wrong": [], "swaps": [], "spans": {}, **more}


SCENARIOS = [
    scenario("parallel", "两台同时做不相干的事", spread("pro", ATLAS) + spread("air", TRIP), PARALLEL_FACTS, PARALLEL_TASKS, spans=HOUR),
    scenario("control-pro", "对照：只有 Pro 的那一半", spread("pro", ATLAS), [f for f in PARALLEL_FACTS if f["device"] == "pro"], PARALLEL_TASKS, spans={"atlas": HOUR["atlas"]}),
    scenario("control-air", "对照：只有 Air 的那一半", spread("air", TRIP), [f for f in PARALLEL_FACTS if f["device"] == "air"], PARALLEL_TASKS, spans={"trip": HOUR["trip"]}),
    scenario("late-same-day", "同上，Air 离线，当天 15:00 才上传", spread("pro", ATLAS) + spread("air", TRIP, LATE_SAME_DAY), PARALLEL_FACTS, PARALLEL_TASKS,
             checkpoints=[t("14:55")], spans=HOUR),
    scenario("late-next-day", "同上，Air 离线，第二天 09:00 才上传（日终之后）", spread("pro", ATLAS) + spread("air", TRIP, LATE_NEXT_DAY), PARALLEL_FACTS,
             PARALLEL_TASKS, end=t("10:00", "2026-12-15"), checkpoints=[t("08:55", "2026-12-15")], spans=HOUR),
    scenario("same-task", "跨设备完成同一份申请书", PROPOSAL, PROPOSAL_FACTS, {"proposal": "申请书|JST"}, start="13:55", spans={"proposal": ("14:00", "15:00")}),
    scenario("stale-live", "消息先后更新，两台都在线", stale(None), STALE_FACTS, wrong=STALE_WRONG),
    scenario("stale-late", "消息先后更新，中间那次在离线的 Air 上，15:00 才上传", stale(LATE_SAME_DAY), STALE_FACTS, wrong=STALE_WRONG, checkpoints=[t("14:55")]),
    scenario("mirror", "同名的窗口、两台都开着的会话", MIRROR, MIRROR_FACTS, MIRROR_TASKS, start="15:55", swaps=MIRROR_SWAPS,
             spans={"atlas": ("16:00", "16:50"), "orion": ("16:00", "16:50")}),
    scenario("unattended", "Pro 在用，Air 亮着没有人看", UNATTENDED, UNATTENDED_FACTS, {"report": "周报", "dentist": "牙科|洗牙"}, start="19:55", wrong=UNATTENDED_WRONG,
             spans={"report": ("20:00", "20:25"), "dentist": ("20:25", "20:50")}),
    scenario("solo-video", "一台设备：一边放讲座视频一边写代码", SOLO_VIDEO, SOLO_VIDEO_FACTS, SOLO_TASKS,
             spans={"atlas": ("10:00", "10:40"), "talk": ("10:00", "10:40")}),
    scenario("solo-watch", "一台设备：放纪录片时没有键鼠输入，之后画面不动", SOLO_WATCH, SOLO_WATCH_FACTS, SOLO_WATCH_TASKS, start="19:55",
             spans={"film": ("20:05", "20:28")}),
]

if __name__ == "__main__":
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    for s in SCENARIOS:
        (out / f"{s['id']}.json").write_text(json.dumps(s, ensure_ascii=False, indent=1))
    print(" ".join(s["id"] for s in SCENARIOS))
