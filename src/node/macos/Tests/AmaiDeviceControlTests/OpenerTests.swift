@testable import AmaiDeviceControl
import AmaiProtocol
import Foundation
import os
import Testing

final class FakeWorkspace: Workspace, @unchecked Sendable {
    let installed: [InstalledApp]
    var handler: InstalledApp?
    var failure: (any Error)?
    private(set) var opened: [(target: URL?, app: String)] = []

    init() {
        func app(_ name: String, _ bundle: String, _ file: String) -> InstalledApp {
            InstalledApp(name: name, bundleId: bundle, url: URL(fileURLWithPath: "/Applications/\(file).app"))
        }
        installed = [
            app("访达", "com.apple.finder", "Finder"), app("Google Chrome", "com.google.Chrome", "Google Chrome"),
            app("Microsoft Word", "com.microsoft.Word", "Microsoft Word"), app("Microsoft Excel", "com.microsoft.Excel", "Microsoft Excel"),
            app("终端", "com.apple.Terminal", "Terminal"), app("预览", "com.apple.Preview", "Preview"),
        ]
        handler = installed[5]
    }

    func applications() -> [InstalledApp] { installed }
    func defaultApplication(for target: URL) -> InstalledApp? { handler }
    func open(_ target: URL?, with app: InstalledApp) async throws {
        if let failure { throw failure }
        opened.append((target, app.name))
    }
}

@Suite("opening apps, files and web pages")
struct OpenerTests {
    private let workspace = FakeWorkspace()
    private var opener: Opener { Opener(workspace: workspace) }

    private func action(_ application: String = "", path: String? = nil, url: String? = nil) -> Amai_V1_OpenAction {
        var out = Amai_V1_OpenAction()
        out.application = application
        if let path { out.path = path }
        if let url { out.url = url }
        return out
    }

    private func refusal(_ action: Amai_V1_OpenAction) async -> Amai_V1_DeviceFailureReason? {
        do {
            _ = try await opener.open(action)
            return nil
        } catch {
            return (error as? OperationFailure)?.reason
        }
    }

    @Test("applications by name in either language, by identifier, or by an unmistakable part of the name", arguments: [
        ("Finder", "访达"), ("访达", "访达"), ("google chrome", "Google Chrome"), ("Chrome", "Google Chrome"), ("Microsoft Word.app", "Microsoft Word"),
        ("com.apple.Preview", "预览"), ("Terminal", "终端"), ("Ｗｏｒｄ", "Microsoft Word"),
    ])
    func applications(_ wanted: String, name: String) async throws {
        #expect(try await opener.open(action(wanted)) == name)
        #expect(workspace.opened.map(\.app) == [name] && workspace.opened[0].target == nil)
    }

    @Test("an application that is not there, or could be several, is not guessed")
    func ambiguous() async throws {
        #expect(await refusal(action("Photoshop")) == .notFound)
        await #expect { try await opener.open(action("Microsoft")) } throws: { error in
            let failure = error as? OperationFailure
            return failure?.reason == .notFound && failure?.message.contains("Microsoft Word, Microsoft Excel") == true
        }
        #expect(workspace.opened.isEmpty)
    }

    @Test("web pages: only http and https")
    func webPages() async throws {
        #expect(try await opener.open(action(url: "https://example.com/a?b=c")) == "预览")
        #expect(workspace.opened[0].target?.absoluteString == "https://example.com/a?b=c")
        for address in ["file:///etc/passwd", "javascript:alert(1)", "ssh://host", "x-apple.systempreferences:", "https://", "example.com"] {
            #expect(await refusal(action(url: address)) == .unspecified, "\(address)")
        }
    }

    @Test("files and folders are opened; programs, scripts and shortcuts are not")
    func files() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("amai-open-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, _ content: String = "x", executable: Bool = false) throws -> String {
            let url = folder.appendingPathComponent(name)
            try Data(content.utf8).write(to: url)
            if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
            return url.path
        }
        for path in [folder.path, try file("notes.txt"), try file("报告.pdf"), try file("photo.jpg", executable: true), try file("README")] {
            #expect(await refusal(action(path: path)) == nil, "\(path)")
        }
        for (name, executable) in [
            ("run.command", false), ("run.sh", false), ("tool", true), ("script.py", false), ("setup.pkg", false), ("link.webloc", false),
            ("a.workflow", false), ("b.JAR", false), ("profile.mobileconfig", false), ("c.unknownkind", true), ("d.terminal", false),
        ] {
            #expect(await refusal(action(path: try file(name, executable: executable))) == .blocked, "\(name)")
        }
        // 换个名字的链接也认得出来；应用只能按名字打开。
        let link = folder.appendingPathComponent("innocent.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("run.sh"))
        #expect(await refusal(action(path: link.path)) == .blocked)
        #expect(await refusal(action(path: "/System/Applications/Calculator.app")) == .blocked)
        #expect(await refusal(action(path: folder.path + "/missing.txt")) == .notFound)
        #expect(await refusal(action(path: "notes.txt")) == .unspecified)
        #expect(await refusal(action("Preview", path: "~")) == nil)
        #expect(workspace.opened.last?.target?.path == NSHomeDirectory())
    }

    @Test("a terminal may be opened, but not asked to open something")
    func terminals() async throws {
        #expect(await refusal(action("Terminal")) == nil)
        #expect(await refusal(action("Terminal", path: "~")) == .blocked)
        #expect(await refusal(action("Terminal", url: "https://example.com")) == .blocked)
        workspace.handler = workspace.installed[4]
        #expect(await refusal(action(path: "~")) == .blocked)
        workspace.handler = nil
        #expect(await refusal(action(path: "~")) == .notFound)
    }

    @Test("the real system knows its own applications")
    func realSystem() throws {
        let apps = SystemWorkspace().applications()
        for bundle in ["com.apple.finder", "com.apple.Safari", "com.apple.systempreferences", "com.apple.Terminal"] {
            #expect(apps.contains { $0.bundleId == bundle }, "\(bundle)")
        }
    }
}
