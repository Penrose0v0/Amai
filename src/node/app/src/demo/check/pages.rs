//! 窗口里的页面：桥、页面做不到的事、窗口本身、网页进程崩溃之后。

use std::time::Duration;

use amai_node_core::config::Language;
use serde_json::{Value, json};
use tauri::Manager;

use super::{Check, Seen, pause, system};
use crate::app::open_main;
use crate::bridge::{Bridge, Page};
use crate::node::Node;
use crate::strings::Strings;

pub(super) async fn bridge(check: &mut Check) {
    check.node.show_main();
    let shown = check.shown(Page::Main).await;
    check.expect("the main window opens and its page loads", shown.is_some(), shown);

    let version = "const { 1: status } = await demo.call(`${demo.NODE}/GetStatus`)
        return demo.text(demo.nested(status)[9])";
    let version = check.script(Page::Main, version).await;
    check.expect("a unary call returns the node's answer", version == Ok(env!("CARGO_PKG_VERSION").into()), version);

    let stream = "const at = []
        let answer = ''
        const started = performance.now()
        let isOrdered = true
        await demo.ask('会议纪要🙂', (text) => {
          isOrdered &&= text.startsWith(answer)
          answer = text
          at.push(performance.now() - started)
        })
        return { answer, isOrdered, first: at[0], last: at.at(-1) }";
    let stream = check.script(Page::Main, stream).await.unwrap_or_default();
    let is_complete = stream["answer"] == "会议纪要🙂".repeat(8) && stream["isOrdered"] == true;
    check.expect("a stream arrives complete and in order", is_complete, &stream);
    let is_progressive = stream["first"].as_f64() < stream["last"].as_f64().map(|last| last / 4.0);
    check.expect("a stream arrives piece by piece", is_progressive, "");

    let cancel = "const stop = new AbortController()
        let count = 0
        const receive = () => { if (++count === 3) stop.abort() }
        const outcome = await demo.ask('abc', receive, stop.signal).catch(String)
        return [outcome, count]";
    let cancelled = check.script(Page::Main, cancel).await;
    check.expect("the page can cancel a stream", cancelled == Ok(json!(["Error: aborted", 3])), cancelled);
    let left = check.until(|check| check.count_events("conversation left") == 2).await;
    check.expect("cancelling reaches the node", left, "");
    check.until(|check| !check.node.is_answering()).await;

    let large = "const bytes = new Uint8Array(8 << 20)
        for (let at = 0; at < bytes.length; at += 1021) bytes[at] = at
        const started = performance.now()
        const { 1: back } = await demo.call('amai.v1.ObservationService/ListFrames', [[1, bytes]])
        const milliseconds = Math.round(performance.now() - started)
        return { same: back.length === bytes.length && back.every((byte, at) => byte === bytes[at]), milliseconds }";
    let large = check.script(Page::Main, large).await.unwrap_or_default();
    check.expect("8 MB go there and back unchanged", large["same"] == true, large);

    let burst = "let answer = ''
        const answered = demo.ask('abc', (text) => { answer = text })
        const load = (id) => new Promise((resolve, reject) => {
          const image = new Image()
          image.onload = () => resolve(image.naturalWidth)
          image.onerror = () => reject(new Error(id))
          image.src = demo.imageUrl(id)
        })
        const thirty = Array.from({ length: 30 }, (_, index) => index)
        const started = performance.now()
        const [widths] = await Promise.all([
          Promise.all(thirty.map((index) => load(`burst-${index}`))),
          Promise.all(thirty.map(() => demo.call(`${demo.NODE}/GetStatus`))),
        ])
        const milliseconds = Math.round(performance.now() - started)
        await answered
        return { images: widths.filter((width) => width === 64).length, milliseconds, answer: answer.length }";
    let burst = check.script(Page::Main, burst).await.unwrap_or_default();
    let is_complete = burst["images"] == 30 && burst["answer"] == 40;
    check.expect("30 pictures and 30 calls load beside a stream", is_complete, burst);

    let missing = "const response = await fetch(demo.imageUrl('missing'))
        return [response.status, response.headers.get('x-amai-image-unavailable')]";
    let missing = check.script(Page::Main, missing).await;
    check.expect("a missing picture says why", missing == Ok(json!([404, "expired"])), missing);

    let endless = "demo.ask('abc', () => {}).catch(() => {})";
    let _ = check.script(Page::Main, endless).await;
    let answering = check.until(|check| check.node.is_answering()).await;
    let closed = check.close(Page::Main).await;
    check.expect("closing the window destroys its web view", answering && closed, "");
    let ended = check.until(|check| check.count_events("conversation left") == 4).await;
    let active = check.app.state::<Bridge>().calls.active(Page::Main);
    check.expect("closing the window cancels its streams", ended && active == 0, active);
    closed_while_waiting(check).await;
}

/// 页面还在等一件要很久的事时关掉窗口：先藏着，等到结果才销毁。
async fn closed_while_waiting(check: &mut Check) {
    check.node.show_main();
    check.shown(Page::Main).await;
    let identify = "window.isFirst = true
        demo.call('amai.v1.PeopleService/IdentifyPeople').then(() => { window.isIdentified = true })";
    let _ = check.script(Page::Main, identify).await;
    let started = check.until(|check| check.has_event(0, "identifying people")).await;
    check.parts().pages.close(&check.app, Page::Main);
    let hidden =
        check.within(Duration::from_secs(2), async || check.seen(Page::Main).await.filter(|seen| !seen.is_visible));
    let hidden = hidden.await;
    check.expect("a window whose page waits for an answer is only hidden", started && hidden.is_some(), hidden);

    check.node.show_main();
    let shown = check.shown(Page::Main).await.is_some();
    let page = check.script(Page::Main, "return [window.isFirst, window.isIdentified ?? false]").await;
    check.expect("opened again it is the same page, still waiting", shown && page == Ok(json!([true, false])), page);

    let closed = check.close(Page::Main).await;
    let identified = check.has_event(0, "people identified");
    check.expect("it goes away once the page has its answer", closed && identified, (closed, identified));
}

pub(super) async fn confinement(check: &mut Check) {
    check.node.show_main();
    check.shown(Page::Main).await;

    let commands = "const granted = []
        for (const command of ['window|close', 'window|start_dragging', 'webview|create_webview_window', 'event|listen',
          'app|version', 'path|resolve_directory', 'menu|new', 'tray|new', 'image|new', 'resources|close', 'updater|check']) {
          const outcome = await demo.invoke(`plugin:${command}`, {}).then(() => 'worked', String)
          if (!/not allowed|not found/.test(outcome)) granted.push([command, outcome])
        }
        return granted";
    let granted = check.script(Page::Main, commands).await;
    check.expect("no command of the framework is granted to pages", granted == Ok(json!([])), granted);

    let denied = "return Promise.all(['amai.v1.SessionService/Login', 'amai.v1.IngestService/Submit', 'x/y']
        .map((path) => demo.call(path).then(() => 'worked', () => 'refused')))";
    let denied = check.script(Page::Main, denied).await;
    check.expect("methods that are not for pages are refused", denied == Ok(["refused"; 3].as_slice().into()), denied);

    // `example.invalid` 不存在，漏出去也到不了任何地方。
    let outside = "const blocked = new Set()
        document.addEventListener('securitypolicyviolation', (event) => blocked.add(event.effectiveDirective))
        const url = 'https://example.invalid/'
        const add = (name, attributes) => new Promise((resolve) => {
          const element = Object.assign(document.createElement(name), attributes)
          element.onload = () => resolve(name)
          element.onerror = () => resolve(null)
          document.head.append(element)
          setTimeout(resolve, 1000, null)
        })
        window.injected = false
        const reached = await Promise.all([
          fetch(url).then(() => 'fetch', () => null),
          add('img', { src: url }), add('script', { src: url }), add('iframe', { src: url }),
          add('link', { rel: 'stylesheet', href: url }), add('script', { textContent: 'window.injected = true' }),
        ])
        try { new WebSocket('wss://example.invalid/') } catch {}
        try { (0, eval)('window.injected = true') } catch {}
        await new Promise((resolve) => setTimeout(resolve, 200))
        return { reached: reached.filter((name) => name && name !== 'iframe'), injected: window.injected, blocked: [...blocked].sort() }";
    let outside = check.script(Page::Main, outside).await.unwrap_or_default();
    let blocked = |directive: &str| {
        outside["blocked"].as_array().is_some_and(|blocked| blocked.iter().any(|name| name == directive))
    };
    let is_blocked = ["connect-src", "img-src", "script-src-elem", "style-src-elem", "frame-src"].map(blocked);
    let is_confined = outside["reached"] == json!([]) && outside["injected"] == false && is_blocked == [true; 5];
    check.expect("the page can load nothing from outside and run nothing injected", is_confined, outside);

    let before = check.script(Page::Main, "return location.href").await;
    let _ = check.script(Page::Main, "location.href = 'https://example.invalid/'").await;
    pause(500).await;
    let after = check.script(Page::Main, "return location.href").await;
    check.expect("the page cannot navigate away", after.is_ok() && before == after, after);
    let opened = "return ['https://example.invalid/', 'settings.html'].map((url) => window.open(url) === null)";
    let opened = check.script(Page::Main, opened).await;
    let windows = check.app.webview_windows().len();
    check.expect("the page cannot open windows", opened == Ok(json!([true, true])) && windows == 1, (opened, windows));

    let permissions = "const asked = [
          'Notification' in window ? Notification.requestPermission() : 'absent',
          new Promise((resolve) => navigator.geolocation?.getCurrentPosition(() => resolve('granted'), () => resolve('denied'))),
        ]
        const limit = new Promise((resolve) => setTimeout(resolve, 1500, 'no answer'))
        return Promise.all(asked.map((answer) => Promise.race([answer, limit])))";
    let permissions = check.script(Page::Main, permissions).await.unwrap_or_default();
    let is_denied = permissions.as_array().is_some_and(|all| !all.is_empty() && all.iter().all(|one| one != "granted"));
    check.expect("the page gets no browser permission", is_denied, permissions);
}

pub(super) async fn windows(check: &mut Check) {
    let is_usable = check.on_main(|_| system::is_desktop_usable()).await;
    let english = Strings::of(Language::En);
    let sizes = "return [innerWidth, innerHeight]";

    check.node.show_main();
    let first = check.shown(Page::Main).await;
    let size = check.script(Page::Main, sizes).await;
    check.expect("the main window has its default size", size == Ok(json!([1100, 720])), size);
    if is_usable {
        let focused = check.until_focused(Page::Main).await;
        check.expect("opening a window brings the app to the front and gives it the keyboard", focused, "");
    }
    let minimum = check.on_main(|app| system::minimum_size(app, Page::Main)).await;
    check.expect("the main window cannot get smaller than its minimum", minimum == Some((760, 520)), minimum);
    #[cfg(target_os = "macos")]
    {
        let lights = check.on_main(|app| system::traffic_lights(app, Page::Main)).await;
        let is_aligned = lights.is_some_and(|(left, center, right)| left > 10.0 && center == 26.0 && right <= 78.0);
        check.expect("the traffic lights are centred on the page's title bar", is_aligned, lights);
        let has_dock_icon = check.on_main(|_| system::has_dock_icon()).await;
        check.expect("the app stays out of the Dock", !has_dock_icon, "");
    }

    if let Some(first) = first {
        let window = check.app.get_webview_window("main").expect("the main window is open");
        let _ = window.set_size(tauri::LogicalSize::new(900.0, 640.0));
        let _ = window.set_position(tauri::LogicalPosition::new(120.0, 160.0));
        pause(300).await;
        let moved = check.seen(Page::Main).await;
        check.close(Page::Main).await;
        check.node.show_main();
        check.shown(Page::Main).await;
        let again = check.seen(Page::Main).await;
        let place = |seen: &Option<Seen>| seen.as_ref().map(|seen| (seen.x, seen.y, seen.width, seen.height));
        let is_moved = place(&moved) != place(&Some(first));
        check.expect(
            "the main window comes back where it was",
            is_moved && place(&moved) == place(&again),
            (moved, again),
        );
    }
    #[cfg(windows)]
    if is_usable {
        popups(check).await;
    }

    let expected = [
        (Page::Settings, &english.window_settings, json!([620, 560])),
        (Page::Onboarding, &english.window_onboarding, json!([600, if cfg!(windows) { 610 } else { 560 }])),
    ];
    for (page, title, size) in expected {
        // 连着点几下只有一个窗口。
        for _ in 0..3 {
            check.parts().pages.open(&check.app, page);
        }
        let shown = check.shown(page).await;
        let actual = check.script(page, sizes).await;
        let has_title = shown.as_ref().is_some_and(|shown| shown.title == **title);
        check.expect("a fixed window has its size and title", has_title && actual == Ok(size), (page, shown, actual));
    }

    // 界面在一个窗口里改了偏好，这样告诉别的窗口。
    let listen = "new BroadcastChannel('check').onmessage = ({ data }) => { window.heard = data }";
    let _ = check.script(Page::Onboarding, listen).await;
    let _ = check.script(Page::Settings, "new BroadcastChannel('check').postMessage('changed')").await;
    let heard = check.within(Duration::from_secs(2), async || {
        (check.script(Page::Onboarding, "return window.heard ?? null").await == Ok("changed".into())).then_some(())
    });
    check.expect("a page can tell the pages in other windows", heard.await.is_some(), "");

    check.node.set_language(Language::Ja);
    let japanese = &Strings::of(Language::Ja).window_settings;
    let renamed = check.within(Duration::from_secs(2), async || {
        check.seen(Page::Settings).await.filter(|seen| seen.title == *japanese)
    });
    let renamed = renamed.await.is_some();
    check.expect("window titles follow the interface language at once", renamed, japanese);
    check.node.set_language(Language::En);

    let _ = check.script(Page::Settings, "window.close()").await;
    let closed = check.until(|check| !check.exists(Page::Settings)).await;
    check.expect("a page can close its own window", closed, "");
    check.close(Page::Onboarding).await;

    // 没有走完引导时，打开应用就是打开引导。
    check.node.change_status(|status| status.node.onboarding_required = true);
    check.on_main(open_main).await;
    let opened = check.shown(Page::Onboarding).await.is_some();
    check.expect("onboarding opens instead of the main window while it is needed", opened, "");
    let _ = check.script(Page::Onboarding, "document.querySelector('#finish').click()").await;
    let closed = check.until(|check| !check.exists(Page::Onboarding)).await;
    check.expect("onboarding closes when it is finished", closed, "");
}

/// 网页弹出的窗口由网页视图的进程创建。窗口清单要把它们算作这个应用的，它们才会同别的窗口一起被排除。
#[cfg(windows)]
async fn popups(check: &mut Check) {
    let place = "
        const elements = ['select', 'button'].map((name) => document.body.appendChild(document.createElement(name)));
        elements[0].append(...Array.from({ length: 12 }, (_, row) => new Option('Synthetic choice ' + row)));
        elements[1].title = 'A synthetic tooltip';
        return elements.map((element, row) => {
            const place = { position: 'fixed', left: '80px', top: 200 + 80 * row + 'px', width: '240px', height: '40px' };
            element.className = 'opens-a-window';
            Object.assign(element.style, { ...place, zIndex: '9' });
            const { x, y, width, height } = element.getBoundingClientRect();
            return [x + width / 2, y + height / 2].map((at) => Math.round(at * devicePixelRatio));
        })";
    let places = check.script(Page::Main, place).await.ok();
    let Some([list, button]) = places.and_then(|places| serde_json::from_value::<[(i32, i32); 2]>(places).ok()) else {
        return check.expect("the page has something that opens a window", false, "");
    };
    for (what, at, opens) in [
        ("a drop-down list belongs to the app", list, system::click_at as fn((i32, i32)) -> bool),
        ("a tooltip belongs to the app", button, system::hover),
    ] {
        let at = check.on_main(move |app| system::point_in(app, Page::Main, at)).await;
        let is_asked = at.is_some_and(opens);
        let count = check.within(Duration::from_secs(4), async || Some(system::popups()).filter(|count| *count > 0));
        let count = count.await;
        check.expect(what, is_asked && count.is_some(), (at, count));
        system::press_escape();
        check.until(|_| system::popups() == 0).await;
    }
    let _ = check.script(Page::Main, "document.querySelectorAll('.opens-a-window').forEach((it) => it.remove())").await;
}

pub(super) async fn crash(check: &mut Check) {
    check.node.show_main();
    check.shown(Page::Main).await;
    for round in 1..=3 {
        let _ = check.script(Page::Main, "window.isOld = true").await;
        let crashed = check.on_main(|app| system::crash(app, Page::Main)).await;
        let is_new = "return document.documentElement.dataset.ready === 'true' && !window.isOld";
        let recovered = check.within(Duration::from_secs(20), async || {
            (check.script(Page::Main, is_new).await == Ok(Value::Bool(true))).then_some(())
        });
        let recovered = recovered.await.is_some();
        check.expect("a page whose process died loads again", crashed && recovered, round);
    }
    check.on_main(|app| system::crash(app, Page::Main)).await;
    let gone = check.until(|check| !check.exists(Page::Main)).await;
    check.expect("a page that keeps crashing is given up", gone, "");
    check.node.show_main();
    let again = check.shown(Page::Main).await.is_some();
    check.expect("the window can be opened again after that", again, "");
    #[cfg(windows)]
    {
        let dumps = crate::webview2::crash_dumps(&crate::webview2::directory(&check.state_directory));
        let written = std::fs::read_dir(&dumps).map_or(0, Iterator::count);
        let gone = check.within(Duration::from_secs(20), async || (!dumps.exists()).then_some(())).await;
        check.expect("their memory dumps do not stay on the disk", gone.is_some(), written);
    }
}
