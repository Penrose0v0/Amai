//! 菜单栏（托盘）图标与它的菜单。显示什么由 [`model`] 算出来，这里交给系统。

#[cfg(target_os = "macos")]
#[path = "tray/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "tray/windows.rs"]
mod system;

pub mod model;

use std::sync::Mutex;

use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Wry};

use self::model::{Input, Row};
use crate::menu::{Command, Commands, label};
use crate::strings::Strings;

const ID: &str = "amai";

pub(crate) struct Tray {
    icon: TrayIcon,
    shown: Mutex<Option<Shown>>,
}

/// 现在显示着的。没有变化时不碰系统的菜单与图标。
#[derive(PartialEq)]
struct Shown {
    rows: Vec<Row>,
    look: Look,
    status: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Look {
    icon: model::Icon,
    /// 有新版本：图标换成醒目的颜色。
    has_update: bool,
    system: system::Look,
}

/// 换菜单的结果。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Rendered {
    Done,
    /// 菜单正开着，换掉它会让它突然消失：过一会儿再来。
    MenuOpen,
}

impl Tray {
    /// `badge` 是图标旁边的字，用来认出开发构建。
    pub fn new(
        app: &AppHandle,
        badge: Option<&str>,
        perform: impl Fn(&AppHandle, Command) + Send + Sync + 'static,
    ) -> tauri::Result<Self> {
        let mut builder = TrayIconBuilder::with_id(ID)
            // 用户拖动过的位置按名字记住。
            .autosave_name("Amai")
            .show_menu_on_left_click(cfg!(target_os = "macos"));
        if let Some(badge) = badge {
            builder = builder.title(badge);
        }
        if cfg!(windows) {
            // Windows 的习惯：左键打开应用，右键才是菜单。
            builder = builder.on_tray_icon_event(move |tray, event| {
                if let TrayIconEvent::Click {
                    button: MouseButton::Left, button_state: MouseButtonState::Up, ..
                } = event
                {
                    perform(tray.app_handle(), Command::OpenMain);
                }
            });
        }
        Ok(Self { icon: builder.build(app)?, shown: Mutex::new(None) })
    }

    /// 按现在的状态更新。只在主线程上调用。
    pub fn render(
        &self,
        app: &AppHandle,
        commands: &Commands,
        input: &Input,
        strings: &Strings,
    ) -> tauri::Result<Rendered> {
        let status = &input.status.node;
        let next = Shown {
            rows: model::rows(input, strings),
            look: Look {
                icon: model::icon(status),
                has_update: input.update.available.is_some(),
                system: system::Look::current(),
            },
            status: model::status_title(status, strings).to_owned(),
        };
        let mut shown = self.shown.lock().unwrap();
        if shown.as_ref() == Some(&next) {
            return Ok(Rendered::Done);
        }
        if shown.as_ref().is_none_or(|shown| shown.rows != next.rows) {
            if system::is_menu_open() {
                return Ok(Rendered::MenuOpen);
            }
            self.icon.set_menu(Some(menu(app, commands, &next.rows)?))?;
        }
        if shown.as_ref().is_none_or(|shown| shown.look != next.look || shown.status != next.status) {
            system::set_icon(&self.icon, next.look, &next.status)?;
        }
        *shown = Some(next);
        Ok(Rendered::Done)
    }
}

fn menu(app: &AppHandle, commands: &Commands, rows: &[Row]) -> tauri::Result<Menu<Wry>> {
    let menu = Menu::new(app)?;
    for row in rows {
        match row {
            Row::Text(text) => menu.append(&MenuItem::new(app, label(text), false, None::<&str>)?)?,
            Row::Item { title, command, enabled } => menu.append(&commands.item(app, title, *command, *enabled)?)?,
            Row::Separator => menu.append(&PredefinedMenuItem::separator(app)?)?,
        }
    }
    Ok(menu)
}
