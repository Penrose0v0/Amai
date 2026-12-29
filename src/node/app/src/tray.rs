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
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Wry};

use self::model::{Input, Row};
use crate::menu::{Command, Commands, paragraph};
use crate::strings::Strings;

const ID: &str = "amai";

/// 图标本身由 Tauri 保管，用到时才取，见 [`ID`]：退出时由它收走，这里多留一份引用，Windows 的任务栏上就会剩下一个空的图标。
pub(crate) struct Tray {
    /// 应用的名字，见 [`model::description`]。
    name: String,
    /// 图标旁边的字，用来认出开发构建。Windows 的图标旁边不能有字。
    badge: Option<String>,
    perform: fn(&AppHandle, Command),
    /// 正显示着的。没有变化时不碰系统的菜单与图标。
    shown: Mutex<Option<Content>>,
}

/// 图标与菜单里的全部内容。
#[derive(PartialEq)]
pub(crate) struct Content {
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

impl Content {
    fn new(input: &Input, strings: &Strings) -> Self {
        let status = &input.status.node;
        Self {
            rows: model::rows(input, strings),
            look: Look {
                icon: model::icon(status),
                has_update: input.update.available.is_some(),
                system: system::Look::current(),
            },
            status: model::status_title(status, strings).to_owned(),
        }
    }
}

/// 换菜单的结果。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Shown {
    Done,
    /// 菜单正开着，换掉它会让它突然消失：过一会儿再来。
    MenuOpen,
}

impl Tray {
    pub fn new(
        app: &AppHandle,
        name: String,
        badge: Option<String>,
        perform: fn(&AppHandle, Command),
    ) -> tauri::Result<Self> {
        let tray = Self { name, badge, perform, shown: Mutex::new(None) };
        tray.add(app)?;
        Ok(tray)
    }

    /// 在菜单栏（任务栏）上加一个还没有样子的图标。
    fn add(&self, app: &AppHandle) -> tauri::Result<()> {
        let mut builder = TrayIconBuilder::with_id(ID)
            // 用户拖动过的位置按名字记住。
            .autosave_name("Amai")
            .show_menu_on_left_click(cfg!(target_os = "macos"));
        if let Some(badge) = &self.badge {
            builder = builder.title(badge);
        }
        if cfg!(windows) {
            let perform = self.perform;
            // Windows 的习惯：左键打开应用，右键才是菜单。
            builder = builder.on_tray_icon_event(move |tray, event| {
                if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } =
                    event
                {
                    perform(tray.app_handle(), Command::OpenMain);
                }
            });
        }
        let icon = builder.build(app)?;
        #[cfg(target_os = "macos")]
        system::open_menu_on_action(app, &icon)?;
        drop(icon);
        Ok(())
    }

    /// 按现在的状态应该显示什么；与正显示着的相同时为 `None`。
    pub fn changed(&self, input: &Input, strings: &Strings) -> Option<Content> {
        let next = Content::new(input, strings);
        (self.shown.lock().unwrap().as_ref() != Some(&next)).then_some(next)
    }

    /// 只在主线程上调用。
    pub fn show(&self, app: &AppHandle, commands: &Commands, next: Content) -> tauri::Result<Shown> {
        let mut shown = self.shown.lock().unwrap();
        let result = self.draw(app, commands, shown.as_ref(), &next);
        let result = if cfg!(windows) && result.is_err() {
            // 登录时任务栏可能正忙，图标没有加上去，之后怎么改都不会成功：换一个新的。
            *shown = None;
            drop(app.remove_tray_by_id(ID));
            self.add(app)?;
            self.draw(app, commands, None, &next)
        } else {
            result
        };
        if let Ok(Shown::Done) = result {
            *shown = Some(next);
        }
        result
    }

    /// 把 `shown` 换成 `next`，相同的部分不动。
    fn draw(
        &self,
        app: &AppHandle,
        commands: &Commands,
        shown: Option<&Content>,
        next: &Content,
    ) -> tauri::Result<Shown> {
        // 没有了就是应用正在退出。
        let Some(icon) = app.tray_by_id(ID) else { return Ok(Shown::Done) };
        if shown.is_none_or(|shown| shown.rows != next.rows) {
            if system::is_menu_open(&icon) {
                return Ok(Shown::MenuOpen);
            }
            icon.set_menu(Some(menu(app, commands, &next.rows)?))?;
        }
        if shown.is_none_or(|shown| shown.look != next.look || shown.status != next.status) {
            system::set_icon(&icon, next.look, model::description(&self.name, &next.status))?;
        }
        Ok(Shown::Done)
    }
}

fn menu(app: &AppHandle, commands: &Commands, rows: &[Row]) -> tauri::Result<Menu<Wry>> {
    let menu = Menu::new(app)?;
    for row in rows {
        match row {
            Row::Text(text) => {
                for line in paragraph(text) {
                    menu.append(&MenuItem::new(app, line, false, None::<&str>)?)?;
                }
            }
            Row::Item { title, command, enabled } => menu.append(&commands.item(app, title, *command, *enabled)?)?,
            Row::Separator => menu.append(&PredefinedMenuItem::separator(app)?)?,
        }
    }
    Ok(menu)
}
