//! 一个合成的应用，控件树与选区的检查只读它。
//!
//! 窗口几乎透明、不接收鼠标、不会被截到，应用也不激活，不打断正在使用电脑的人。只有 `show` 命令例外：检查"复制"要求它是
//! 前台应用，由用户点一下窗口。
//!
//! 标准输入上一行一个命令，做完后在标准输出上回一行；输入结束时退出。

use std::cell::{Cell, OnceCell};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use block2::RcBlock;
use dispatch2::{DispatchQueue, DispatchTime};
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, NSObjectProtocol, ProtocolObject, Sel};
use objc2::{ClassType, DefinedClass, MainThreadMarker, MainThreadOnly, define_class, msg_send, sel};
use objc2_app_kit::{
    NSApplication, NSApplicationActivationPolicy, NSBackingStoreType, NSButton, NSComboBox, NSMenu, NSMenuItem,
    NSPasteboard, NSPasteboardTypeString, NSResponder, NSScrollView, NSSearchField, NSSecureTextField, NSTableColumn,
    NSTableView, NSTableViewDataSource, NSTextField, NSTextView, NSView, NSWindow, NSWindowAnimationBehavior,
    NSWindowSharingType, NSWindowStyleMask,
};
use objc2_foundation::{NSError, NSInteger, NSObject, NSPoint, NSRange, NSRect, NSSize, NSString};
use objc2_web_kit::{WKWebView, WKWebViewConfiguration, WKWebsiteDataStore};

pub const TITLE: &str = "Amai synthetic controls";
/// 位置与大小完全相同的两个窗口。
pub const TWIN_TITLES: [&str; 2] = ["Amai synthetic twin A", "Amai synthetic twin B"];
pub const LABEL: &str = "synthetic label";
pub const FIELD: &str = "field text";
pub const SEARCH: &str = "search text";
pub const COMBO: &str = "combo text";
/// 密码框里的内容，不是真的密码。读取的结果里不应当有它。
pub const SECRET: &str = "synthetic-not-a-secret";
pub const CHECKBOX: &str = "synthetic checkbox";
pub const LINE_COUNT: usize = 500;
pub const ROW_COUNT: usize = 5000;
/// `focus field` 与 `focus text` 选中的文字。
pub const SELECTED_IN_FIELD: &str = "field";
pub const SELECTED_IN_TEXT: &str = "line 3";
/// 自绘的编辑器复制出来的文字。
pub const COPIED: &str = "text copied by the synthetic editor";

/// `page` 命令打开的网页里的内容：元素的 id 与其中的文字。
pub const WEB_TEXTS: [(&str, &str); 4] = [
    ("paragraph", "web paragraph 网页里的文字"),
    ("textarea", "web textarea text"),
    ("editable", "web editable text"),
    ("password", SECRET),
];

/// 窗口左半边放单个的控件，右半边放表格与网页。
pub const SIZE: (f64, f64) = (640.0, 480.0);
const TABLE_LEFT: f64 = 340.0;

pub fn line(index: usize) -> String {
    format!("line {index}")
}

pub fn row(index: usize) -> String {
    format!("row {index}")
}

/// `ready` 之后依次是三个窗口的编号，与密码框的位置（全局坐标：主屏左上为原点）。
pub fn run() {
    let mtm = MainThreadMarker::new().expect("main thread");
    // SAFETY: 第一个取用共用实例的类决定它是什么类；没有额外的参数。
    let app: Retained<FixtureApplication> = unsafe { msg_send![FixtureApplication::class(), sharedApplication] };
    app.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
    app.setMainMenu(Some(&menu_bar(mtm)));
    let stage = Stage::new(mtm);
    let numbers = [&stage.window, &stage.twins[0], &stage.twins[1]].map(|window| window.windowNumber().to_string());
    let frame = global_frame(mtm, &stage.secure);
    println!(
        "ready {} {} {} {} {}",
        numbers.join(" "),
        frame.origin.x,
        frame.origin.y,
        frame.size.width,
        frame.size.height
    );
    STAGE.with(|slot| assert!(slot.set(stage).is_ok(), "one stage"));

    std::thread::spawn(|| {
        for command in std::io::stdin().lines().map_while(Result::ok) {
            DispatchQueue::main()
                .exec_async(move || STAGE.with(|stage| stage.get().expect("a stage").perform(&command)));
        }
        std::process::exit(0);
    });
    app.run();
}

thread_local! {
    static STAGE: OnceCell<Stage> = const { OnceCell::new() };
}

// MARK: 应用

static ROLE_READS: AtomicU32 = AtomicU32::new(0);
static MANUAL_ACCESSIBILITY: AtomicU32 = AtomicU32::new(0);
static ENHANCED_INTERFACE: AtomicU32 = AtomicU32::new(0);

define_class!(
    /// Chromium 与 Electron 就在这两个方法里得知有辅助技术在场，从而打开辅助功能模式。这里只计数。
    // SAFETY: NSApplication 可以继承；没有实例变量，没有实现 `Drop`。
    #[unsafe(super(NSApplication))]
    #[thread_kind = MainThreadOnly]
    struct FixtureApplication;

    impl FixtureApplication {
        #[unsafe(method_id(accessibilityRole))]
        fn accessibility_role(&self) -> Option<Retained<NSString>> {
            ROLE_READS.fetch_add(1, Ordering::Relaxed);
            // SAFETY: 交给父类，签名相同。
            unsafe { msg_send![super(self), accessibilityRole] }
        }

        #[unsafe(method(accessibilitySetValue:forAttribute:))]
        fn set_accessibility_value(&self, value: Option<&AnyObject>, attribute: &NSString) {
            match &*attribute.to_string() {
                "AXManualAccessibility" => MANUAL_ACCESSIBILITY.fetch_add(1, Ordering::Relaxed),
                "AXEnhancedUserInterface" => ENHANCED_INTERFACE.fetch_add(1, Ordering::Relaxed),
                _ => 0,
            };
            // SAFETY: 同上。
            unsafe { msg_send![super(self), accessibilitySetValue: value, forAttribute: attribute] }
        }
    }
);

fn menu_bar(mtm: MainThreadMarker) -> Retained<NSMenu> {
    let bar = NSMenu::new(mtm);
    // 第一个是应用自己的菜单。
    bar.addItem(&menu(mtm, "Fixture", &[("Quit", sel!(terminate:), "q")]));
    let edit = [("Cut", sel!(cut:), "x"), ("Copy", sel!(copy:), "c"), ("Paste", sel!(paste:), "v")];
    bar.addItem(&menu(mtm, "Edit", &edit));
    bar
}

fn menu(mtm: MainThreadMarker, title: &str, items: &[(&str, Sel, &str)]) -> Retained<NSMenuItem> {
    let menu = NSMenu::initWithTitle(NSMenu::alloc(mtm), &NSString::from_str(title));
    for (title, action, key) in items {
        let (title, key) = (NSString::from_str(title), NSString::from_str(key));
        // SAFETY: 都是系统定义的动作。
        unsafe { menu.addItemWithTitle_action_keyEquivalent(&title, Some(*action), &key) };
    }
    let heading = NSMenuItem::new(mtm);
    heading.setSubmenu(Some(&menu));
    heading
}

// MARK: 窗口

struct Stage {
    window: Retained<NSWindow>,
    twins: [Retained<NSWindow>; 2],
    field: Retained<NSTextField>,
    empty: Retained<NSTextField>,
    secure: Retained<NSSecureTextField>,
    text: Retained<NSTextView>,
    editor: Retained<Editor>,
    page: OnceCell<Retained<WKWebView>>,
    /// 表格不持有它的数据来源。
    _rows: Retained<Rows>,
}

impl Stage {
    fn new(mtm: MainThreadMarker) -> Self {
        let string = NSString::from_str;
        let window = window(mtm, TITLE, rect(40.0, 40.0, SIZE.0, SIZE.1));
        let twins = TWIN_TITLES.map(|title| {
            let twin = self::window(mtm, title, rect(120.0, 120.0, 300.0, 200.0));
            let label = NSTextField::labelWithString(&string(title), mtm);
            add(&twin, &label, rect(20.0, 20.0, 200.0, 20.0));
            twin.orderFrontRegardless();
            twin
        });

        let label = NSTextField::labelWithString(&string(LABEL), mtm);
        add(&window, &label, rect(20.0, 440.0, 280.0, 20.0));
        let field = NSTextField::textFieldWithString(&string(FIELD), mtm);
        add(&window, &field, rect(20.0, 410.0, 280.0, 24.0));
        let empty = NSTextField::textFieldWithString(&string(""), mtm);
        add(&window, &empty, rect(20.0, 380.0, 280.0, 24.0));
        let search = NSSearchField::new(mtm);
        search.setStringValue(&string(SEARCH));
        add(&window, &search, rect(20.0, 350.0, 280.0, 24.0));
        let combo = NSComboBox::new(mtm);
        combo.setStringValue(&string(COMBO));
        add(&window, &combo, rect(20.0, 320.0, 280.0, 26.0));
        let secure = NSSecureTextField::new(mtm);
        secure.setStringValue(&string(SECRET));
        add(&window, &secure, rect(20.0, 290.0, 280.0, 24.0));
        // SAFETY: 没有目标与动作。
        let checkbox = unsafe { NSButton::checkboxWithTitle_target_action(&string(CHECKBOX), None, None, mtm) };
        add(&window, &checkbox, rect(20.0, 260.0, 280.0, 24.0));

        let text = NSTextView::initWithFrame(NSTextView::alloc(mtm), rect(0.0, 0.0, 280.0, 100.0));
        text.setVerticallyResizable(true);
        text.setString(&string(&(0..LINE_COUNT).map(line).collect::<Vec<_>>().join("\n")));
        add(&window, &scrolling(mtm, &text), rect(20.0, 140.0, 280.0, 100.0));
        let editor = Editor::alloc(mtm).set_ivars(Cell::new(CopyStyle::Now));
        // SAFETY: 父类的指定初始化方法。
        let editor: Retained<Editor> = unsafe { msg_send![super(editor), initWithFrame: rect(0.0, 0.0, 1.0, 1.0)] };
        add(&window, &editor, rect(20.0, 20.0, 280.0, 100.0));

        let rows: Retained<Rows> = {
            let rows = Rows::alloc(mtm).set_ivars(());
            // SAFETY: 父类的指定初始化方法。
            unsafe { msg_send![super(rows), init] }
        };
        let table = NSTableView::new(mtm);
        let column = NSTableColumn::initWithIdentifier(NSTableColumn::alloc(mtm), &string("rows"));
        column.setWidth(200.0);
        table.addTableColumn(&column);
        table.setHeaderView(None);
        // SAFETY: `rows` 与表格一起保存在 `Stage` 里，一直存在。
        unsafe { table.setDataSource(Some(ProtocolObject::from_ref(&*rows))) };
        add(&window, &scrolling(mtm, &table), rect(TABLE_LEFT, 140.0, 280.0, 300.0));
        table.reloadData();

        window.orderFrontRegardless();
        Self { window, twins, field, empty, secure, text, editor, page: OnceCell::new(), _rows: rows }
    }

    fn perform(&self, command: &str) {
        let (name, argument) = command.split_once(' ').unwrap_or((command, ""));
        match name {
            "focus" => self.focus(argument),
            "page" => {
                let page = self.page.get_or_init(|| web_page(self.window.mtm()));
                add(&self.window, page, rect(TABLE_LEFT, 20.0, 280.0, 110.0));
            }
            // 选好之后才回答。
            "select" => return self.select_in_page(argument),
            "scroll" => {
                let location = if argument == "end" { self.text.string().length() } else { 0 };
                self.text.scrollRangeToVisible(NSRange::new(location, 0));
            }
            "rename" => self.twins[1].setTitle(&NSString::from_str(argument)),
            "copy" => self.editor.ivars().set(CopyStyle::named(argument)),
            "show" => self.show(),
            "signals" => {
                let counts = [&ROLE_READS, &MANUAL_ACCESSIBILITY, &ENHANCED_INTERFACE];
                let [role, manual, enhanced] = counts.map(|count| count.load(Ordering::Relaxed));
                return println!("{role} {manual} {enhanced}");
            }
            // 先回答再卡住，读的一方在这期间开始读。
            "block" => {
                println!("done");
                return std::thread::sleep(Duration::from_millis(argument.parse().expect("milliseconds")));
            }
            _ => panic!("unknown command: {name}"),
        }
        println!("done");
    }

    /// 把键盘焦点交给一个控件，并选中其中的文字。
    fn focus(&self, name: &str) {
        let responder: Option<&NSResponder> = match name {
            "field" => Some(&self.field),
            "empty" => Some(&self.empty),
            "secure" => Some(&self.secure),
            "text" => Some(&self.text),
            "editor" => Some(&self.editor),
            "nothing" => None,
            _ => panic!("unknown control: {name}"),
        };
        assert!(self.window.makeFirstResponder(responder), "the control accepts the focus");
        let select = |field: &NSTextField, length| {
            field.currentEditor().expect("a field editor").setSelectedRange(NSRange::new(0, length));
        };
        match name {
            "field" => select(&self.field, SELECTED_IN_FIELD.len()),
            "secure" => select(&self.secure, SECRET.len()),
            "text" => {
                let text = self.text.string().to_string();
                let start = text.find(SELECTED_IN_TEXT).expect("the line is there");
                self.text.setSelectedRange(NSRange::new(start, SELECTED_IN_TEXT.len()));
            }
            _ => {}
        }
    }

    /// 把键盘焦点交给网页里的一个元素，并选中其中的文字；回答是网页自己报告的选中的文字。
    fn select_in_page(&self, id: &str) {
        let page = self.page.get().expect("the page is open");
        assert!(self.window.makeFirstResponder(Some(page)), "the page accepts the focus");
        let script = format!(
            "(element => {{ document.activeElement?.blur(); element.focus(); \
             if (element.select) {{ element.select(); return element.value; }} \
             getSelection().selectAllChildren(element); return getSelection().toString(); }})\
             (document.getElementById('{id}'))"
        );
        let answer = RcBlock::new(|result: *mut AnyObject, _error: *mut NSError| {
            // SAFETY: 结果为空，或在回调期间有效。
            let text = unsafe { result.as_ref() }.and_then(|result| result.downcast_ref::<NSString>());
            println!("{}", text.map_or("failed".into(), ToString::to_string));
        });
        // SAFETY: 回调的参数类型相符。
        unsafe { page.evaluateJavaScript_completionHandler(&NSString::from_str(&script), Some(&answer)) };
    }

    /// 变成看得见、点得到的普通应用。能不能直接来到前台由系统决定。
    fn show(&self) {
        let app = NSApplication::sharedApplication(self.window.mtm());
        app.setActivationPolicy(NSApplicationActivationPolicy::Regular);
        self.window.setAlphaValue(1.0);
        self.window.setIgnoresMouseEvents(false);
        self.window.makeKeyAndOrderFront(None);
        app.activate();
    }
}

fn window(mtm: MainThreadMarker, title: &str, frame: NSRect) -> Retained<NSWindow> {
    // SAFETY: 参数有效；引用计数由 `Retained` 管理，所以关掉关闭时的自动释放。
    let window = unsafe {
        let window = NSWindow::initWithContentRect_styleMask_backing_defer(
            NSWindow::alloc(mtm),
            frame,
            NSWindowStyleMask::Titled | NSWindowStyleMask::Closable,
            NSBackingStoreType::Buffered,
            false,
        );
        window.setReleasedWhenClosed(false);
        window
    };
    window.setTitle(&NSString::from_str(title));
    window.setAnimationBehavior(NSWindowAnimationBehavior::None);
    window.setAlphaValue(0.02);
    window.setSharingType(NSWindowSharingType::None);
    window.setIgnoresMouseEvents(true);
    window
}

fn web_page(mtm: MainThreadMarker) -> Retained<WKWebView> {
    let [paragraph, textarea, editable, password] = WEB_TEXTS.map(|(_, text)| text);
    let page = format!(
        "<!doctype html><meta charset=utf-8><title>synthetic page</title><style>* {{ margin: 0; font-size: 12px }}</style>\
         <p id=paragraph>{paragraph}</p><textarea id=textarea rows=1>{textarea}</textarea>\
         <div id=editable contenteditable>{editable}</div><input id=password type=password value='{password}'>"
    );
    // SAFETY: 在主线程上创建；不落盘的数据仓库，不在用户的资料库里留下文件。
    unsafe {
        let configuration = WKWebViewConfiguration::new(mtm);
        configuration.setWebsiteDataStore(&WKWebsiteDataStore::nonPersistentDataStore(mtm));
        let frame = rect(0.0, 0.0, 1.0, 1.0);
        let web = WKWebView::initWithFrame_configuration(WKWebView::alloc(mtm), frame, &configuration);
        web.loadHTMLString_baseURL(&NSString::from_str(&page), None);
        web
    }
}

fn add(window: &NSWindow, view: &NSView, frame: NSRect) {
    view.setFrame(frame);
    window.contentView().expect("a content view").addSubview(view);
}

fn scrolling(mtm: MainThreadMarker, document: &NSView) -> Retained<NSScrollView> {
    let scroll = NSScrollView::new(mtm);
    scroll.setHasVerticalScroller(true);
    scroll.setDocumentView(Some(document));
    scroll
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> NSRect {
    NSRect::new(NSPoint::new(x, y), NSSize::new(width, height))
}

/// AppKit 的原点在主屏左下，控件树与窗口清单的在左上。
fn global_frame(mtm: MainThreadMarker, view: &NSView) -> NSRect {
    let window = view.window().expect("the view is in a window");
    let frame = window.convertRectToScreen(view.convertRect_toView(view.bounds(), None));
    let primary = objc2_app_kit::NSScreen::screens(mtm).firstObject().expect("a screen").frame();
    rect(frame.origin.x, primary.size.height - frame.origin.y - frame.size.height, frame.size.width, frame.size.height)
}

// MARK: 表格与自绘的编辑器

define_class!(
    // SAFETY: NSObject 可以继承；没有实现 `Drop`。
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    struct Rows;

    // SAFETY: 没有额外的要求。
    unsafe impl NSObjectProtocol for Rows {}

    // SAFETY: 两个方法的签名与协议相符。
    unsafe impl NSTableViewDataSource for Rows {
        #[unsafe(method(numberOfRowsInTableView:))]
        fn row_count(&self, _table: &NSTableView) -> NSInteger {
            ROW_COUNT as NSInteger
        }

        #[unsafe(method_id(tableView:objectValueForTableColumn:row:))]
        fn value(
            &self,
            _table: &NSTableView,
            _column: Option<&NSTableColumn>,
            index: NSInteger,
        ) -> Option<Retained<AnyObject>> {
            Some(NSString::from_str(&row(index as usize)).into())
        }
    }
);

/// 自绘的编辑器怎样响应"拷贝"。
#[derive(Clone, Copy)]
enum CopyStyle {
    Now,
    /// 过了读取方愿意等的时限才放上剪贴板。
    Late,
    Never,
}

impl CopyStyle {
    fn named(name: &str) -> Self {
        match name {
            "now" => Self::Now,
            "late" => Self::Late,
            "never" => Self::Never,
            _ => panic!("unknown copy style: {name}"),
        }
    }
}

define_class!(
    /// 拿得到键盘焦点，也能复制，但控件树里看不出它有选区。
    // SAFETY: NSView 可以继承；没有实现 `Drop`。
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[ivars = Cell<CopyStyle>]
    struct Editor;

    impl Editor {
        #[unsafe(method(acceptsFirstResponder))]
        fn accepts_first_responder(&self) -> bool {
            true
        }

        #[unsafe(method(copy:))]
        fn copy_selection(&self, _sender: Option<&AnyObject>) {
            match self.ivars().get() {
                CopyStyle::Now => put_on_clipboard(),
                CopyStyle::Late => {
                    let when = DispatchTime::try_from(Duration::from_millis(700)).expect("a short delay");
                    DispatchQueue::main().after(when, put_on_clipboard).expect("scheduling the copy");
                }
                CopyStyle::Never => {}
            }
        }
    }
);

fn put_on_clipboard() {
    let clipboard = NSPasteboard::generalPasteboard();
    clipboard.clearContents();
    // SAFETY: 读取系统提供的常量。
    let text = unsafe { NSPasteboardTypeString };
    assert!(clipboard.setString_forType(&NSString::from_str(COPIED), text), "the clipboard is writable");
}
