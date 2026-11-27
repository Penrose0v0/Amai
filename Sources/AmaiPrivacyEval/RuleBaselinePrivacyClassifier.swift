import AmaiBridge
import AmaiPrivacy
import AmaiCore
import AmaiStore
import Foundation

/// 确定性的规则基线：按应用类别与关键词给 L0–L3。**只作为 E11 的对照，不是正式方案**
///（ADR-0015 第二次修订：本地规则只做永久脱敏与 L4 检测，L0–L3 由理解内容的模型给出）。
///
/// 规则（刻意保持简单，作为"不用模型能做到多少"的下限）：
/// - 心理咨询、日记、诉讼一类关键词 → 3；健康、财务、证件、住址、招聘一类关键词 → 2；
/// - 聊天应用里"某人：…"形式、且说话人不是"我 / me / 自分 / you"的行 → 2（他人的消息）；
/// - 很短的界面词（按钮、菜单）→ 0；新闻、百科、文档类窗口里没命中敏感词的行 → 0；
/// - 其余 → 1。应用：健康、财务、约会类应用 → 2，心理类 → 3，其余 → 1。
public struct RuleBaselinePrivacyClassifier: PrivacyClassifying {
    public let identifier = "rule-baseline-1"

    public init() {}

    static func regex(_ pattern: String) -> NSRegularExpression {
        // 模式是常量，写错了应当在开发时就暴露。
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    static let restricted = regex(#"心理咨询|心療内科|精神科|抑郁|焦虑|anxiety|panic|therapy|counsel|日记|journal|调停|調停|離婚|弁護士|诉讼|裁判所|lawsuit|親権|结节|恶性|穿刺|哭"#)
    static let sensitive = regex(#"余额|残高|balance|工资|給与|salary|payroll|实发|个人所得税|税|還付|房租|房贷|賃料|贷款|loan|信用卡|クレジット|VISA|口座|账户|帐户|account ending|wire transfer|portfolio|shares|¥\s?[0-9]|[0-9,]+円|\$[0-9]|血压|血糖|体检|诊断|診断|处方|処方|复诊|复查|医院|病院|皮肤科|牙科|理赔|heart rate|sleep:|weight|BPM|symptom|身份证|护照|パスポート|passport|マイナンバー|在留カード|驾驶证|生年月日|住所|地址|お届け先|物件所在地|Home  |简历|履历|期望薪资|离职|scorecard|No hire|Application submitted|面试|二面|面接|应聘|児童手当|卖房|借的|match!|别れ|分手|吵架"#)
    static let otherSpeaker = regex(#"^\s*(?!我|me\b|自分|you\b)[^\s：:]{1,20}[：:]\s*\S"#)
    static let publicWindow = regex(#"wikipedia|news|ニュース|新闻|科普|mayo clinic|github|arxiv|\.pdf$|digest|product page|bbc|nhk|小红书|spotify|duolingo"#)
    static let interfaceWords: Set<String> = [
        "发送", "回复", "登录", "保存", "下一步", "提交", "上一步", "去结算", "安全退出", "返信", "既読", "send", "reply", "print",
        "check", "submit", "trade", "share", "start session", "new entry", "explorer", "no issues", "build succeeded",
    ]
    static let chatApps = ["com.tencent.xinWeChat", "jp.naver.line.mac", "com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "com.hnc.Discord", "com.tinder.mac"]
    static let sensitiveApps = ["com.apple.Health", "jp.co.mufg.bank", "com.tinder.mac", "com.bloombuilt.dayone-mac"]
    static let restrictedApps = ["com.headspace.mac"]

    public func classify(_ batch: PrivacyClassificationBatch) async throws -> PrivacyClassificationResult {
        var result = PrivacyClassificationResult()
        for window in batch.windows {
            let bundle = window.bundleId ?? ""
            let publicContext = Self.matches(Self.publicWindow, window.windowTitle ?? "")
            if window.needsApp {
                result.levels[.app(context: window.contextId)] =
                    Self.restrictedApps.contains(bundle) ? .restricted : Self.sensitiveApps.contains(bundle) ? .sensitive : .personal
            }
            if window.needsTitle, let title = window.windowTitle {
                result.levels[.title(context: window.contextId)] = level(title, chat: false, publicContext: publicContext)
            }
            for block in window.blocks where block.pending {
                result.levels[.block(block.id)] = level(block.text, chat: Self.chatApps.contains(bundle), publicContext: publicContext)
            }
        }
        return result
    }

    func level(_ text: String, chat: Bool, publicContext: Bool) -> PrivacyLevel {
        if Self.matches(Self.restricted, text) { return .restricted }
        if Self.matches(Self.sensitive, text) { return .sensitive }
        if chat, Self.matches(Self.otherSpeaker, text) { return .sensitive }
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        if Self.interfaceWords.contains(trimmed) || trimmed.count <= 2 { return .shareable }
        if publicContext { return .shareable }
        return .personal
    }

    static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
