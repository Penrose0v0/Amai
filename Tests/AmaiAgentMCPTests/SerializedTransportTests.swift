import Darwin
import Foundation
import MCP
import System
import Testing
@testable import AmaiAgentMCP

/// 并发发送的两条消息不能交错（2026-11-28 记忆生成卡死的原因）。
///
/// 复现条件与真实情况相同：非阻塞的套接字、很小的发送缓冲区、读得慢的对端；一条大消息写到一半遇到 EAGAIN，
/// 另一条小消息同时发出。合成数据。
@Suite("Serialized MCP transport")
struct SerializedTransportTests {
    /// 读端：慢慢读完全部字节，按换行切成消息。阻塞的 read() 放在自己的线程上，不占 Swift 并发的协作线程池（写端的 send 也要在池里运行）。
    static func readAll(_ fd: Int32, expectedLines: Int) async -> [Data] {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: readBlocking(fd, expectedLines: expectedLines))
            }
        }
    }

    private static func readBlocking(_ fd: Int32, expectedLines: Int) -> [Data] {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.filter({ $0 == 0x0A }).count < expectedLines {
            usleep(2000)  // 读得慢：让写端的缓冲区写满。
            let count = read(fd, &chunk, chunk.count)
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[0..<count])
        }
        return buffer.split(separator: 0x0A).map { Data($0) }
    }

    static func pair() -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        var small: Int32 = 2048
        setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        return (fds[0], fds[1])
    }

    static func message(_ id: Int, size: Int) -> Data {
        let text = String(repeating: "屏幕上的文字", count: size / 18)
        return try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": ["text": text]])
    }

    @Test func concurrentSendsArriveWhole() async throws {
        let (writer, reader) = Self.pair()
        defer { close(writer); close(reader) }
        let transport = SerializedTransport(StdioTransport(
            input: FileDescriptor(rawValue: dup(writer)), output: FileDescriptor(rawValue: writer)
        ))
        try await transport.connect()
        let big = Self.message(1, size: 200_000), small = Self.message(2, size: 60)
        async let received = Self.readAll(reader, expectedLines: 2)
        async let first: Void = transport.send(big)
        try await Task.sleep(for: .milliseconds(5))  // 大消息已经开始写、还没写完。
        async let second: Void = transport.send(small)
        _ = try await (first, second)
        let lines = await received
        #expect(lines.count == 2)
        for line in lines {
            #expect((try? JSONSerialization.jsonObject(with: line)) != nil, "每一行都是完整的 JSON")
        }
        #expect(Set(lines) == [big, small])
    }
}
