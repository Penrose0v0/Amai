import AmaiHostClient
import AmaiProtocol
import Foundation
import SwiftProtobuf

/// 上传器与 Host 之间的接口：图像的查询与上传、`IngestService.Submit`、在 Host 上删除一个时间段。
/// 正式实现是 `HostIngestTransport`（同机 Unix socket 上的 `HostClient`）；测试用它注入延迟与故障。
public protocol IngestTransport: Sendable {
    /// `HEAD /v1/blobs/{sha256}`：Host 是否已经有这张（暂存的）图像。
    func blobExists(sha256: String, contentType: String) async throws -> Bool
    /// `PUT /v1/blobs/{sha256}`。Host 明确拒收（格式不支持、解不开、太大、哈希不符）时返回 `.rejected`，重传也不会成功。
    func uploadBlob(sha256: String, contentType: String, data: Data) async throws -> BlobUploadResult
    func submit(_ request: Amai_V1_SubmitRequest) async throws -> Amai_V1_SubmitResponse
    /// `ObservationService.EraseRange`：在 Host 上删除一个时间段（写墓碑、删数据与只以它们为证据的派生数据）。
    func eraseRange(from: Date, to: Date) async throws
}

public enum BlobUploadResult: Sendable, Equatable {
    case stored
    /// Host 的拒收类别（HTTP 状态与错误类别，不含内容）。
    case rejected(String)
}

/// 经 `HostClient` 的正式实现。
public struct HostIngestTransport: IngestTransport {
    public let client: HostClient
    /// Submit 的时限：一次至多 4 MiB、几百条记录，Host 在一个事务里逐条处理。
    public var submitTimeout: TimeInterval = 120

    public init(client: HostClient) { self.client = client }

    public func blobExists(sha256: String, contentType: String) async throws -> Bool {
        let response = try await client.http(method: "HEAD", path: "/v1/blobs/\(sha256)", headers: ["Accept": contentType])
        switch response.status {
        case 200: return true
        case 404: return false
        default: throw HostCallError.decode(procedure: "HEAD /v1/blobs", status: response.status, body: response.body)
        }
    }

    public func uploadBlob(sha256: String, contentType: String, data: Data) async throws -> BlobUploadResult {
        let response = try await client.http(method: "PUT", path: "/v1/blobs/\(sha256)", contentType: contentType, body: data, timeout: 120)
        switch response.status {
        case 200, 201: return .stored
        // 400（哈希不符、空的上传）、413（太大）、415（格式不支持）、422（解不开）：重传同样的字节也不会成功。
        case 400, 413, 415, 422: return .rejected("http_\(response.status)")
        default: throw HostCallError.decode(procedure: "PUT /v1/blobs", status: response.status, body: response.body)
        }
    }

    public func submit(_ request: Amai_V1_SubmitRequest) async throws -> Amai_V1_SubmitResponse {
        try await client.unary("amai.v1.IngestService/Submit", request, as: Amai_V1_SubmitResponse.self, timeout: submitTimeout)
    }

    public func eraseRange(from: Date, to: Date) async throws {
        var request = Amai_V1_EraseRangeRequest()
        request.fromTime = Google_Protobuf_Timestamp(date: from)
        request.toTime = Google_Protobuf_Timestamp(date: to)
        _ = try await client.unary("amai.v1.ObservationService/EraseRange", request, as: Amai_V1_EraseRangeResponse.self, timeout: 600)
    }
}
