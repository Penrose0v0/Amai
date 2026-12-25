import AmaiHubClient
import AmaiProtocol
import Foundation
import SwiftProtobuf

/// 上传器与 Hub 之间的接口：图像的查询与上传、`IngestService.Submit`、在 Hub 上删除一个时间段。
/// 正式实现是 `HubIngestTransport`（`HubClient`，同机或远程）；测试用它注入延迟与故障。
public protocol IngestTransport: Sendable {
    /// `HEAD /v1/blobs/{sha256}`：Hub 是否已经有这张（暂存的）图像。
    func blobExists(sha256: String, contentType: String) async throws -> Bool
    /// `PUT /v1/blobs/{sha256}`。Hub 明确拒收（格式不支持、解不开、太大、哈希不符）时返回 `.rejected`，重传也不会成功。
    func uploadBlob(sha256: String, contentType: String, data: Data) async throws -> BlobUploadResult
    func submit(_ request: Amai_V1_SubmitRequest) async throws -> Amai_V1_SubmitResponse
    /// 在 Hub 上删除一个时间段（写墓碑、删数据与只以它们为证据的派生数据）。删除的范围见 `HubEraseScope`。可以重复执行。
    func eraseRange(from: Date, to: Date) async throws
}

public enum BlobUploadResult: Sendable, Equatable {
    case stored
    /// Hub 的拒收类别（HTTP 状态与错误类别，不含内容）。
    case rejected(String)
}

/// 上传器补做待执行的删除时，在 Hub 上删到哪些设备的数据（ADR-0025）。
public enum HubEraseScope: Sendable, Equatable {
    /// 全部设备（`ObservationService.EraseRange`，需要 owner 角色）：用户在 App 里删除一个时间段。
    case allDevices
    /// 只有这台设备自己上报的（`IngestService.EraseDeviceRange`，sensor 即可；设备由 Hub 从认证得出）：没有界面与 owner 角色的 Node。
    case thisDevice
}

/// 经 `HubClient` 的正式实现。
public struct HubIngestTransport: IngestTransport {
    public let client: HubClient
    /// Submit 的时限：一次至多 4 MiB、几百条记录，Hub 在一个事务里逐条处理。
    public var submitTimeout: TimeInterval = 120
    /// 由使用者明确选定，不在权限不够时自动换成另一种：两者删除的范围不同，换了就不再是用户要的删除。
    public let eraseScope: HubEraseScope

    public init(client: HubClient, eraseScope: HubEraseScope = .allDevices) {
        self.client = client
        self.eraseScope = eraseScope
    }

    public func blobExists(sha256: String, contentType: String) async throws -> Bool {
        let response = try await client.http(method: "HEAD", path: "/v1/blobs/\(sha256)", headers: ["Accept": contentType])
        switch response.status {
        case 200: return true
        case 404: return false
        default: throw HubCallError.decode(procedure: "HEAD /v1/blobs", status: response.status, body: response.body)
        }
    }

    public func uploadBlob(sha256: String, contentType: String, data: Data) async throws -> BlobUploadResult {
        let response = try await client.http(method: "PUT", path: "/v1/blobs/\(sha256)", contentType: contentType, body: data, timeout: 120)
        switch response.status {
        case 200, 201: return .stored
        // 400（哈希不符、空的上传）、413（太大）、415（格式不支持）、422（解不开）：重传同样的字节也不会成功。
        case 400, 413, 415, 422: return .rejected("http_\(response.status)")
        default: throw HubCallError.decode(procedure: "PUT /v1/blobs", status: response.status, body: response.body)
        }
    }

    public func submit(_ request: Amai_V1_SubmitRequest) async throws -> Amai_V1_SubmitResponse {
        try await client.unary("amai.v1.IngestService/Submit", request, as: Amai_V1_SubmitResponse.self, timeout: submitTimeout)
    }

    public func eraseRange(from: Date, to: Date) async throws {
        switch eraseScope {
        case .allDevices:
            var request = Amai_V1_EraseRangeRequest()
            request.fromTime = Google_Protobuf_Timestamp(date: from)
            request.toTime = Google_Protobuf_Timestamp(date: to)
            _ = try await client.unary("amai.v1.ObservationService/EraseRange", request, as: Amai_V1_EraseRangeResponse.self, timeout: 600)
        case .thisDevice:
            var request = Amai_V1_EraseDeviceRangeRequest()
            request.fromTime = Google_Protobuf_Timestamp(date: from)
            request.toTime = Google_Protobuf_Timestamp(date: to)
            _ = try await client.unary("amai.v1.IngestService/EraseDeviceRange", request, as: Amai_V1_EraseDeviceRangeResponse.self, timeout: 600)
        }
    }
}
