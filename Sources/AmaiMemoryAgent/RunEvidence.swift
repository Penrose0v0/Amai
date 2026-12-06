import AmaiStore
import Foundation

/// 模型给出的一条证据引用：`b:123`（内容块）、`o:<标识>`（感知数据）、`a:<UUID>`（活动记录）。
///
/// 解析是严格的：前缀必须是这三个之一，标识必须符合各自的形状。写错的引用直接拒绝，不去猜它想指什么——
/// 猜对了只是省一次重试，猜错了就是一条指向无关内容的证据。只接受几种不改变所指对象的写法差异：
/// 连着方括号抄过来（`[b:123]`）、冒号后带空格（`b: 123`）、全角冒号、前缀大写，以及漏了冒号的 `b123`。
/// 所有读取工具给出的标识都已经是引用时要写的样子（`b:123`、`o:…`、`a:…`）；这几种差异只是抄写时的走样。
public enum EvidenceRef: Sendable, Hashable {
    case block(Int64)
    case observation(String)
    /// 规范化后的 UUID（大写）。
    case activity(String)

    /// 感知数据标识的最大长度，与 `get_observation` 的参数上限一致。
    static let maxObservationIdLength = 64

    public init?(parsing raw: String) {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("["), text.hasSuffix("]"), text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        text = text.replacingOccurrences(of: "：", with: ":")
        if let first = text.first, "BOA".contains(first), text.dropFirst().first == ":" { text = first.lowercased() + text.dropFirst() }
        if text.count > 2, text.dropFirst().first == ":" {
            // 冒号后的空格：`b: 123` → `b:123`。
            text = String(text.prefix(2)) + text.dropFirst(2).trimmingCharacters(in: .whitespaces)
        } else if text.first == "b", text.count > 1, text.dropFirst().unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) {
            // 漏了冒号：`b123`。
            text = "b:" + text.dropFirst()
        }
        guard text.count > 2, text.count <= Self.maxObservationIdLength + 2 else { return nil }
        let body = String(text.dropFirst(2))
        switch text.prefix(2) {
        case "b:":
            // 只接受十进制数字：`Int64("+12")`、全角数字、前导空格都不算。
            guard body.count <= 18, body.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }),
                  let id = Int64(body), id > 0
            else { return nil }
            self = .block(id)
        case "o:":
            guard body.unicodeScalars.allSatisfy(Self.isIdentifierScalar) else { return nil }
            self = .observation(body)
        case "a:":
            guard let uuid = UUID(uuidString: body) else { return nil }
            self = .activity(uuid.uuidString)
        default:
            return nil
        }
    }

    /// 感知数据的标识由 Amai 生成（UUID）；这里只放行字母、数字与 `-`、`_`、`.`，
    /// 路径、引号、空白、控制字符之类的东西到不了存储层的查询。
    private static func isIdentifierScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "-", "_", ".": true
        default: false
        }
    }

    /// 给模型看的写法。
    public var label: String {
        switch self {
        case .block(let id): "b:\(id)"
        case .observation(let id): "o:\(id)"
        case .activity(let id): "a:\(id)"
        }
    }
}

/// 一次运行里"哪个内容块在哪条感知数据里"。
///
/// 内容块的标识是小整数，模型凭印象乱填一个也很可能真的存在；而存储层目前没有"按访问主体读取一个内容块"的接口，
/// 只能通过它所在的感知数据来读。所以引用内容块之前，它必须先出现在这里：
/// - 读取工具把它返回给模型时记下（`get_observation`、`get_perception_overview`）；
/// - 或者模型在同一次写入里把它所在的感知数据（`o:…`）一起给出，由 `MemoryWriter` 带着访问主体去读并记下。
///
/// 这里只保存对应关系，不保存文字与等级：每次写入都带着访问主体重新读取那条感知数据，
/// 所以运行期间内容块被删除、或被调到这个主体读不到的等级，都会在写入时被发现。
public actor RunEvidenceIndex {
    /// 记录的内容块数上限。超过时整体清空：之后引用更早读到的内容块需要重新给出它所在的感知数据。
    static let capacity = 50_000

    private var observationOfBlock: [Int64: String] = [:]

    public init() {}

    /// 记下一条感知数据里对这次运行的访问主体可见的内容块（文字识别与辅助功能的都算）。`detail` 必须是带着这个主体读出来的。
    public func note(_ detail: ObservationDetail) {
        let blocks = detail.blocks + detail.axBlocks
        if observationOfBlock.count + blocks.count > Self.capacity { observationOfBlock.removeAll() }
        for block in blocks { observationOfBlock[block.id] = detail.id }
    }

    /// 记下概览里给出的一个内容块与它所在的感知数据。只是对应关系：写入时仍会带着访问主体重新读那条感知数据核对。
    public func note(block: Int64, in observation: String) {
        if observationOfBlock.count >= Self.capacity { observationOfBlock.removeAll() }
        observationOfBlock[block] = observation
    }

    func observation(containing block: Int64) -> String? {
        observationOfBlock[block]
    }
}
