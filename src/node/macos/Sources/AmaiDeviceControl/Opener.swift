import AmaiProtocol
import AppKit
import Foundation
import UniformTypeIdentifiers

/// 一个装在这台 Mac 上的应用。
struct InstalledApp: Sendable, Equatable {
    var name: String
    var bundleId: String?
    var url: URL
}

/// `Opener` 用到的系统功能，测试用假的。
protocol Workspace: Sendable {
    /// 可以按名字打开的应用：几个固定的应用文件夹里的，加上正在运行的。
    func applications() -> [InstalledApp]
    /// 系统会用哪个应用打开它。
    func defaultApplication(for target: URL) -> InstalledApp?
    /// 打开应用；`target` 不为 nil 时用它打开这个文件或网址。
    func open(_ target: URL?, with app: InstalledApp) async throws
}

/// 打开应用、文件、文件夹与网址。
///
/// 这项能力可以设成不再询问，所以不能借它执行程序：不打开可执行文件、脚本、安装包与快捷方式，
/// 不用终端类应用打开任何东西；应用只认装在应用文件夹里的（或已经在运行的），不认下载文件夹里的。
struct Opener: Sendable {
    let workspace: any Workspace

    /// 返回实际打开它的应用的名字。
    func open(_ action: Amai_V1_OpenAction) async throws -> String {
        var target: URL?
        switch action.target {
        case .path(let path): target = try Self.file(at: path)
        case .url(let text): target = try Self.webPage(text)
        case nil: break
        }
        let app: InstalledApp
        if !action.application.isEmpty {
            app = try find(action.application)
        } else if let target {
            guard let found = workspace.defaultApplication(for: target) else {
                throw OperationFailure(.notFound, "No application on this Mac opens that kind of file.")
            }
            app = found
        } else {
            throw OperationFailure(.unspecified, "Nothing to open was given.")
        }
        if target != nil, ScriptingApps.contains(app.bundleId) {
            throw OperationFailure(.blocked, "\(app.name) can run what it opens. Use run_command instead, so that the user can approve the command.")
        }
        do {
            try await workspace.open(target, with: app)
        } catch {
            throw OperationFailure(.unspecified, "\(app.name) could not be opened.")
        }
        return app.name
    }

    // MARK: 应用

    private func find(_ wanted: String) throws -> InstalledApp {
        let apps = workspace.applications()
        let name = Self.fold(wanted.hasSuffix(".app") ? String(wanted.dropLast(4)) : wanted)
        if let exact = apps.first(where: { $0.bundleId.map(Self.fold) == name || Self.names(of: $0).contains(name) }) { return exact }
        // 名字的一部分（"Chrome"、"Studio Code"），且只有一个应用符合。
        let words = name.split(separator: " ").map(String.init)
        let similar = apps.filter { app in Self.names(of: app).contains { candidate in words.allSatisfy(candidate.contains) } }
        let distinct = similar.reduce(into: [InstalledApp]()) { list, app in
            if !list.contains(where: { $0.url == app.url }) { list.append(app) }
        }
        if distinct.count == 1 { return distinct[0] }
        let hint = distinct.isEmpty ? "" : " Similar: " + distinct.prefix(5).map(\.name).joined(separator: ", ") + "."
        throw OperationFailure(.notFound, "There is no application with that name." + hint)
    }

    /// 界面语言下的名字与文件名（"访达"与"Finder"都认）。
    private static func names(of app: InstalledApp) -> [String] {
        [fold(app.name), fold(app.url.deletingPathExtension().lastPathComponent)]
    }

    private static func fold(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces).folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
    }

    // MARK: 目标

    static func webPage(_ text: String) throws -> URL {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host()?.isEmpty == false else {
            throw OperationFailure(.unspecified, "Only complete http and https addresses can be opened.")
        }
        return url
    }

    static func file(at path: String) throws -> URL {
        let url = try URL(fileURLWithPath: absolute(path)).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw OperationFailure(.notFound, "There is nothing at that path.")
        }
        guard !canRun(url) else {
            throw OperationFailure(.blocked, "Programs, scripts, installers and shortcuts cannot be opened this way. Give an application by name, or use run_command.")
        }
        return url
    }

    /// 绝对路径；`~` 代表用户的主目录。
    static func absolute(_ path: String) throws -> String {
        if path == "~" { return NSHomeDirectory() }
        if path.hasPrefix("~/") { return NSHomeDirectory() + path.dropFirst() }
        guard path.hasPrefix("/") else { throw OperationFailure(.unspecified, "The path must be absolute or start with ~/.") }
        return path
    }

    /// 打开它会不会执行什么：程序、脚本、安装包、配置描述文件，以及会转到别处的快捷方式。
    static func canRun(_ url: URL) -> Bool {
        if runnableExtensions.contains(url.pathExtension.lowercased()) { return true }
        guard let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .isExecutableKey]) else { return true }
        let isFolder = values.isDirectory == true
        guard let type = values.contentType else { return !isFolder }
        if runnableTypes.contains(where: type.conforms(to:)) { return true }
        // 有执行权限而看不出是哪种文档的文件：多半是没有扩展名的程序。有执行权限的图片、PDF 很常见（从 U 盘拷来的），照常打开。
        return !isFolder && values.isExecutable == true && (type.isDynamic || type == .data || type == .item)
    }

    private static let runnableTypes: [UTType] = [.executable, .application, .applicationExtension, .script, .osaScript, .shellScript, .appleScript, .internetLocation]
    private static let runnableExtensions: Set<String> = [
        "app", "command", "tool", "terminal", "workflow", "action", "scpt", "scptd", "applescript", "shortcut", "jar", "jnlp",
        "pkg", "mpkg", "prefpane", "saver", "service", "mobileconfig", "configprofile", "inetloc", "fileloc", "webloc", "url", "ftploc", "afploc",
    ]
}

/// 能执行打进去（或打开）的内容的应用：终端与脚本编辑器。向它们输入等于运行命令，而命令要由用户逐条批准。
/// 按应用标识认，认不出的挡不住（ADR-0031"已知限制"）。
enum ScriptingApps {
    static let bundleIds: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "dev.warp.warp-preview", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
        "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper", "org.tabby", "com.raphaelamorim.rio",
        "com.apple.scripteditor2", "com.apple.automator", "com.apple.shortcuts",
    ]

    static func contains(_ bundleId: String?) -> Bool {
        bundleId.map { bundleIds.contains($0.lowercased()) } ?? false
    }
}

/// 真实的系统。
struct SystemWorkspace: Workspace {
    private static let folders = [
        "/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", "/System/Library/CoreServices/Applications",
        // Safari 在这里；/Applications 里的只是一个隐藏的链接。
        "/System/Cryptexes/App/System/Applications",
        NSHomeDirectory() + "/Applications",
    ]
    private static let finder = "/System/Library/CoreServices/Finder.app"

    func applications() -> [InstalledApp] {
        let files = FileManager.default
        let installed = Self.folders.flatMap { folder in
            // 有的应用装在自己的文件夹里（/Applications/<厂商>/…），只往下看一层。
            (try? files.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles))?
                .flatMap { item -> [URL] in
                    if item.pathExtension == "app" { return [item] }
                    guard item.hasDirectoryPath, folder.hasSuffix("/Applications") else { return [] }
                    return (try? files.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: .skipsHiddenFiles))?
                        .filter { $0.pathExtension == "app" } ?? []
                } ?? []
        }
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap(\.bundleURL)
        return (installed + [URL(fileURLWithPath: Self.finder)] + running).map(Self.describe)
    }

    func defaultApplication(for target: URL) -> InstalledApp? {
        NSWorkspace.shared.urlForApplication(toOpen: target).map(Self.describe)
    }

    func open(_ target: URL?, with app: InstalledApp) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.promptsUserIfNeeded = false
        if let target {
            _ = try await NSWorkspace.shared.open([target], withApplicationAt: app.url, configuration: configuration)
        } else {
            _ = try await NSWorkspace.shared.openApplication(at: app.url, configuration: configuration)
        }
    }

    private static func describe(_ url: URL) -> InstalledApp {
        let shown = FileManager.default.displayName(atPath: url.path)
        return InstalledApp(
            name: shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown, bundleId: Bundle(url: url)?.bundleIdentifier, url: url
        )
    }
}
