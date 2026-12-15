// 存储层与写入一侧类型的空替身，只为让工具定义所在的文件能单独编译（见 build.sh）。
// 建工具目录只是把它们从 GenerationToolEnvironment 传给各组工具的 make，不调用任何方法；
// 处理函数体已经在副本上换成空的，所以这里不需要任何成员。
import Foundation

public struct AmaiDatabase: Sendable { public init() {} }
public struct RunReadLedger: Sendable { public init() {} }
public struct RunEvidenceIndex: Sendable { public init() {} }
public struct MemoryWriter: Sendable { public init() {} }
public struct RunReadClassifier: Sendable { public init() {} }
