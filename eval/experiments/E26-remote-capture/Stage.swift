// 舞台：一个只显示虚构内容的窗口，给真实的屏幕采集录。每一页的标题与文字由页号决定，analyze 时可以逐页对照。
//   Stage.app/Contents/MacOS/Stage <每页秒数> <日志文件>
// 日志每翻一页写一行 "<unix 时间> <页号>"。
import AppKit

let seconds = Double(CommandLine.arguments[1])!
let log = FileHandle(forWritingAtPath: CommandLine.arguments[2])!
let topics = ["Lantern budget", "Harbor survey", "Orchard schedule", "Glacier notes", "Copper recipe", "Meadow review"]
let colors: [NSColor] = [.systemTeal, .systemOrange, .systemIndigo, .systemGreen, .systemPink, .systemBrown]

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    let text = NSTextField(labelWithString: "")
    let band = NSBox()
    var page = 0

    func applicationDidFinishLaunching(_: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.backgroundColor = .white
        window.appearance = NSAppearance(named: .aqua)
        text.font = .systemFont(ofSize: 26)
        text.frame = NSRect(x: 40, y: 40, width: 820, height: 400)
        band.boxType = .custom
        band.borderWidth = 0
        band.frame = NSRect(x: 0, y: 470, width: 900, height: 90)
        window.contentView!.addSubview(band)
        window.contentView!.addSubview(text)
        window.center()
        turn()
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { _ in self.turn() }
    }

    func turn() {
        page += 1
        let k = (page - 1) % topics.count
        window.title = "Stage page \(page)"
        band.fillColor = colors[k]
        text.stringValue = "\(topics[k]) page \(page)\n\nInvented figure \(page * 137 + 1000) units\nReviewed by Otis Marlow\nNext step: archive folder \(page)"
        // 保持在最前：最前面的应用被排除时，整次采集会跳过。
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try? log.write(contentsOf: Data("\(Date().timeIntervalSince1970) \(page)\n".utf8))
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
