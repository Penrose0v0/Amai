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
    pub fn item(
        &self,
        app: &AppHandle,
        title: &str,
        command: Command,
        enabled: bool,
    ) -> tauri::Result<MenuItem<Wry>> {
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

/// 菜单里只有一行，太长的截断。`&` 在菜单的文字里是助记键的记号，要写两个才显示出一个。
pub(crate) fn label(text: &str) -> String {
    const MAX_CHARS: usize = 120;
    let mut line = String::new();
    for word in text.split_whitespace() {
        if !line.is_empty() {
            line.push(' ');
        }
        line.push_str(word);
    }
    if line.chars().count() > MAX_CHARS {
        line = line.chars().take(MAX_CHARS - 1).chain(['…']).collect();
    }
    line.replace('&', "&&")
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
    use super::*;

    #[test]
    fn labels_are_one_short_line() {
        assert_eq!(label("Update to v0.6.0 failed: line a\nline b\tcolumn"), "Update to v0.6.0 failed: line a line b column");
        assert_eq!(label("Research & Notes"), "Research && Notes");
        let long = label(&"记".repeat(500));
        assert_eq!(long.chars().count(), 120);
        assert!(long.ends_with('…'));
    }
}
