use std::cell::Cell;
use std::path::PathBuf;

use block2::RcBlock;
use objc2::MainThreadMarker;
use objc2::rc::Retained;
use objc2_app_kit::{
    NSAlert, NSAlertFirstButtonReturn, NSAlertStyle, NSApplication, NSApplicationActivationPolicy, NSModalResponse,
    NSModalResponseOK, NSOpenPanel, NSWindow, NSWindowStyleMask,
};
use objc2_foundation::NSString;
use tokio::sync::oneshot::Sender;

use super::Question;
use crate::macos::{When, on_main_loop};

pub(super) fn confirm(question: Question, reply: Sender<bool>) {
    on_main_loop(When::Idle, move |main| {
        let alert = alert(main, NSAlertStyle::Warning, &question.title, &question.detail);
        alert.addButtonWithTitle(&NSString::from_str(&question.accept));
        // 第二个按钮：按 Esc 也算它，只在标题是系统认得的"取消"时才有，这里明确给上。
        let cancel = alert.addButtonWithTitle(&NSString::from_str(&question.cancel));
        cancel.setKeyEquivalent(&NSString::from_str("\u{1b}"));
        // 菜单栏应用不在前面，不切过来对话框会被别的窗口盖住。
        NSApplication::sharedApplication(main).activate();
        let _ = reply.send(alert.runModal() == NSAlertFirstButtonReturn);
    });
}

pub(super) fn report(title: String, detail: String) {
    on_main_loop(When::Idle, move |main| {
        let alert = alert(main, NSAlertStyle::Warning, &title, &detail);
        NSApplication::sharedApplication(main).activate();
        alert.runModal();
    });
}

pub(super) fn tell(title: &str, detail: &str) {
    let Some(main) = MainThreadMarker::new() else { return };
    let application = NSApplication::sharedApplication(main);
    // 不在程序坞里，但窗口可以到前面来：直接运行的程序缺省是不行的。
    application.setActivationPolicy(NSApplicationActivationPolicy::Accessory);
    let alert = alert(main, NSAlertStyle::Critical, title, detail);
    application.activate();
    alert.runModal();
}

/// 不加按钮时由系统给出一个"好"。
fn alert(main: MainThreadMarker, style: NSAlertStyle, title: &str, detail: &str) -> Retained<NSAlert> {
    let alert = NSAlert::new(main);
    alert.setAlertStyle(style);
    alert.setMessageText(&NSString::from_str(title));
    alert.setInformativeText(&NSString::from_str(detail));
    alert
}

pub(super) fn choose_folder(reply: Sender<Option<PathBuf>>) {
    on_main_loop(When::Idle, move |main| {
        let panel = NSOpenPanel::openPanel(main);
        panel.setCanChooseDirectories(true);
        panel.setCanChooseFiles(false);
        panel.setCanCreateDirectories(true);
        let reply = Cell::new(Some(reply));
        let chosen = panel.clone();
        let finished = RcBlock::new(move |response: NSModalResponse| {
            let folder = (response == NSModalResponseOK)
                .then(|| chosen.URL()?.path())
                .flatten()
                .map(|path| PathBuf::from(path.to_string()));
            if let Some(reply) = reply.take() {
                let _ = reply.send(folder);
            }
        });
        NSApplication::sharedApplication(main).activate();
        match front_window(main) {
            Some(window) => panel.beginSheetModalForWindow_completionHandler(&window, &finished),
            None => panel.beginWithCompletionHandler(&finished),
        }
    });
}

/// 正在用的窗口：选择框挂在它上面。面板没有标题栏，挂不上。
fn front_window(main: MainThreadMarker) -> Option<Retained<NSWindow>> {
    NSApplication::sharedApplication(main)
        .keyWindow()
        .filter(|window| window.styleMask().contains(NSWindowStyleMask::Titled) && window.attachedSheet().is_none())
}
