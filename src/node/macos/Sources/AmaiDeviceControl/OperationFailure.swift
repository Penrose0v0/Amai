import AmaiProtocol

/// 操作没有做成。`message` 是给 Agent 看的一句英文，不含屏幕上的内容。
struct OperationFailure: Error, Equatable {
    var reason: Amai_V1_DeviceFailureReason
    var message: String

    init(_ reason: Amai_V1_DeviceFailureReason, _ message: String) {
        self.reason = reason
        self.message = message
    }

    var outcome: Amai_V1_CompleteRequest.OneOf_Outcome {
        var failure = Amai_V1_DeviceFailure()
        failure.reason = reason
        failure.message = message
        return .failure(failure)
    }
}
