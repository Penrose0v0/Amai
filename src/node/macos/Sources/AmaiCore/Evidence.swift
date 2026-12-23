import Foundation

public enum Modality: String, Codable, Sendable {
    case screen
    case audio
    case interaction
}

/// 指向原始数据的证据引用。原始帧被 TTL 清理后，`eventId` 与时间仍可在索引中找到。
public struct Evidence: Codable, Sendable, Equatable, Hashable {
    public let eventId: UUID
    public let time: Date
    /// 视频分段路径（相对 raw/）。
    public let payloadRef: String?
    public let frameIndex: Int?

    public init(eventId: UUID, time: Date, payloadRef: String?, frameIndex: Int?) {
        self.eventId = eventId
        self.time = time
        self.payloadRef = payloadRef
        self.frameIndex = frameIndex
    }

    public init(event: PerceptionEvent) {
        self.init(
            eventId: event.id,
            time: event.wallTime,
            payloadRef: event.payloadRef,
            frameIndex: event.metadata.frameIndex
        )
    }
}
