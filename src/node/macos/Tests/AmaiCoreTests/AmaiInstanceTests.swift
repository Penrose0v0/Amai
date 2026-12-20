@testable import AmaiCore
import Foundation
import Testing

/// 实例隔离（docs/switch-to-host.md「实例隔离」）：正式变体的每一个名字与路径与引入 `AmaiInstance` 之前的硬编码值逐项相同，
/// 日常数据因此原样可用；开发变体的每一项都不同，路径都落在开发变体自己的根下。
@Suite struct AmaiInstanceTests {
    /// 引入 AmaiInstance 之前散落在代码里的硬编码值（2026-12-17，refactor/host-client 6e73f29）。
    static let legacyOfficial: [(String, String)] = [
        ("bundleIdentifier", "com.amai.app"),                 // Resources/Info.plist
        ("defaultsDomain", "com.amai.app"),                   // HostConnectionSettings.appDefaultsDomain
        ("displayName", "Amai"),                              // Info.plist CFBundleName / CFBundleDisplayName
        ("supportDirectoryName", "Amai"),                     // AmaiPaths.standard()
        ("externalHostDirectoryName", "Amai-Host"),           // HostConnectionSettings.locate（external）
        ("defaultMemoryRootPath", "~/.amai/memory"),          // MemoryConfiguration.default
        ("keychainServicePrefix", "com.amai.app"),            // KeychainStore(servicePrefix:) 的缺省、AppModel
        ("hostKeyringPrefix", "com.amai.host"),               // src/hub/cmd/amai-host keyringPrefix
        ("hostDeviceKeyService", "Amai Host Client"),         // HostReadPathSetting
        ("socketFallbackPrefix", "amai"),                     // ManagedHostLayout：/tmp/amai-<uid>-<hash>
        ("logSubsystem", "com.amai.app"),                     // AmaiLog.subsystem
    ]

    static func values(_ instance: AmaiInstance) -> [String: String] {
        [
            "bundleIdentifier": instance.bundleIdentifier, "defaultsDomain": instance.defaultsDomain, "displayName": instance.displayName,
            "supportDirectoryName": instance.supportDirectoryName, "externalHostDirectoryName": instance.externalHostDirectoryName,
            "defaultMemoryRootPath": instance.defaultMemoryRootPath, "keychainServicePrefix": instance.keychainServicePrefix,
            "hostKeyringPrefix": instance.hostKeyringPrefix, "hostDeviceKeyService": instance.hostDeviceKeyService,
            "socketFallbackPrefix": instance.socketFallbackPrefix, "logSubsystem": instance.logSubsystem,
        ]
    }

    @Test func theOfficialInstanceKeepsEveryLegacyName() {
        let official = Self.values(.official)
        #expect(official.count == Self.legacyOfficial.count)
        for (name, legacy) in Self.legacyOfficial {
            #expect(official[name] == legacy, "official \(name)")
        }
        let support = URL(fileURLWithPath: "/Users/someone/Library/Application Support", isDirectory: true)
        #expect(AmaiInstance.official.supportRoot(in: support).path == "/Users/someone/Library/Application Support/Amai")
        // 测试进程不在任何带变体键的包里、也没有设 AMAI_INSTANCE：就是正式变体，缺省的路径不变。
        if ProcessInfo.processInfo.environment[AmaiInstance.environmentKey] == nil {
            #expect(AmaiInstance.current == .official)
            #expect(AmaiLog.subsystem == "com.amai.app")
            let standard = try? AmaiPaths.standard()
            #expect(standard?.root.lastPathComponent == "Amai")
        }
    }

    @Test func theDevInstanceSharesNoNameWithTheOfficialOne() {
        let official = Self.values(.official)
        let dev = Self.values(.dev)
        for (name, value) in dev {
            #expect(value != official[name], "dev \(name) equals the official value \(value)")
        }
        #expect(AmaiInstance.dev.bundleIdentifier == "com.amai.app.dev")
        #expect(AmaiInstance.dev.displayName == "Amai Dev")
        let support = URL(fileURLWithPath: "/Users/someone/Library/Application Support", isDirectory: true)
        let devRoot = AmaiInstance.dev.supportRoot(in: support).path
        let officialRoot = AmaiInstance.official.supportRoot(in: support).path
        #expect(devRoot == "/Users/someone/Library/Application Support/Amai-Dev")
        // 不是彼此的前缀（按路径分量）：开发变体的根不在正式根里，反之亦然。
        #expect(!(devRoot + "/").hasPrefix(officialRoot + "/"))
        #expect(!(officialRoot + "/").hasPrefix(devRoot + "/"))
        // 记忆目录同理。
        let devMemory = (AmaiInstance.dev.defaultMemoryRootPath as NSString).expandingTildeInPath + "/"
        let officialMemory = (AmaiInstance.official.defaultMemoryRootPath as NSString).expandingTildeInPath + "/"
        #expect(!devMemory.hasPrefix(officialMemory) && !officialMemory.hasPrefix(devMemory))
        // 钥匙串：开发变体的服务名不以正式安装的服务名加点开头之外的任何方式重合（`com.amai.app.dev.anthropic` ≠ `com.amai.app.anthropic`）。
        for name in ["anthropic", "openai", "chatgpt.credential", "chatgpt.host-id"] {
            #expect("\(AmaiInstance.dev.keychainServicePrefix).\(name)" != "\(AmaiInstance.official.keychainServicePrefix).\(name)")
            #expect("\(AmaiInstance.dev.hostKeyringPrefix).\(name)" != "\(AmaiInstance.official.hostKeyringPrefix).\(name)")
        }
    }

    @Test func theBundleDecidesBeforeTheEnvironment() {
        let dev: [String: Any] = [AmaiInstance.infoPlistKey: "dev"]
        let official: [String: Any] = ["CFBundleIdentifier": "com.amai.app"]
        #expect(AmaiInstance.resolve(infoDictionaries: [dev], environment: [:]) == .dev)
        // 包里写着 dev：环境变量改不了它。
        #expect(AmaiInstance.resolve(infoDictionaries: [dev], environment: ["AMAI_INSTANCE": "official"]) == .dev)
        // 正式包（没有变体键）：环境变量决定，缺省正式。
        #expect(AmaiInstance.resolve(infoDictionaries: [official, nil], environment: [:]) == .official)
        #expect(AmaiInstance.resolve(infoDictionaries: [official], environment: ["AMAI_INSTANCE": "DEV"]) == .dev)
        // 第一个字典没有变体键时看第二个（Bundle.main 之后是可执行文件所在的包）。
        #expect(AmaiInstance.resolve(infoDictionaries: [nil, dev], environment: [:]) == .dev)
        // 不认识的值被忽略。
        #expect(AmaiInstance.resolve(infoDictionaries: [[AmaiInstance.infoPlistKey: "staging"]], environment: ["AMAI_INSTANCE": "x"]) == .official)
    }

    /// 外部客户端直接启动包里的 amai-mcp（可能经符号链接）：按可执行文件找到它所在的包的 Info.plist。
    @Test func helpersFindTheirEnclosingBundle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("amai-instance-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let macOS = root.appendingPathComponent("Amai Dev.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": "com.amai.app.dev", AmaiInstance.infoPlistKey: "dev"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: macOS.deletingLastPathComponent().appendingPathComponent("Info.plist"))
        let helper = macOS.appendingPathComponent("amai-mcp")
        try Data("#!/bin/sh\n".utf8).write(to: helper)
        let link = root.appendingPathComponent("amai-mcp-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)

        for path in [helper.path, link.path] {
            let info = AmaiInstance.enclosingBundleInfo(executablePath: path)
            #expect(info?[AmaiInstance.infoPlistKey] as? String == "dev")
            #expect(AmaiInstance.resolve(infoDictionaries: [nil, info], environment: [:]) == .dev)
        }
        // 不在包里的可执行文件：没有。
        #expect(AmaiInstance.enclosingBundleInfo(executablePath: root.appendingPathComponent("amai-mcp").path) == nil)
    }
}
