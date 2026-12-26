import AmaiCore
import AmaiHubClient
import AmaiHubIngest
import AmaiProtocol
import AmaiSealing
import Foundation

// amai-node-probe：没有界面、不采集屏幕的 Node 测试实例，用来验证 Node 连接另一台机器上的 Hub
//（docs/host-client-architecture.md 阶段 6；eval/experiments/E23-remote-node）。封装、发件箱、上传器、设备认证与 TLS 都是
// App 用的那份正式代码，只有采集换成合成数据。开发工具：不随 App 打包。
//
//   amai-hub pair --roles sensor --json | amai-node-probe pair --dir D [--address 主机:端口] [--name 名称]
//   amai-node-probe run    --dir D --tag A --base <unix 秒> --through N [--images-every 5] [--interval-ms 20] [--no-wait]
//                          [--call-timeout 30] [--timeout 300]
//   amai-node-probe erase  --dir D --from <unix 秒> --to <unix 秒>
//   amai-node-probe status --dir D
//   amai-node-probe expect --tag A --base <unix 秒> --through N [--images-every 5]
//
// `run` 从上次的进度接着产生到第 N 批，同时上传，发件箱空了才退出；--no-wait 时产生完就退出（留给下次上传）。
// `erase` 删除这台设备自己的一段时间：清发件箱、记下待执行的删除，不连接 Hub；下一次 `run` 在发送记录之前先在 Hub 上删除。
// 角色由签发配对码的一方决定；这里只需要 sensor。

@main
struct NodeProbe {
    static func main() async {
        do {
            var arguments = Array(CommandLine.arguments.dropFirst())
            guard !arguments.isEmpty else { throw ProbeError("usage: amai-node-probe pair | run | erase | status | expect …") }
            let command = arguments.removeFirst()
            let options = try Options(arguments)
            switch command {
            case "pair": try await pair(options)
            case "run": try await run(options)
            case "erase": try erase(options)
            case "status": try emit(status(Outbox(directory: options.instance().outbox), nil))
            case "expect": try expect(options)
            default: throw ProbeError("unknown command \(command)")
            }
        } catch {
            FileHandle.standardError.write(Data("amai-node-probe: \(error)\n".utf8))
            exit(1)
        }
    }

    struct Options {
        private var values: [String: String] = [:]

        init(_ arguments: [String]) throws {
            var i = 0
            while i < arguments.count {
                guard arguments[i].hasPrefix("--") else { throw ProbeError("unexpected argument \(arguments[i])") }
                let name = String(arguments[i].dropFirst(2))
                if name == "no-wait" {
                    values[name] = "1"
                    i += 1
                } else {
                    guard i + 1 < arguments.count else { throw ProbeError("--\(name) needs a value") }
                    values[name] = arguments[i + 1]
                    i += 2
                }
            }
        }

        func string(_ name: String) -> String? { values[name] }
        func number(_ name: String, _ fallback: Double? = nil) throws -> Double {
            if let text = values[name] {
                guard let value = Double(text) else { throw ProbeError("--\(name) is not a number") }
                return value
            }
            guard let fallback else { throw ProbeError("--\(name) is required") }
            return fallback
        }
        func required(_ name: String) throws -> String {
            guard let value = values[name] else { throw ProbeError("--\(name) is required") }
            return value
        }
        func instance() throws -> NodeInstance { try NodeInstance(directory: URL(fileURLWithPath: required("dir"), isDirectory: true)) }
        func capture() throws -> SyntheticCapture {
            SyntheticCapture(tag: try required("tag"), base: try number("base"), imagesEvery: Int(try number("images-every", 5)))
        }
    }

    // MARK: pair

    static func pair(_ options: Options) async throws {
        let instance = try options.instance()
        guard try instance.keyStore.load() == nil else { throw ProbeError("this instance is already paired") }
        guard let invitation = try? JSONDecoder().decode(NodeInstance.Invitation.self, from: FileHandle.standardInput.readDataToEndOfFile()) else {
            throw ProbeError("standard input is not the output of `amai-hub pair --json`")
        }
        guard let address = options.string("address") ?? invitation.addresses.first else {
            throw ProbeError("the hub does not listen for other devices (no address in the pairing information)")
        }
        let connection = NodeInstance.Connection(address: address, fingerprint: invitation.fingerprint)
        let (client, authenticator) = try NodeInstance.client(
            connection, keyStore: instance.keyStore, enrollment: .pairingCode(invitation.pairing_code),
            name: options.string("name") ?? "probe", timeout: options.number("call-timeout", 30)
        )
        // 指纹不符时在这里就失败，配对码还没有发出去。
        var request = Amai_V1_HelloRequest()
        request.protocolVersion = Int32(client.configuration.protocolVersion)
        request.clientName = "amai-node-probe"
        request.platform = "macos"
        let hello: Amai_V1_HelloResponse = try await client.anonymousUnary("amai.v1.SessionService/Hello", request)
        let offset = hello.hostTime.date.timeIntervalSinceNow
        _ = try await authenticator.token(client: client, invalidating: nil)
        try instance.saveConnection(connection)
        try emit([
            "device_id": try await authenticator.deviceId() ?? "", "protocol_version": Int(hello.protocolVersion), "hub_version": hello.hostVersion,
            "clock_offset_seconds": (offset * 1000).rounded() / 1000,
        ])
        await client.close()
    }

    // MARK: run

    static func run(_ options: Options) async throws {
        let instance = try options.instance()
        let capture = try options.capture()
        let through = Int(try options.number("through"))
        let interval = try options.number("interval-ms", 20) / 1000
        let callTimeout = try options.number("call-timeout", 30)
        let deadline = Date().addingTimeInterval(try options.number("timeout", 300))
        let (client, _) = try instance.client(enrollment: .none, timeout: callTimeout)
        var transport = HubIngestTransport(client: client, eraseScope: .thisDevice)
        transport.submitTimeout = callTimeout
        var upload = OutboxUploader.Options()
        // 正式的缺省是 1–300 秒；验证时缩短，不必等很久。
        upload.minBackoff = 0.1
        upload.maxBackoff = 1
        upload.maxRecordsPerRequest = 10
        let pipeline = try HubIngestPipeline(
            directory: instance.outbox, transport: transport, uploadOptions: upload, purgeDevice: { _, _ in }
        )
        await pipeline.start()
        let first = instance.progress + 1
        if first <= through {
            for n in first...through {
                let sealed = pipeline.sealer.sealWithImages(capture.batch(n)).batch
                try instance.recordImages(sealed.surfaces.compactMap {
                    if case .encoded(let image) = $0.image { ($0.id.uuidString, image.sha256) } else { nil }
                })
                try pipeline.outbox.append(sealed)
                try instance.setProgress(n)
                pipeline.uploader.notify()
                if interval > 0 { try await Task.sleep(nanoseconds: UInt64(interval * 1e9)) }
            }
        }
        if options.string("no-wait") == nil {
            while try pipeline.outbox.counts().records > 0 {
                guard Date() < deadline else {
                    try emit(status(pipeline.outbox, await pipeline.uploader.statistics))
                    throw ProbeError("the outbox did not empty in time")
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        await pipeline.stop()
        try emit(status(pipeline.outbox, await pipeline.uploader.statistics))
        await client.close()
    }

    // MARK: erase

    static func erase(_ options: Options) throws {
        let from = Date(timeIntervalSince1970: try options.number("from")), to = Date(timeIntervalSince1970: try options.number("to"))
        guard from <= to else { throw ProbeError("--from is after --to") }
        let outbox = try Outbox(directory: options.instance().outbox)
        _ = try outbox.erase(from: from, to: to)
        try emit(status(outbox, nil))
    }

    // MARK: status、expect

    static func status(_ outbox: Outbox, _ statistics: OutboxUploader.Statistics?) throws -> [String: Any] {
        let counts = try outbox.counts()
        var out: [String: Any] = [
            "stream_id": outbox.streamId, "last_seq": Int(try outbox.lastAssignedSeq()), "records": counts.records, "blobs": counts.blobs,
            "dead_letters": counts.deadLetters, "gaps": counts.gapsDeclared, "outbox_recovered": outbox.recoveredFrom != nil,
            "pending_erases": counts.pendingHubErases,
        ]
        if let s = statistics {
            out["requests"] = s.requests
            out["stored"] = s.stored
            out["duplicates"] = s.duplicates
            out["rejected"] = s.rejected
            out["dropped_by_tombstone"] = s.droppedByTombstone
            out["hub_erases"] = s.hubErases
            out["retry_later"] = s.retryLater
            out["failures"] = s.failures
            out["last_failure"] = s.lastFailure ?? ""
            out["blobs_uploaded"] = s.blobsUploaded
        }
        return out
    }

    static func expect(_ options: Options) throws {
        let capture = try options.capture()
        for n in 1...Int(try options.number("through")) {
            try emit([
                "batch": capture.batchId(n).uuidString, "wall_time": capture.base + Double(n),
                "surfaces": capture.surfaces(n).map { s -> [String: Any] in
                    ["id": s.id.uuidString, "title": s.title, "lines": s.lines, "image": s.imageSeed != nil, "shared": s.shared]
                },
            ])
        }
    }

    static func emit(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }
}
