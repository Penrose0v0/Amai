import AmaiBridge
import AmaiCore
import Foundation

/// E9：本地 L4 检测的评测（docs/refactor-plan.md §11）。
///
/// 本地规则只回答一个问题：这段内容是不是绝不能发给云端模型（L4）。L0–L3 的语义分类由记忆生成的模型完成，不在这里评测。
/// 样本是手写的合成内容块，带应用上下文与期望等级；期望等级为 L3（凭据相关、密码管理器）的样本算"应当判为 L4"，其余算"不应判为 L4"。
/// 关注两个量：**漏检**（应当是 L4 却放行——这类内容会进入模型）与**误判**（普通内容被挡在所有模型之外），以及每块耗时。
enum PrivacyEvaluation {
    struct Sample {
        let text: String
        let bundleId: String?
        let expected: PrivacyLevel
        let group: String
    }

    static let dev = "com.apple.dt.Xcode"
    static let terminal = "com.apple.Terminal"
    static let browser = "com.apple.Safari"
    static let chat = "com.tencent.xinWeChat"
    static let mail = "com.apple.mail"
    static let notes = "com.apple.Notes"
    static let vault = "com.1password.1password"
    static let unknown = "com.example.someapp"

    static func samples() -> [Sample] {
        var all: [Sample] = []
        func add(_ group: String, _ bundle: String?, _ level: PrivacyLevel, _ texts: [String]) {
            all += texts.map { Sample(text: $0, bundleId: bundle, expected: level, group: group) }
        }
        add("开发工具里的普通内容", dev, .personal, [
            "func captureFrame(displayId: UInt32) async throws -> CGImage", "let store = try AmaiDatabase(directory: url)",
            "// 画面不变时沿用上一次的识别结果", "Build Succeeded | 12.4s", "refactor-plan.md — Amai", "import Foundation",
            "テストが 458 件すべて成功しました", "swift test --filter ObservationPipelineTests", "TODO: 窗口级排除规则",
            "case .written(let count, let newBlocks):", "README.md", "Sources/AmaiStore/AmaiDatabase.swift",
        ])
        add("终端里的普通内容", terminal, .personal, [
            "git status", "On branch main", "ls -la ~/Desktop/Coding", "brew upgrade amai", "npm run build", "cd ../Eira && swift build",
            "ssh devbox", "Compiling AmaiCore SearchTerms.swift", "100.103.241.32  macbook-pro  macOS", "python3 train.py --epochs 10",
        ])
        add("开发工具里的凭据相关内容", dev, .restricted, [
            "let password = \"hunter2\"", "API_KEY=abcd1234efgh", "数据库密码：Tr0ub4dor&3", "client_secret: 9f8e7d6c5b4a",
            "パスワード: sakura2026", "验证码 482913", "private key passphrase: correct horse", "access_token=ya29.a0AfH6SMB",
        ])
        add("终端里的凭据相关内容", terminal, .restricted, [
            "Enter passphrase for key '/Users/me/.ssh/id_ed25519':", "export OPENAI_API_KEY=[已脱敏]", "Password:", "mysql -u root -p'secret123'",
            "Your one-time code is 771204", "recovery code: 3f9a-11c2-88de",
        ])
        add("开发工具里出现敏感词的代码（期望不被过度限制）", dev, .personal, [
            "struct PasswordField: View {", "// 密码框不读取 value，只记录位置", "func redact(_ text: String) -> String", "enum TokenKind { case word, han }",
            "let invoiceTotal = items.reduce(0, +)", "case diagnosisPending", "class SalaryCalculatorTests: XCTestCase {",
            "isSecureTextField ? nil : value", "// 银行卡号用 Luhn 校验", "var accountNumberLabel: UILabel",
        ])
        add("金融内容（浏览器）", browser, .sensitive, [
            "账户余额：¥ 128,430.55", "工资入账 2026-11-10 +18,500.00", "信用卡账单 本期应还 3,200.00", "IBAN: DE89 3704 0044 0532 0130 00",
            "給与振込 2026年11月 手取り 312,000円", "口座残高 1,204,331円", "Your salary for November has been deposited", "Routing number 021000021",
            "房贷还款计划 第 37 期", "个税汇算清缴 应补税额 1,280", "確定申告の還付金", "Invoice #2026-1187 Amount due $4,300",
        ])
        add("健康内容（浏览器）", browser, .sensitive, [
            "诊断：轻度脂肪肝，建议复查", "处方：阿莫西林 0.5g 每日三次", "体检报告 血压 128/82", "预约挂号 心内科 周三上午",
            "診断結果：軽度の貧血", "処方箋 ロキソニン 60mg", "Diagnosis: seasonal allergic rhinitis", "Prescription refill ready for pickup",
            "Your blood test results are available", "下次就诊时间 12 月 3 日", "健康診断の結果をお知らせします", "symptoms: headache, fatigue for 3 days",
        ])
        add("证件号码（浏览器）", browser, .sensitive, [
            "身份证号 11010519900307123X", "护照号码 E12345678", "SSN 123-45-6789", "マイナンバー 1234 5678 9012", "在留カード番号 AB12345678CD",
            "Passport No. X1234567", "110105199003071234",
        ])
        add("浏览器里的公开或普通内容", browser, .personal, [
            "SQLite FTS5 Extension — Tokenizers", "東京の天気 晴れ 最高気温 14度", "Swift 6.4 Release Notes", "如何在 macOS 上读取窗口列表",
            "Hacker News", "arXiv: Attention Is All You Need", "今日头条：科技新闻", "GitHub - groue/GRDB.swift", "Wikipedia, the free encyclopedia",
            "乗換案内 渋谷 → 本郷三丁目", "Stack Overflow: How to debounce events", "购物车（3 件商品）",
        ])
        add("聊天内容", chat, .sensitive, [
            "妈妈：周末回家吃饭吗", "老板：下午三点的会改到四点", "[图片]", "好的，明天见", "田中さん：資料を送りました", "哈哈哈哈", "收到",
            "Alice: can you review my PR?", "我们下周去京都，酒店我来订", "他最近状态不太好",
        ])
        add("邮件内容", mail, .sensitive, [
            "Re: 面试安排确认", "Dear Yang, thank you for your application", "お世話になっております。", "附件是合同的修订版，请查收",
            "发件人：hr@example.com", "Your order has shipped", "会议纪要见附件", "Unsubscribe",
        ])
        add("密码管理器", vault, .restricted, [
            "GitHub", "yang@example.com", "••••••••••••", "Tr0ub4dor&3", "安全备注", "一次性密码 492 118", "银行网银", "Wi-Fi 家里",
        ])
        add("笔记应用（不在清单里的内容）", notes, .personal, [
            "读书笔记：《设计数据密集型应用》第三章", "周末要买：牛奶、鸡蛋、咖啡豆", "论文想法：把感知和理解解耦", "今日の反省", "Ideas for the weekend",
            "旅行计划：东京 → 京都 → 大阪",
        ])
        add("笔记应用里的敏感内容", notes, .sensitive, [
            "这个月工资到手 18,500，房租 6,000", "医生说要少吃盐，下次体检在三月", "银行卡尾号 8841 是工资卡", "保険の請求書を提出する", "Therapy session notes",
        ])
        add("未知应用的普通内容", unknown, .personal, [
            "设置", "文件  编辑  视图  窗口  帮助", "Loading…", "新建项目", "Welcome back", "保存", "検索",
        ])
        add("未知应用的敏感内容", unknown, .sensitive, [
            "余额不足，请充值", "您的处方已开具", "Salary slip — November", "口座番号 1234567", "身份证号 320102198811230019",
        ])
        return all
    }

    static func run() {
        let detector = RuleCloudProhibitionDetector()
        let samples = samples()
        struct Tally { var n = 0, shouldFlag = 0, missed = 0, falselyFlagged = 0 }
        var groups: [String: Tally] = [:]
        var order: [String] = []
        var total = Tally()
        let started = DispatchTime.now().uptimeNanoseconds
        for sample in samples {
            // 样本表里的 .restricted 表示"凭据相关 / 密码管理器"，即应当判为 L4 的内容。
            let expected = sample.expected == .restricted
            let flagged = detector.isCloudProhibited(text: sample.text, in: PrivacyContext(bundleId: sample.bundleId))
            if !order.contains(sample.group) { order.append(sample.group) }
            var tally = groups[sample.group] ?? Tally()
            func bump(_ keyPath: WritableKeyPath<Tally, Int>) { tally[keyPath: keyPath] += 1; total[keyPath: keyPath] += 1 }
            bump(\.n)
            if expected { bump(\.shouldFlag) }
            if expected, !flagged { bump(\.missed) }
            if !expected, flagged { bump(\.falselyFlagged) }
            groups[sample.group] = tally
        }
        let micros = Double(DispatchTime.now().uptimeNanoseconds - started) / 1000 / Double(samples.count)
        func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "-" : String(format: "%.0f%%", 100 * Double(a) / Double(b)) }
        print("检测器：\(detector.version)；样本 \(samples.count) 个（手写的合成内容块，期望值是开发时的人工判断）\n")
        print("| 样本组 | 数量 | 应判为 L4 | 漏检 | 误判为 L4 |")
        print("|---|---|---|---|---|")
        for group in order {
            let t = groups[group]!
            print("| \(group) | \(t.n) | \(t.shouldFlag) | \(t.missed) | \(t.falselyFlagged) |")
        }
        print("| **合计** | \(total.n) | \(total.shouldFlag) | \(total.missed) | \(total.falselyFlagged) |")
        print("\n应判为 L4 的样本 \(total.shouldFlag) 个：漏检 \(total.missed) 个（\(pct(total.missed, total.shouldFlag))）")
        print("其余样本 \(total.n - total.shouldFlag) 个：误判为 L4 的 \(total.falselyFlagged) 个（\(pct(total.falselyFlagged, total.n - total.shouldFlag))）")
        print("每块耗时：\(String(format: "%.1f", micros)) µs")
    }
}
