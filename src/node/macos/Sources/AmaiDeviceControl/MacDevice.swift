import AmaiCore
import AmaiPerception
import AmaiProtocol
import Foundation
import SwiftProtobuf

/// 这台 Mac 上的执行：把契约里的操作分给实时上下文、桌面、打开与命令四处，把结果写回契约。
///
/// 读取屏幕与输入一次只做一件（一次点击和随后的截图不能被别的操作插进来）；命令与打开可以同时进行。
public struct MacDevice: DeviceOperating {
    private let live: any LiveContextReading
    private let desktop: Desktop
    private let opener: Opener
    private let commands: CommandRunner
    private let isLocked: @Sendable () -> Bool
    private let canReadScreen: @Sendable () -> Bool
    private let canInput: @Sendable () -> Bool
    private let screen = Turnstile()

    /// - Parameters:
    ///   - live: 感知层的实时读取。隐私规则（排除名单、涂黑）在那里面生效。
    ///   - ownWindows: Amai 自己的窗口怎么让开。
    ///   - screenIsSynthetic: `live` 读的是验收用的合成屏幕：真实的屏幕锁没锁、有没有屏幕录制权限，与它无关。
    public init(live: LiveContextReader, ownWindows: any OwnWindowsYielding, screenIsSynthetic: Bool = false) {
        self.init(
            live: live, desktop: Desktop(.init(live: live, privacy: { await live.windowPrivacy }, ownWindows: ownWindows)),
            opener: Opener(workspace: SystemWorkspace()), commands: CommandRunner(),
            isLocked: { !screenIsSynthetic && Desktop.systemIsLocked() },
            canReadScreen: { screenIsSynthetic || ScreenRecordingPermission.isGranted() }, canInput: { AccessibilityReader().isTrusted }
        )
    }

    init(
        live: any LiveContextReading, desktop: Desktop, opener: Opener, commands: CommandRunner, isLocked: @escaping @Sendable () -> Bool,
        canReadScreen: @escaping @Sendable () -> Bool, canInput: @escaping @Sendable () -> Bool
    ) {
        self.live = live
        self.desktop = desktop
        self.opener = opener
        self.commands = commands
        self.isLocked = isLocked
        self.canReadScreen = canReadScreen
        self.canInput = canInput
    }

    public var shell: String { "zsh" }

    public func capabilities() -> [Amai_V1_DeviceCapability] {
        guard canReadScreen() else { return [.open, .command] }
        return canInput() ? [.view, .open, .command, .input] : [.view, .open, .command]
    }

    public func perform(_ operation: Amai_V1_DeviceOperation) async -> Amai_V1_CompleteRequest.OneOf_Outcome {
        let limit = Duration.seconds(max(1, Int(operation.timeoutSeconds)))
        do {
            // 命令自己计时：到时要结束进程，并交回已有的输出。
            if case .run(let action) = operation.action { return .run(try await run(action, timeout: limit)) }
            let seconds = Double(limit.components.seconds)
            return try await Deadline.run(seconds: seconds, timeoutError: { OperationFailure(.unspecified, "It took too long.") }) {
                try await quick(operation)
            }
        } catch let failure as OperationFailure {
            return failure.outcome
        } catch {
            return OperationFailure(.unspecified, "").outcome
        }
    }

    private func quick(_ operation: Amai_V1_DeviceOperation) async throws -> Amai_V1_CompleteRequest.OneOf_Outcome {
        switch operation.action {
        case .readContext:
            guard !isLocked() else { throw OperationFailure(.blocked, "The screen is locked.") }
            return .context(Amai_V1_ScreenContext(await ScreenedContext.read(live)))
        case .readScreen:
            return .screenshot(try await screen.pass { try await desktop.screenshot() })
        case .input(let action):
            return .screenshot(try await screen.pass { try await desktop.perform(action) })
        case .open(let action):
            var opened = Amai_V1_OpenResult()
            opened.appName = try await opener.open(action)
            return .opened(opened)
        case .run, nil:
            throw OperationFailure(.unsupported, "This version of Amai does not know that operation.")
        }
    }

    private func run(_ action: Amai_V1_RunAction, timeout: Duration) async throws -> Amai_V1_RunResult {
        let directory = action.workingDirectory.isEmpty ? NSHomeDirectory() : try Opener.absolute(action.workingDirectory)
        let output: CommandRunner.Output
        do {
            output = try await commands.run(action.command, in: directory, timeout: timeout)
        } catch CommandRunner.Failure.noSuchDirectory {
            throw OperationFailure(.notFound, "The working directory does not exist.")
        } catch {
            throw OperationFailure(.unspecified, "The command could not be started.")
        }
        var result = Amai_V1_RunResult()
        if let code = output.exitCode { result.exitCode = code }
        result.stdout = EgressGate.standard.screenedData(output.stdout)
        result.stderr = EgressGate.standard.screenedData(output.stderr)
        result.truncated = output.truncated
        result.timedOut = output.timedOut
        return result
    }
}

/// 一次只放一个过去：actor 在 `await` 时会让别的调用进来，不能靠它保证"一件做完再做下一件"。
actor Turnstile {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// 排到时如果已经取消，不执行 `body`。
    func pass<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        if busy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            busy = true
        }
        defer {
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
        }
        try Task.checkCancellation()
        return try await body()
    }
}

extension Amai_V1_ScreenContext {
    /// 已经过外发闸门的上下文，写成契约里的样子。
    init(_ context: ScreenedContext) {
        self.init()
        captureTime = Google_Protobuf_Timestamp(date: context.time)
        timeZone = context.timeZone.identifier
        l4RulesVersion = context.rulesVersion
        focus = Amai_V1_AssistantFocus(context.focus)
        screenText = context.screenText
        if let reason = context.blockedReason { blockedReason = reason }
        recentStates = context.recentStates.map { state in
            var out = Amai_V1_AssistantRecentState()
            out.firstSeen = Google_Protobuf_Timestamp(date: state.firstSeen)
            out.lastSeen = Google_Protobuf_Timestamp(date: state.lastSeen)
            if let app = state.appName { out.appName = app }
            if let title = state.windowTitle { out.windowTitle = title }
            out.text = state.text
            out.source = state.source.rawValue
            return out
        }
    }
}

extension Amai_V1_AssistantFocus {
    init(_ focus: FocusSnapshot) {
        self.init()
        if let app = focus.appName { appName = app }
        if let bundle = focus.bundleId { bundleID = bundle }
        if let title = focus.windowTitle { windowTitle = title }
        if let selection = focus.selectedText { selectedText = selection }
        selectionIsCopied = focus.selectionIsCopied
        accessibilityGranted = focus.accessibilityGranted
        captureTime = Google_Protobuf_Timestamp(date: focus.capturedAt)
    }
}
