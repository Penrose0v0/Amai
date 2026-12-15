import Foundation

// protobuf 二进制线格式（https://protobuf.dev/programming-guides/encoding/）的最小实现，只覆盖 `amai.v1` 摄入契约用到的部分：
// varint（int32 / int64 / uint32 / uint64 / bool / enum）、64 位定长（double）、长度前缀（string / bytes / 子消息）。
//
// 为什么手写而不引入 swift-protobuf：阶段 1 只有 Client 一侧的这一族消息要编解码，规则简单、可以用往返测试与 Go 生成代码的
// 交叉解码完整验证；Swift Client 的传输方式（gRPC / Connect）在阶段 6 才决定，到那时再随传输库一起引入生成代码，
// 不为现在多背一个依赖和一套生成步骤。决定与验证方法见 docs/host-client-architecture.md §8.3 的 1.5 记录。
//
// 编码按字段编号从小到大输出，proto3 隐式存在的字段为默认值时不输出（与 Go 的 `proto.Marshal` 相同），
// 所以同一条消息两边编出的字节相同。解码跳过不认识的字段（向前兼容：Host 加了字段，旧 Client 照常解码）。

struct ProtobufWriter {
    enum WireType: UInt64 {
        case varint = 0
        case fixed64 = 1
        case lengthDelimited = 2
        case fixed32 = 5
    }

    private(set) var data = Data()

    mutating func rawVarint(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7F) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }

    mutating func tag(_ field: Int, _ wire: WireType) {
        rawVarint(UInt64(field) << 3 | wire.rawValue)
    }

    // MARK: 隐式存在（默认值不输出）

    mutating func uint64(_ field: Int, _ value: UInt64) {
        guard value != 0 else { return }
        tag(field, .varint)
        rawVarint(value)
    }

    mutating func int64(_ field: Int, _ value: Int64) { uint64(field, UInt64(bitPattern: value)) }

    /// int32 的负数按 64 位符号扩展编码（10 个字节），与各语言的实现相同。
    mutating func int32(_ field: Int, _ value: Int) { uint64(field, UInt64(bitPattern: Int64(Int32(clamping: value)))) }

    mutating func bool(_ field: Int, _ value: Bool) { uint64(field, value ? 1 : 0) }

    mutating func double(_ field: Int, _ value: Double) {
        guard value.bitPattern != 0 else { return }
        optionalDouble(field, value)
    }

    mutating func string(_ field: Int, _ value: String) {
        guard !value.isEmpty else { return }
        bytes(field, Data(value.utf8))
    }

    mutating func bytes(_ field: Int, _ value: Data) {
        guard !value.isEmpty else { return }
        tag(field, .lengthDelimited)
        rawVarint(UInt64(value.count))
        data.append(value)
    }

    // MARK: 显式存在（`optional` 与子消息：设置了就输出，哪怕是默认值）

    mutating func optionalVarint(_ field: Int, _ value: UInt64?) {
        guard let value else { return }
        tag(field, .varint)
        rawVarint(value)
    }

    mutating func optionalInt32(_ field: Int, _ value: Int?) {
        optionalVarint(field, value.map { UInt64(bitPattern: Int64(Int32(clamping: $0))) })
    }

    mutating func optionalDouble(_ field: Int, _ value: Double?) {
        guard let value else { return }
        tag(field, .fixed64)
        withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func optionalString(_ field: Int, _ value: String?) {
        guard let value else { return }
        tag(field, .lengthDelimited)
        let bytes = Data(value.utf8)
        rawVarint(UInt64(bytes.count))
        data.append(bytes)
    }

    mutating func message(_ field: Int, _ build: (inout ProtobufWriter) -> Void) {
        var inner = ProtobufWriter()
        build(&inner)
        tag(field, .lengthDelimited)
        rawVarint(UInt64(inner.data.count))
        data.append(inner.data)
    }
}

/// 解码出错：数据截断、线类型与字段不符、取值越界。只有类别，不含内容。
public enum ProtobufDecodingError: Error, Equatable, Sendable {
    case truncated
    case malformedVarint
    case wrongWireType(field: Int)
    case invalidValue(field: Int)
}

struct ProtobufReader {
    private let bytes: [UInt8]
    private var index = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var isAtEnd: Bool { index >= bytes.count }

    mutating func rawVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard index < bytes.count else { throw ProtobufDecodingError.truncated }
            let byte = bytes[index]
            index += 1
            guard shift < 64 else { throw ProtobufDecodingError.malformedVarint }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    /// 下一个字段的编号与线类型；没有了返回 nil。
    mutating func next() throws -> (field: Int, wire: UInt64)? {
        guard !isAtEnd else { return nil }
        let key = try rawVarint()
        let field = Int(truncatingIfNeeded: key >> 3)
        guard field > 0 else { throw ProtobufDecodingError.invalidValue(field: field) }
        return (field, key & 7)
    }

    mutating func varint(_ field: Int, _ wire: UInt64) throws -> UInt64 {
        guard wire == ProtobufWriter.WireType.varint.rawValue else { throw ProtobufDecodingError.wrongWireType(field: field) }
        return try rawVarint()
    }

    mutating func int32(_ field: Int, _ wire: UInt64) throws -> Int {
        Int(Int32(truncatingIfNeeded: Int64(bitPattern: try varint(field, wire))))
    }

    mutating func uint32(_ field: Int, _ wire: UInt64) throws -> UInt32 {
        UInt32(truncatingIfNeeded: try varint(field, wire))
    }

    mutating func bool(_ field: Int, _ wire: UInt64) throws -> Bool { try varint(field, wire) != 0 }

    mutating func double(_ field: Int, _ wire: UInt64) throws -> Double {
        guard wire == ProtobufWriter.WireType.fixed64.rawValue else { throw ProtobufDecodingError.wrongWireType(field: field) }
        guard index + 8 <= bytes.count else { throw ProtobufDecodingError.truncated }
        var bits: UInt64 = 0
        for offset in 0..<8 { bits |= UInt64(bytes[index + offset]) << (8 * UInt64(offset)) }
        index += 8
        return Double(bitPattern: bits)
    }

    mutating func data(_ field: Int, _ wire: UInt64) throws -> Data {
        guard wire == ProtobufWriter.WireType.lengthDelimited.rawValue else { throw ProtobufDecodingError.wrongWireType(field: field) }
        let length = try rawVarint()
        guard length <= UInt64(bytes.count - index) else { throw ProtobufDecodingError.truncated }
        let end = index + Int(length)
        defer { index = end }
        return Data(bytes[index..<end])
    }

    mutating func string(_ field: Int, _ wire: UInt64) throws -> String {
        guard let text = String(data: try data(field, wire), encoding: .utf8) else { throw ProtobufDecodingError.invalidValue(field: field) }
        return text
    }

    mutating func message<T>(_ field: Int, _ wire: UInt64, _ decode: (inout ProtobufReader) throws -> T) throws -> T {
        var inner = ProtobufReader(try data(field, wire))
        return try decode(&inner)
    }

    /// 跳过一个不认识的字段。
    mutating func skip(_ field: Int, _ wire: UInt64) throws {
        switch wire {
        case 0: _ = try rawVarint()
        case 1:
            guard index + 8 <= bytes.count else { throw ProtobufDecodingError.truncated }
            index += 8
        case 2: _ = try data(field, wire)
        case 5:
            guard index + 4 <= bytes.count else { throw ProtobufDecodingError.truncated }
            index += 4
        default: throw ProtobufDecodingError.wrongWireType(field: field)
        }
    }
}
