//! 另一个应用：一个能打字的窗口。检查靠它知道，面板出现时键盘是不是离开了它、收起之后有没有回来，快捷键被别人占着时会怎样。
//!
//! 焦点或文字变化时向标准输出写一行 JSON（[`Seen`]）；从标准输入读命令，一行一个。标准输入关闭时退出，所以检查中途失败也不会
//! 留下它。

#[cfg(target_os = "macos")]
#[path = "bystander/macos.rs"]
mod system;
#[cfg(windows)]
#[path = "bystander/windows.rs"]
mod system;

use std::cell::RefCell;
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, Command, ExitCode, Stdio};
use std::sync::mpsc::{Receiver, TryRecvError, channel};
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};

use crate::hot_key::{Combination, HotKeys};

pub(super) const TITLE: &str = "Amai shell check: another app";
/// 占满屏幕时重复写的一行。
const FILLER: &str =
    "The quick brown fox jumps over the lazy dog. 敏捷的棕色狐狸跳过懒狗。素早い茶色の狐。 0123456789  ";

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Seen {
    /// 键盘在它的窗口里。
    pub has_keyboard: bool,
    pub text: String,
    /// 占住了要求的快捷键。
    pub holds_hot_key: bool,
}

// MARK: 这一边：另一个进程

pub(super) fn run() -> ExitCode {
    let (send, commands) = channel();
    std::thread::spawn(move || {
        for line in std::io::stdin().lines().map_while(Result::ok) {
            let _ = send.send(line);
        }
    });
    system::run(Bystander { commands, seen: RefCell::default(), hot_keys: RefCell::default() })
}

struct Bystander {
    commands: Receiver<String>,
    seen: RefCell<Option<Seen>>,
    hot_keys: RefCell<Option<HotKeys>>,
}

/// 命令里要由系统做的。
enum Act {
    Activate,
    Clear,
    /// 占满屏幕，写满合成的文字：看面板的材质与候选窗口时垫在下面。
    Cover,
    /// 进入或离开全屏。
    #[cfg(target_os = "macos")]
    FullScreen,
    Leave,
}

impl Bystander {
    /// 隔一小会儿在主线程上调用一次。
    fn tick(&self, act: impl Fn(Act), has_keyboard: bool, text: String) {
        loop {
            match self.commands.try_recv().as_deref() {
                Ok("activate") => act(Act::Activate),
                Ok("clear") => act(Act::Clear),
                Ok("cover") => act(Act::Cover),
                #[cfg(target_os = "macos")]
                Ok("full-screen") => act(Act::FullScreen),
                Ok(command) => {
                    if let Some(combination) = command.strip_prefix("hold ").and_then(Combination::parse) {
                        let mut hot_keys = HotKeys::new(|| {}).expect("hot keys are available");
                        hot_keys.hold(combination).expect("the hot key is free");
                        self.hot_keys.replace(Some(hot_keys));
                    } else {
                        self.hot_keys.replace(None);
                    }
                }
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => return act(Act::Leave),
            }
        }
        let now = Seen { has_keyboard, text, holds_hot_key: self.hot_keys.borrow().is_some() };
        if self.seen.borrow().as_ref() != Some(&now) {
            println!("{}", serde_json::to_string(&now).expect("plain fields"));
            self.seen.replace(Some(now));
        }
    }
}

// MARK: 那一边：检查里

/// 正在运行的另一个应用。丢弃时退出。
pub(super) struct Running {
    child: Child,
    commands: Option<ChildStdin>,
    seen: Arc<Mutex<Seen>>,
}

impl Running {
    pub fn start() -> std::io::Result<Self> {
        let mut child = Command::new(std::env::current_exe()?)
            .arg("--bystander")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        let seen = Arc::new(Mutex::new(Seen::default()));
        let lines = BufReader::new(child.stdout.take().expect("piped")).lines();
        let latest = seen.clone();
        std::thread::spawn(move || {
            for seen in lines.map_while(Result::ok).filter_map(|line| serde_json::from_str(&line).ok()) {
                *latest.lock().unwrap() = seen;
            }
        });
        Ok(Self { commands: child.stdin.take(), child, seen })
    }

    pub fn id(&self) -> u32 {
        self.child.id()
    }

    pub fn seen(&self) -> Seen {
        self.seen.lock().unwrap().clone()
    }

    pub fn tell(&mut self, command: &str) {
        if let Some(commands) = &mut self.commands {
            let _ = writeln!(commands, "{command}");
        }
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        self.commands = None;
        let _ = self.child.wait();
    }
}
