import AppKit
import WebKit

func footprintMB(_ pid: pid_t) -> Double {
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) { p in p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
    return ok == 0 ? Double(info.ri_phys_footprint) / 1048576 : -1
}
func webkitPids() -> [pid_t: String] {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axo", "pid=,comm="]
    let pipe = Pipe(); p.standardOutput = pipe; try! p.run()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
    var r: [pid_t: String] = [:]
    for line in out.split(separator: "\n") where line.contains("com.apple.WebKit.") {
        let t = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
        r[pid_t(t[0])!] = String(t[1].split(separator: "/").last!)
    }
    return r
}
let before = Set(webkitPids().keys)
@MainActor func report(_ label: String) {
    var parts = [String(format: "host=%.0f", footprintMB(getpid()))]; var sum = footprintMB(getpid())
    for (pid, name) in webkitPids().sorted(by: { $0.value < $1.value }) where !before.contains(pid) {
        let mb = footprintMB(pid); sum += max(mb, 0); parts.append(String(format: "%@=%.0f", name.replacingOccurrences(of: "com.apple.WebKit.", with: ""), mb))
    }
    print(label.padding(toLength: 26, withPad: " ", startingAt: 0), String(format: "total=%.0f MB ", sum), parts.joined(separator: " ")); fflush(stdout)
}
let html = """
<!doctype html><meta charset=utf-8><style>body{font:13px -apple-system;margin:0}.r{display:flex;gap:12px;padding:10px;border-bottom:1px solid #ddd}canvas{width:160px;height:100px;border-radius:6px}</style><div id=l></div><script>
const l=document.getElementById('l');for(let i=0;i<400;i++){const r=document.createElement('div');r.className='r';if(i<40){const c=document.createElement('canvas');c.width=640;c.height=400;const g=c.getContext('2d');for(let k=0;k<60;k++){g.fillStyle=`hsl(${(i*9+k*7)%360} 60% 60%)`;g.fillRect(Math.random()*600,Math.random()*380,90,30)}const im=new Image();im.width=160;im.src=c.toDataURL('image/jpeg',.8);r.append(im)}const t=document.createElement('div');t.innerHTML=`<b>合成活动 ${i}</b><p>Synthetic row used only to give the page a realistic number of nodes. 会议纪要与代码评审。</p>`;r.append(t);l.append(r)}
</script>
"""
@MainActor final class Runner: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    var window: NSWindow?; var web: WKWebView?; var opened = DispatchTime.now(); var loaded: (() -> Void)?
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { print(String(format: "  loaded after %.0f ms", Double(DispatchTime.now().uptimeNanoseconds - opened.uptimeNanoseconds) / 1e6)); loaded?(); loaded = nil }
    func open() async {
        opened = .now()
        let c = WKWebViewConfiguration(); c.websiteDataStore = .nonPersistent()
        let v = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 720), configuration: c); v.navigationDelegate = self
        // 透明窗口：WebKit 视为可见，用户看不到，也不抢焦点。
        let w = NSWindow(contentRect: v.frame, styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false; w.alphaValue = 0; w.ignoresMouseEvents = true; w.contentView = v; w.orderBack(nil)
        web = v; window = w
        await withCheckedContinuation { k in loaded = { k.resume() }; v.loadHTMLString(html, baseURL: nil) }
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        Task { @MainActor in
            let s = { (x: Double) in try? await Task.sleep(for: .seconds(x)) }
            await s(1); report("no web view")
            await open(); await s(4); report("open, 400 rows/40 images")
            window!.orderOut(nil); await s(8); report("window hidden 8 s")
            web!.navigationDelegate = nil; window!.contentView = nil; web = nil; window!.close(); window = nil
            await s(8); report("destroyed 8 s")
            await open(); await s(3); report("reopened")
            web = nil; window!.contentView = nil; window!.close(); window = nil; await s(8); report("destroyed again 8 s")
            exit(0)
        }
    }
}
let app = NSApplication.shared; app.setActivationPolicy(.accessory); let r = MainActor.assumeIsolated { Runner() }; app.delegate = r; app.run()
