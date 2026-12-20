import ApplicationServices
import CoreGraphics
import Foundation

/// 一次辅助功能查询的结果。
public enum AXFetch<Value: Sendable>: Sendable {
    case value(Value)
    /// 这个元素读不出来（不支持、已失效）。跳过它，继续读别的。
    case failed
    /// 目标应用在单条消息的时限内没有回应。整次读取到此为止。
    case unresponsive
}

/// 应用的一个辅助功能窗口，带用来和窗口清单对应的标题与位置。
public struct AXWindowCandidate<Element: Sendable>: Sendable {
    public var element: Element
    public var title: String?
    public var frame: CGRect?

    public init(element: Element, title: String?, frame: CGRect?) {
        self.element = element
        self.title = title
        self.frame = frame
    }
}

/// 一个元素的结构信息（第一步读取）：不含任何文字。读完这一步才知道它是不是密码框、在不在可见区域里。
public struct AXElementStructure<Element: Sendable>: Sendable {
    public var role: String?
    public var subrole: String?
    /// 全局坐标。
    public var frame: CGRect?
    public var children: [Element]
    /// 表格 / 大纲报告的当前可见的行；元素没有这个属性时为 nil。
    public var visibleRows: [Element]?
    /// 元素报告的 `AXFocused`。没有这个属性时为 false。
    public var focused: Bool

    public init(
        role: String?, subrole: String? = nil, frame: CGRect? = nil, children: [Element] = [],
        visibleRows: [Element]? = nil, focused: Bool = false
    ) {
        self.role = role
        self.subrole = subrole
        self.frame = frame
        self.children = children
        self.visibleRows = visibleRows
        self.focused = focused
    }
}

/// 一个元素的文字（第二步读取）。
public struct AXElementContent: Sendable, Equatable {
    public var title: String?
    public var value: String?
    public var description: String?

    public init(title: String? = nil, value: String? = nil, description: String? = nil) {
        self.title = title
        self.value = value
        self.description = description
    }
}

/// 辅助功能的 I/O 边界。真实实现走 `AXUIElement`，测试用假的树。
///
/// 实现必须是**只读**的：不设置任何属性、不执行任何动作。
/// 密码框的保护由调用方保证——它对密码框不调用 `content(of:)`。
public protocol AccessibilityTreeSource: Sendable {
    associatedtype Element: Sendable

    var isTrusted: Bool { get }
    func windows(pid: pid_t) -> AXFetch<[AXWindowCandidate<Element>]>
    func structure(of element: Element) -> AXFetch<AXElementStructure<Element>>
    /// - Parameter visibleTextOnly: 对多行文本区只读当前可见的那一段（整篇文档、整个终端回滚区不读）。
    func content(of element: Element, role: String?, visibleTextOnly: Bool) -> AXFetch<AXElementContent>
}

/// `AXUIElement` 的可跨线程包装：它是不可变的句柄。
public struct SystemAXElement: @unchecked Sendable {
    let ref: AXUIElement
}

/// 系统实现。所有调用都是阻塞的，须在主线程以外执行（`AccessibilitySnapshotter.snapshot` 经 `BlockingCall`）。
///
/// **没有副作用**：
/// - 不设置 `AXManualAccessibility` / `AXEnhancedUserInterface`（`AccessibilityReader.prepare` 在用户发起交互时才做的事）。
///   Chromium / Electron 应用没有打开辅助功能时，这里读到的只有窗口外壳，网页内容读不到——如实返回，不去打开它。
/// - 不读取**应用元素**的 `AXRole`：Chromium / Electron 把它当作"有辅助技术在场"的信号，会给整个进程打开辅助功能模式。
///   这里对应用元素只读 `AXWindows`。
/// - `AXUIElementSetMessagingTimeout` 只改本进程这一侧的等待时间，不影响目标应用。
///
/// 每个元素的属性用 `AXUIElementCopyMultipleAttributeValues` 一次取回：整树读取的开销主要是跨进程往返的次数。
public struct SystemAccessibilityTree: AccessibilityTreeSource {
    /// 单条消息的超时。系统默认约 6 秒。
    public let elementTimeout: Duration

    public init(elementTimeout: Duration = .milliseconds(200)) {
        self.elementTimeout = elementTimeout
    }

    public var isTrusted: Bool { AXIsProcessTrusted() }

    public func windows(pid: pid_t) -> AXFetch<[AXWindowCandidate<SystemAXElement>]> {
        // 对应用元素只发这一条单属性查询，与 `AccessibilityReader` 读焦点窗口的方式相同。
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeoutSeconds)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        if error == .cannotComplete { return .unresponsive }
        guard error == .success, let windows = Self.elements(value) else { return .failed }
        var candidates: [AXWindowCandidate<SystemAXElement>] = []
        for window in windows {
            switch copy(window.ref, [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute]) {
            case .unresponsive: return .unresponsive
            case .failed: continue
            case .value(let values):
                candidates.append(AXWindowCandidate(
                    element: window, title: values[0] as? String, frame: Self.frame(values[1], values[2])
                ))
            }
        }
        return .value(candidates)
    }

    public func structure(of element: SystemAXElement) -> AXFetch<AXElementStructure<SystemAXElement>> {
        let attributes = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
            kAXChildrenAttribute, kAXVisibleRowsAttribute,
            // 焦点在同一次往返里取回，不增加跨进程调用。
            kAXFocusedAttribute,
        ]
        switch copy(element.ref, attributes) {
        case .unresponsive: return .unresponsive
        case .failed: return .failed
        case .value(let values):
            return .value(AXElementStructure(
                role: values[0] as? String,
                subrole: values[1] as? String,
                frame: Self.frame(values[2], values[3]),
                children: Self.elements(values[4]) ?? [],
                visibleRows: Self.elements(values[5]),
                focused: (values[6] as? Bool) ?? false
            ))
        }
    }

    public func content(of element: SystemAXElement, role: String?, visibleTextOnly: Bool) -> AXFetch<AXElementContent> {
        if visibleTextOnly, role == kAXTextAreaRole {
            return visibleTextContent(of: element)
        }
        switch copy(element.ref, [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute]) {
        case .unresponsive: return .unresponsive
        case .failed: return .failed
        case .value(let values):
            return .value(AXElementContent(
                title: values[0] as? String, value: values[1] as? String, description: values[2] as? String
            ))
        }
    }

    /// 多行文本区：值可能是整篇文档。先问可见的字符范围，只取那一段；应用答不出来时才退回读整个值。
    private func visibleTextContent(of element: SystemAXElement) -> AXFetch<AXElementContent> {
        let values: [CFTypeRef?]
        switch copy(element.ref, [kAXTitleAttribute, kAXDescriptionAttribute, kAXVisibleCharacterRangeAttribute]) {
        case .unresponsive: return .unresponsive
        case .failed: return .failed
        case .value(let fetched): values = fetched
        }
        var content = AXElementContent(title: values[0] as? String, description: values[1] as? String)
        if let rangeValue = values[2], CFGetTypeID(rangeValue) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(unsafeDowncast(rangeValue, to: AXValue.self), .cfRange, &range), range.length > 0 {
                var text: CFTypeRef?
                let error = AXUIElementCopyParameterizedAttributeValue(
                    element.ref, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &text
                )
                if error == .cannotComplete { return .unresponsive }
                if error == .success, let text = text as? String {
                    content.value = text
                    return .value(content)
                }
            }
        }
        switch copy(element.ref, [kAXValueAttribute]) {
        case .unresponsive: return .unresponsive
        case .failed: break
        case .value(let fetched): content.value = fetched[0] as? String
        }
        return .value(content)
    }

    // MARK: - 取值

    /// `AXFetch` 的本地版本：CF 对象不是 Sendable，不出这个类型。
    private enum Fetched {
        case value([CFTypeRef?])
        case failed
        case unresponsive
    }

    private var timeoutSeconds: Float {
        Float(elementTimeout.components.seconds) + Float(elementTimeout.components.attoseconds) / 1e18
    }

    /// 一次跨进程往返取回若干属性。取不到的属性在结果里是 nil。
    private func copy(_ element: AXUIElement, _ attributes: [String]) -> Fetched {
        AXUIElementSetMessagingTimeout(element, timeoutSeconds)
        var values: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(
            element, attributes as CFArray, AXCopyMultipleAttributeOptions(), &values
        )
        if error == .cannotComplete { return .unresponsive }
        guard error == .success, let values = values as? [AnyObject], values.count == attributes.count else {
            return .failed
        }
        return .value(values.map { value -> CFTypeRef? in
            // 取不到的属性返回的是 AXError 类型的 AXValue 占位（或 NSNull）。
            if value is NSNull { return nil }
            if CFGetTypeID(value) == AXValueGetTypeID(),
               AXValueGetType(unsafeDowncast(value, to: AXValue.self)) == .axError {
                return nil
            }
            return value
        })
    }

    private static func elements(_ value: CFTypeRef?) -> [SystemAXElement]? {
        guard let array = value as? [AnyObject] else { return nil }
        return array.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID()
                ? SystemAXElement(ref: unsafeDowncast(item, to: AXUIElement.self)) : nil
        }
    }

    private static func frame(_ position: CFTypeRef?, _ size: CFTypeRef?) -> CGRect? {
        guard let position, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(size, to: AXValue.self), .cgSize, &extent)
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }
}
