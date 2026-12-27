//! 在没有核心与界面时把外壳跑起来：假的 Node（[`fake`]）与几张静态页面（`pages/`）。
//!
//! 单元测试与 `amai-shell-demo` 共用，不进入正式构建。`amai-shell-demo` 有三种用法：
//!
//! ```text
//! amai-shell-demo                     自己动手试
//! amai-shell-demo --check [名字…]     在真的窗口上逐项检查，结果写到标准输出，然后退出
//! amai-shell-demo --bystander         另一个应用：一个能打字的窗口（检查焦点时用，由检查启动）
//! ```
//!
//! 选项：`--state <目录>`（缺省在临时目录里）、`--onboarding`（从引导开始）、`--language <en|zh-Hans|ja>`、
//! `--stop-takes <秒>`（收尾要多久）、`--open-menu`（只在 macOS 上：打开菜单栏的菜单，让它一直开着）。

#[cfg(feature = "demo")]
mod bystander;
#[cfg(feature = "demo")]
mod check;
pub mod fake;

#[cfg(feature = "demo")]
pub use run::main;

#[cfg(feature = "demo")]
mod run {
    use std::path::PathBuf;
    use std::process::ExitCode;
    use std::sync::{Arc, OnceLock};
    use std::time::Duration;

    use amai_node_core::config::Language;
    use amai_node_core::instance::Instance;

    use super::fake::{Behavior, FakeNode};
    use super::{bystander, check};
    use crate::app::{Options, run_with};
    use crate::startup::explain;

    #[derive(Default)]
    struct Arguments {
        state: Option<PathBuf>,
        behavior: Behavior,
        is_bystander: bool,
        #[cfg(target_os = "macos")]
        opens_menu: bool,
        /// 要做的检查；`None` 时不检查。
        checks: Option<Vec<String>>,
    }

    impl Arguments {
        fn parse(given: impl IntoIterator<Item = String>) -> Result<Self, String> {
            let mut arguments = Self::default();
            arguments.behavior.narrates = true;
            let mut given = given.into_iter();
            while let Some(argument) = given.next() {
                let mut value = || given.next().ok_or(format!("{argument} needs a value"));
                match argument.as_str() {
                    "--state" => arguments.state = Some(value()?.into()),
                    "--onboarding" => arguments.behavior.onboarding_required = true,
                    "--language" => {
                        arguments.behavior.language = Language::from_tag(&value()?).ok_or("unknown language")?;
                    }
                    "--stop-takes" => {
                        let seconds = value()?.parse().map_err(|_| "--stop-takes needs a number")?;
                        arguments.behavior.stop_takes = Duration::from_secs_f64(seconds);
                    }
                    #[cfg(target_os = "macos")]
                    "--open-menu" => arguments.opens_menu = true,
                    "--bystander" => arguments.is_bystander = true,
                    "--check" => arguments.checks = Some(given.by_ref().collect()),
                    // 外壳自己的（`--background`、`--after`）由它解析。
                    _ => {}
                }
            }
            Ok(arguments)
        }
    }

    pub fn main() -> ExitCode {
        let arguments = match Arguments::parse(std::env::args().skip(1)) {
            Ok(arguments) => arguments,
            Err(error) => {
                eprintln!("{error}");
                return ExitCode::from(2);
            }
        };
        if arguments.is_bystander {
            return bystander::run();
        }
        tracing_subscriber::fmt().with_writer(std::io::stderr).with_ansi(false).init();

        let state_directory = arguments.state.unwrap_or_else(|| std::env::temp_dir().join("amai-shell-demo"));
        // 建不出来时由外壳报告。
        let _ = std::fs::create_dir_all(&state_directory);
        let instance = Instance::test("shell").expect("a valid instance name");
        let language = arguments.behavior.language;
        let options = Options { instance, state_directory: state_directory.clone(), version: "0.5.0".into(), language };
        let node = Arc::new(OnceLock::new());
        let created = node.clone();
        let behavior = arguments.behavior;
        let create = move |handles| {
            let fake = FakeNode::new(handles, behavior);
            let _ = created.set(fake.clone());
            Arc::new(fake) as Arc<dyn crate::node::Node>
        };
        let ran = run_with(options, create, move |app| {
            #[cfg(target_os = "macos")]
            if arguments.opens_menu {
                check::keep_menu_open(app);
            }
            if let Some(names) = arguments.checks {
                let fake = node.get().expect("the node is created before the app is ready").clone();
                let app = app.clone();
                // 自己一个线程：检查里会原地等（另一个进程、模拟的鼠标），不占住应用的线程。
                std::thread::spawn(move || {
                    tauri::async_runtime::block_on(check::run(app, fake, state_directory, names));
                });
            }
        });
        if let Err(error) = ran {
            eprintln!("{error}");
            explain(&error, language);
            return ExitCode::FAILURE;
        }
        ExitCode::SUCCESS
    }
}
