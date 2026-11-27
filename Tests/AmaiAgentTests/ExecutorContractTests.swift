import AmaiCore
import Foundation
import Testing
@testable import AmaiAgent

/// 契约测试覆盖的执行器。新增执行器时在这里加一项。
enum ContractExecutor: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case nativeLoop
    case scripted

    var subject: any ExecutorContractSubject {
        switch self {
        case .nativeLoop: NativeLoopSubject()
        case .scripted: ScriptedSubject()
        }
    }

    var testDescription: String { rawValue }
}

@Suite("AgentExecutor 契约")
struct ExecutorContractTests {
    @Test(arguments: ContractExecutor.allCases)
    func toolRoundTrip(_ executor: ContractExecutor) async {
        await ExecutorContract.toolRoundTrip(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func stepBudget(_ executor: ContractExecutor) async {
        await ExecutorContract.stepBudget(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func toolCallBudget(_ executor: ContractExecutor) async {
        await ExecutorContract.toolCallBudget(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func tokenBudget(_ executor: ContractExecutor) async {
        await ExecutorContract.tokenBudget(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func wallClockBudget(_ executor: ContractExecutor) async {
        await ExecutorContract.wallClockBudget(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func toolTimeout(_ executor: ContractExecutor) async {
        await ExecutorContract.toolTimeout(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func cancellation(_ executor: ContractExecutor) async {
        await ExecutorContract.cancellation(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func toolThrows(_ executor: ContractExecutor) async {
        await ExecutorContract.toolThrows(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func invalidCallsAreReturnedToTheModel(_ executor: ContractExecutor) async {
        await ExecutorContract.invalidCallsAreReturnedToTheModel(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func repeatedInvalidCallsFail(_ executor: ContractExecutor) async {
        await ExecutorContract.repeatedInvalidCallsFail(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func untrustedResultsCannotForgeBoundaries(_ executor: ContractExecutor) async {
        await ExecutorContract.untrustedResultsCannotForgeBoundaries(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func longResultsAreTruncatedAndAnnounced(_ executor: ContractExecutor) async {
        await ExecutorContract.longResultsAreTruncatedAndAnnounced(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func principalReachesTools(_ executor: ContractExecutor) async {
        await ExecutorContract.principalReachesTools(executor.subject)
    }

    @Test(arguments: ContractExecutor.allCases)
    func writesAreAudited(_ executor: ContractExecutor) async {
        await ExecutorContract.writesAreAudited(executor.subject)
    }

    /// 对 `ScriptedExecutor` 这一项什么都不检查：它没有模型消息（见 `ExecutorContractSubject.exposesModelMessages`）。
    @Test(arguments: ContractExecutor.allCases)
    func messagesAreAppendOnly(_ executor: ContractExecutor) async {
        await ExecutorContract.messagesAreAppendOnly(executor.subject)
    }

    /// 对照实验的前提：同一份请求在不同执行器上得到相同的提示词与工具摘要。
    @Test func digestsAreTheSameAcrossExecutors() async {
        let box = ToolBox()
        let runRequest = request(box.catalog(box.echo, box.saveNote))
        var records: [AgentRunRecord] = []
        for executor in ContractExecutor.allCases {
            let result = await executor.subject.makeExecutor(ContractSetup(brain: { _, _ in .finish("完成") })).run(runRequest)
            records.append(result.record)
        }
        #expect(Set(records.map(\.promptDigest)).count == 1)
        #expect(Set(records.map(\.taskDigest)).count == 1)
        #expect(Set(records.map(\.toolsDigest)).count == 1)
        #expect(Set(records.map(\.executor)) == ["native-loop", "scripted"])
    }
}
