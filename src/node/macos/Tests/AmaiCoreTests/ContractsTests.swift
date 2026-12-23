import Foundation
import Testing
@testable import AmaiCore

@Suite("AmaiCore contracts")
struct ContractsTests {
    @Test("PerceptionEvent round-trips through JSON")
    func perceptionEventCodable() throws {
        let event = PerceptionEvent(
            wallTime: Date(timeIntervalSince1970: 1_760_000_000),
            monoTime: 42,
            source: .screen,
            kind: .screenFrame,
            payloadRef: "raw/2026-10-19/000001.jpg",
            metadata: PerceptionMetadata(app: "Xcode", bundleId: "com.apple.dt.Xcode", idleSeconds: 3.5)
        )
        let data = try JSONEncoder().encode(event)
        let decoded = try JSONDecoder().decode(PerceptionEvent.self, from: data)
        #expect(decoded == event)
    }

    @Test("SystemClock is monotonic")
    func monotonicClock() {
        let clock = SystemClock()
        let a = clock.monotonicNanoseconds()
        let b = clock.monotonicNanoseconds()
        #expect(b >= a)
    }
}
