//! 菜单项与点它要做的事。菜单栏（托盘）的菜单与 macOS 的主菜单共用。

use std::collections::HashMap;
use std::sync::Mutex;

use amai_contract::node as pb;
use tauri::menu::{MenuId, MenuItem};
use tauri::{AppHandle, Wry};

/// 点一项菜单要做的事。
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Command {
    SetRecording(bool),
    OpenMain,
    Ask,
    OpenSettings(pb::SettingsPage),
    ContinueSetup,
    GrantScreenRecording,
    RevealConfig,
    OpenDownloads,
    InstallUpdate,
    DismissUpdateFailure,
    Relaunch,
    Quit,
}

/// 菜单项的编号对应的命令。只增不减：菜单打开着的时候内容可能已经更新，点的还是原来那一项。
#[derive(Default)]
pub(crate) struct Commands(Mutex<HashMap<String, Command>>);

impl Commands {
    pub fn item(&self, app: &AppHandle, title: &str, command: Command, enabled: bool) -> tauri::Result<MenuItem<Wry>> {
        let id = format!("{command:?}");
        self.0.lock().unwrap().insert(id.clone(), command);
        MenuItem::with_id(app, id, label(title), enabled, shortcut(command))
    }

    pub fn get(&self, id: &MenuId) -> Option<Command> {
        self.0.lock().unwrap().get(id.as_ref()).copied()
    }
}

/// macOS 的习惯是在菜单里写出快捷键；Windows 的托盘菜单不写，那里它们也不起作用。
fn shortcut(command: Command) -> Option<&'static str> {
    match command {
        Command::OpenSettings(pb::SettingsPage::Unspecified) if cfg!(target_os = "macos") => Some("Command+,"),
        Command::Quit if cfg!(target_os = "macos") => Some("Command+Q"),
        _ => None,
    }
}

/// 菜单里只有一行，太长的截断。
fn label(text: &str) -> String {
    const MAX_CHARS: usize = 120;
    let mut line = one_line(text);
    if line.chars().count() > MAX_CHARS {
        line = line.chars().take(MAX_CHARS - 1).chain(['…']).collect();
    }
    escape(&line)
}

/// 说明分成几行，每行是一项。菜单自己不折行，一项写不下的由系统截断，而该怎么办往往在最后一句。
pub(crate) fn paragraph(text: &str) -> Vec<String> {
    /// 全角的字算两列。
    const MAX_COLUMNS: usize = 80;
    /// 我们自己的说明都在四行以内，更长的是别的程序给出的。
    const MAX_LINES: usize = 5;
    /// 接着的几行与「⚠︎」后面的字对齐。
    const INDENT: &str = "\u{2003} ";

    let columns = |text: &str| text.chars().map(|c| if is_wide(c) { 2 } else { 1 }).sum::<usize>();
    let mut lines = Vec::new();
    let (mut line, mut used) = (String::new(), 0);
    for piece in pieces(&one_line(text)) {
        if used > 0 && used + columns(piece.trim_end()) > MAX_COLUMNS {
            lines.push(std::mem::replace(&mut line, INDENT.into()));
            used = 0;
        }
        line.push_str(piece);
        used += columns(piece);
    }
    lines.push(line);
    if lines.len() > MAX_LINES {
        lines.truncate(MAX_LINES);
        lines[MAX_LINES - 1].push('…');
    }
    lines.iter().map(|line| escape(line.trim_end())).collect()
}

/// 不能再拆开的小段：西文的一个词（带着后面的空格），中日文的一个字（带着不能放在行首、行尾的标点）。
fn pieces(text: &str) -> Vec<&str> {
    const NOT_FIRST: &str = "。、，．：；？！）」』】〉》”’…・ー々";
    const NOT_LAST: &str = "（「『【〈《“‘";
    let mut pieces = Vec::new();
    let mut start = 0;
    let mut before = None;
    for (at, c) in text.char_indices() {
        let can_break = before.is_some_and(|before| {
            before == ' ' || (is_wide(before) || is_wide(c)) && !NOT_LAST.contains(before) && !NOT_FIRST.contains(c)
        });
        if can_break && c != ' ' {
            pieces.push(&text[start..at]);
            start = at;
        }
        before = Some(c);
    }
    pieces.push(&text[start..]);
    pieces
}

/// 中日文的字与全角的标点。
fn is_wide(c: char) -> bool {
    ('\u{2E80}'..='\u{9FFF}').contains(&c) || ('\u{FF01}'..='\u{FF60}').contains(&c)
}

fn one_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// `&` 在菜单的文字里是助记键的记号，要写两个才显示出一个。
fn escape(text: &str) -> String {
    text.replace('&', "&&")
}

#[cfg(target_os = "macos")]
pub(crate) use main_menu::set_main_menu;

/// 主菜单。菜单栏应用不显示它，但拷贝、粘贴、关闭窗口这些快捷键要靠它才起作用。
#[cfg(target_os = "macos")]
mod main_menu {
    use amai_contract::node::SettingsPage;
    use tauri::menu::{Menu, PredefinedMenuItem as Standard, Submenu};
    use tauri::{AppHandle, Wry};

    use super::{Command, Commands};
    use crate::strings::Strings;

    pub(crate) fn set_main_menu(
        app: &AppHandle,
        commands: &Commands,
        name: &str,
        strings: &Strings,
    ) -> tauri::Result<()> {
        let line = || Standard::separator(app);
        let app_menu = Submenu::with_items(
            app,
            name,
            true,
            &[
                &Standard::about(app, Some(&strings.menu_about), None)?,
                &line()?,
                &commands.item(app, &strings.settings, Command::OpenSettings(SettingsPage::Unspecified), true)?,
                &line()?,
                &Standard::hide(app, Some(&strings.menu_hide))?,
                &Standard::hide_others(app, Some(&strings.menu_hide_others))?,
                &Standard::show_all(app, Some(&strings.menu_show_all))?,
                &line()?,
                &commands.item(app, &strings.quit, Command::Quit, true)?,
            ],
        )?;
        let edit = Submenu::with_items(
            app,
            &strings.menu_edit,
            true,
            &[
                &Standard::undo(app, Some(&strings.menu_undo))?,
                &Standard::redo(app, Some(&strings.menu_redo))?,
                &line()?,
                &Standard::cut(app, Some(&strings.menu_cut))?,
                &Standard::copy(app, Some(&strings.menu_copy))?,
                &Standard::paste(app, Some(&strings.menu_paste))?,
                &Standard::select_all(app, Some(&strings.menu_select_all))?,
            ],
        )?;
        let window = Submenu::with_items(
            app,
            &strings.menu_window,
            true,
            &[
                &Standard::minimize(app, Some(&strings.menu_minimize))?,
                &Standard::maximize(app, Some(&strings.menu_zoom))?,
                &line()?,
                &Standard::close_window(app, Some(&strings.menu_close))?,
            ],
        )?;
        let menu: Menu<Wry> = Menu::with_items(app, &[&app_menu, &edit, &window])?;
        app.set_menu(menu)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use amai_node_core::config::Language;

    use super::*;
    use crate::strings::Strings;

    #[test]
    fn labels_are_one_short_line() {
        assert_eq!(
            label("Update to v0.6.0 failed: line a\nline b\tcolumn"),
            "Update to v0.6.0 failed: line a line b column"
        );
        assert_eq!(label("Research & Notes"), "Research && Notes");
        let long = label(&"记".repeat(500));
        assert_eq!(long.chars().count(), 120);
        assert!(long.ends_with('…'));
    }

    #[test]
    fn long_messages_take_several_lines() {
        assert_eq!(paragraph("Amai is paused"), ["Amai is paused"]);
        assert_eq!(
            paragraph(
                "⚠︎ Can't connect to Amai Hub. The main database is in use by another program (another Amai or an \
                 external MCP client). Quit it, then restart Amai."
            ),
            [
                "⚠︎ Can't connect to Amai Hub. The main database is in use by another program",
                "\u{2003} (another Amai or an external MCP client). Quit it, then restart Amai.",
            ]
        );
        assert_eq!(
            paragraph(
                "⚠︎ 这台 Mac 上有 Amai v0.2 的记忆还没有迁移。这个版本不再包含迁移工具：请先安装 Amai v0.3，打开它完成迁移，然后再升级。"
            ),
            [
                "⚠︎ 这台 Mac 上有 Amai v0.2 的记忆还没有迁移。这个版本不再包含迁移工具：请先安装",
                "\u{2003} Amai v0.3，打开它完成迁移，然后再升级。",
            ]
        );
        // 标点不放在行首，左括号与左引号不放在行尾。
        assert_eq!(paragraph(&format!("{}。完", "记".repeat(40))), [&"记".repeat(39), "\u{2003} 记。完"]);
        assert_eq!(paragraph(&format!("{}「完」", "记".repeat(39))), [&"记".repeat(39), "\u{2003} 「完」"]);
        assert_eq!(paragraph("Research & Notes"), ["Research && Notes"]);
        let endless = paragraph(&"word ".repeat(500));
        assert_eq!(endless.len(), 5);
        assert!(endless[4].ends_with('…'));
    }

    #[test]
    fn our_longest_message_is_shown_in_full() {
        for language in [Language::En, Language::ZhHans, Language::Ja] {
            let message = &Strings::of(language).hub_legacy_data;
            let lines = paragraph(message);
            assert!(lines.len() <= 4 && message.ends_with(lines.last().unwrap().trim_start()), "{lines:?}");
        }
    }
}
