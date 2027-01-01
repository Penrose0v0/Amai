import WebKit
import AppKit
let html = try! String(contentsOfFile: "t.html", encoding: .utf8)
MainActor.assumeIsolated {
    let v = WKWebView(frame: .init(x: 0, y: 0, width: 400, height: 300)); v.loadHTMLString(html, baseURL: nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { print("WKWebView:", v.title ?? "-"); exit(0) }
}
RunLoop.main.run()
