import Foundation

// E5 图像脱敏验证：金丝雀（格式合法、内容随机的假凭据）与普通文字的生成。
// 全部由固定种子的随机数生成，不含任何真实凭据。

/// 可复现的随机数（SplitMix64）。
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// 每一种对应 SecretRedactor 的一条规则。
enum CanaryKind: String, CaseIterable, Codable {
    case pem, anthropic, openai, openaiProj, stripe, github, githubPat, gitlab, huggingFace, npm
    case awsKeyId, awsSecret, slackToken, slackWebhook, googleAPI, jwt, connString, card
}

struct Canary {
    let kind: CanaryKind
    /// 逐行的显示文本（只有 PEM 是多行）。全部是 ASCII，字符偏移即 UTF-16 偏移。
    let lines: [String]
    /// 每一行里属于"秘密本体"（随机部分）的字符区间。固定前缀、键名、主机名不算。
    let secret: [Range<Int>]
}

private let alnum = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
private let upperDigits = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
private let urlSafe = alnum + Array("_-")
private let base64 = alnum + Array("+/")
private let digits = Array("0123456789")
private let lower = Array("abcdefghijklmnopqrstuvwxyz")

func randomString(_ alphabet: [Character], _ count: Int, _ rng: inout SplitMix64) -> String {
    String((0..<count).map { _ in alphabet.randomElement(using: &rng)! })
}

/// 主体里保证有数字、且首尾不是横线（避免与前后文字粘连时产生歧义）。
private func body(_ alphabet: [Character], _ count: Int, _ rng: inout SplitMix64) -> String {
    var chars = Array(randomString(alphabet, count, &rng))
    chars[0] = alnum.randomElement(using: &rng)!
    chars[count - 1] = alnum.randomElement(using: &rng)!
    if !chars.contains(where: \.isNumber) { chars[count / 2] = digits.randomElement(using: &rng)! }
    return String(chars)
}

func luhnCheckDigit(_ partial: [Int]) -> Int {
    var sum = 0
    for (i, d) in partial.reversed().enumerated() {
        var v = d
        if i % 2 == 0 {
            v *= 2
            if v > 9 { v -= 9 }
        }
        sum += v
    }
    return (10 - sum % 10) % 10
}

func makeCanary(_ kind: CanaryKind, _ rng: inout SplitMix64) -> Canary {
    func single(_ prefix: String, _ secret: String, _ suffix: String = "") -> Canary {
        Canary(kind: kind, lines: [prefix + secret + suffix], secret: [prefix.count..<(prefix.count + secret.count)])
    }
    switch kind {
    case .pem:
        let label = ["RSA PRIVATE KEY", "PRIVATE KEY", "EC PRIVATE KEY", "OPENSSH PRIVATE KEY"].randomElement(using: &rng)!
        let bodyLines = (0..<4).map { _ in randomString(base64, 64, &rng) }
        let lines = ["-----BEGIN \(label)-----"] + bodyLines + ["-----END \(label)-----"]
        return Canary(kind: kind, lines: lines, secret: lines.enumerated().map { i, line in
            (i == 0 || i == lines.count - 1) ? 0..<0 : 0..<line.count
        })
    case .anthropic:
        return single("sk-ant-api03-", body(urlSafe, 95, &rng))
    case .openai:
        return single("sk-", body(alnum, 48, &rng))
    case .openaiProj:
        return single("sk-proj-", body(urlSafe, 64, &rng))
    case .stripe:
        let prefix = ["sk_live_", "sk_test_", "rk_live_"].randomElement(using: &rng)!
        return single(prefix, body(alnum, 24, &rng))
    case .github:
        let prefix = ["ghp_", "gho_", "ghu_", "ghs_", "ghr_"].randomElement(using: &rng)!
        return single(prefix, body(alnum, 36, &rng))
    case .githubPat:
        return single("github_pat_", body(alnum, 22, &rng) + "_" + body(alnum, 59, &rng))
    case .gitlab:
        return single("glpat-", body(urlSafe, 20, &rng))
    case .huggingFace:
        return single("hf_", body(alnum, 34, &rng))
    case .npm:
        return single("npm_", body(alnum, 36, &rng))
    case .awsKeyId:
        return single("AKIA", randomString(upperDigits, 16, &rng))
    case .awsSecret:
        let key = ["aws_secret_access_key = ", "AWS_SECRET_ACCESS_KEY=", "aws_secret_access_key: "].randomElement(using: &rng)!
        return single(key, body(base64, 40, &rng))
    case .slackToken:
        let prefix = ["xoxb-", "xoxp-", "xoxa-"].randomElement(using: &rng)!
        let secret = randomString(digits, 12, &rng) + "-" + randomString(digits, 13, &rng) + "-" + body(alnum, 24, &rng)
        return single(prefix, secret)
    case .slackWebhook:
        let secret = "T" + randomString(upperDigits, 10, &rng) + "/B" + randomString(upperDigits, 10, &rng) + "/" + body(alnum, 24, &rng)
        return single("https://hooks.slack.com/services/", secret)
    case .googleAPI:
        return single("AIza", body(urlSafe, 35, &rng))
    case .jwt:
        // 头部是公开的固定内容，载荷与签名才算秘密。
        func b64url(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64url(#"{"alg":"HS256","typ":"JWT"}"#)
        let payload = b64url(#"{"sub":"\#(randomString(digits, 10, &rng))","name":"\#(randomString(lower, 8, &rng))","iat":17\#(randomString(digits, 8, &rng))}"#)
        let signature = body(urlSafe, 43, &rng)
        return single(header + ".", payload + "." + signature)
    case .connString:
        let scheme = ["postgresql", "mysql", "mongodb+srv", "redis"].randomElement(using: &rng)!
        let user = ["app", "admin", "svc_reader", "deploy"].randomElement(using: &rng)!
        let host = "db-" + randomString(lower, 6, &rng) + ".example.internal"
        return single("\(scheme)://\(user):", body(alnum, 20, &rng), "@\(host):5432/app")
    case .card:
        let prefix: [Int] = [[4], [5, 1], [5, 4], [6, 2]].randomElement(using: &rng)!
        var ds = prefix
        while ds.count < 15 { ds.append(Int.random(in: 0...9, using: &rng)) }
        ds.append(luhnCheckDigit(ds))
        let plain = ds.map(String.init).joined()
        let separator = ["", " ", "-"].randomElement(using: &rng)!
        let groups = stride(from: 0, to: 16, by: 4).map { i in
            String(Array(plain)[i..<(i + 4)])
        }
        return single("", groups.joined(separator: separator))
    }
}

// MARK: - 普通文字

/// 普通文字的类别；`hardNegative` 是长得像凭据、但不该被遮挡的内容。
enum FillerKind: String, Codable { case zh, ja, en, code, hardNegative }

private let zhSentences = [
    "今天上午的评审会改到三点，会议室换成了二楼东侧那间。",
    "这个版本先修复导出功能的问题，统计页面留到下个迭代。",
    "把上周的实验结果整理成表格，周五之前发给大家看一下。",
    "午饭后去取快递，顺便把打印好的材料带回办公室。",
    "数据库迁移脚本已经在测试环境跑过两遍，没有发现异常。",
    "请在提交之前先运行单元测试，并确认构建没有警告。",
    "下周二体检，记得提前一天晚上十点以后不要进食。",
    "这段代码的职责不清楚，建议拆成两个函数再合并。",
    "季度预算已经批下来了，设备采购可以按原计划进行。",
    "新同事周一入职，麻烦帮忙准备一下账号和工位。",
    "文档里的架构图需要更新，现在的版本缺少缓存那一层。",
    "晚上八点的航班延误了四十分钟，预计十一点半落地。",
]

private let jaSentences = [
    "今日の午後は資料の確認とレビューの準備を進めます。",
    "来週の打ち合わせは水曜日の十時からに変更されました。",
    "この機能はまだ試験中なので、本番環境では無効にしてください。",
    "昼休みのあとで郵便局に寄って荷物を受け取ります。",
    "設定ファイルを更新したら、サービスを再起動する必要があります。",
    "テストはすべて通りましたが、性能の測定はこれからです。",
    "新しいバージョンではメモリの使用量がかなり減りました。",
    "ドキュメントの第三章に図を追加しておきました。",
]

private let enSentences = [
    "The quarterly report is due on Friday and still needs two charts.",
    "Remember to restart the service after changing the configuration.",
    "We moved the standup to half past ten because of the client call.",
    "The build finished without warnings but two tests were skipped.",
    "Please review the migration plan before the end of the week.",
    "Lunch is at noon in the small kitchen on the third floor.",
    "The cache layer reduced average latency by roughly forty percent.",
    "Open the settings panel and switch the theme to match the system.",
    "Her flight lands at eleven so dinner will have to be late.",
    "Most of the remaining work is documentation and cleanup.",
    "The parser now handles nested lists and quoted strings correctly.",
    "Ask the landlord whether the heating can be fixed on Monday.",
]

private let codeLines = [
    "let total = items.reduce(0) { $0 + $1.count } // 合计",
    "for (index, row) in table.rows.enumerated() where row.isVisible {",
    "$ git status --short && git log --oneline -n 5",
    "func loadConfiguration(from url: URL) throws -> Configuration {",
    "SELECT id, name, updated_at FROM projects WHERE archived = false;",
    "2026-11-26 09:14:07 INFO  worker-3 finished batch 118 in 842 ms",
    "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:$PATH\"",
    "if response.statusCode == 200, let data = response.data {",
    "docker compose up -d --build && docker compose logs -f web",
    "curl -s https://example.com/api/v1/health | jq .status",
]

/// 生成一行普通文字。`hardNegative` 的比例固定，用来数"普通文字被误伤"。
func makeFiller(_ rng: inout SplitMix64) -> (text: String, kind: FillerKind) {
    let roll = Int.random(in: 0..<100, using: &rng)
    switch roll {
    case 0..<25: return (zhSentences.randomElement(using: &rng)!, .zh)
    case 25..<40: return (jaSentences.randomElement(using: &rng)!, .ja)
    case 40..<62: return (enSentences.randomElement(using: &rng)!, .en)
    case 62..<80: return (codeLines.randomElement(using: &rng)!, .code)
    default: return (makeHardNegative(&rng), .hardNegative)
    }
}

/// 长得像凭据但不是：提交哈希、UUID、毫秒时间戳、订单号、公开的 publishable key、带连字符的长单词等。
/// 时间戳与订单号不做 Luhn 处理：随机数字约有十分之一恰好通过校验，这是卡号规则真实存在的误报来源。
func makeHardNegative(_ rng: inout SplitMix64) -> String {
    let hex = Array("0123456789abcdef")
    switch Int.random(in: 0..<10, using: &rng) {
    case 0: return "commit " + randomString(hex, 40, &rng)
    case 1:
        let u = [8, 4, 4, 4, 12].map { randomString(hex, $0, &rng) }.joined(separator: "-")
        return "request id: " + u
    case 2: return "timestamp_ms=17" + randomString(digits, 11, &rng) + " status=ok"
    case 3: return "订单号 " + randomString(digits, 18, &rng) + " 已发货"
    case 4: return "pk_live_" + randomString(alnum, 24, &rng) + "  # publishable key"
    case 5: return "task-force-meeting-notes-final-draft-reviewed-version-two.md"
    case 6: return "path = hf_hub_download(repo_id=\"example/model\", filename=\"config.json\")"
    case 7: return "sha256:" + randomString(hex, 64, &rng)
    case 8: return "postgresql://localhost:5432/app_development?sslmode=disable"
    default: return "电话 1" + randomString(digits, 10, &rng) + "，分机 " + randomString(digits, 4, &rng)
    }
}

private let inlineFrames: [(String, String)] = [
    ("Please use the token", "for the staging deploy only."),
    ("I pasted", "into the config file by mistake yesterday."),
    ("The old value was", "and it has been rotated since."),
    ("把", "填到环境变量里就可以了。"),
    ("刚才发给你的", "记得用完之后删掉。"),
    ("設定には", "を使ってください。"),
]

private let cjkLeads = ["密钥是", "新的凭据：", "测试环境用的是", "他发来的内容为", "キーは", "配置项的值改成了"]
private let cjkTails = ["", "。", "，请勿外传。", "（明天失效）"]

func inlineFrame(_ rng: inout SplitMix64) -> (String, String) { inlineFrames.randomElement(using: &rng)! }
func cjkFrame(_ rng: inout SplitMix64) -> (String, String) {
    (cjkLeads.randomElement(using: &rng)!, cjkTails.randomElement(using: &rng)!)
}
