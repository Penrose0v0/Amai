//! Amai 的主程序：认出自己属于哪个实例，把平台、核心与外壳接起来。

// 从资源管理器启动时不带控制台窗口。
#![cfg_attr(windows, windows_subsystem = "windows")]

use std::io::ErrorKind;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;

use amai_node_app::node::Handles;
use amai_node_app::{
    CoreNode, Options, RunError, Verification, explain, logging, record_only_where, run, without_screen,
};
use amai_node_core::clock::SystemClock;
use amai_node_core::config::Language;
use amai_node_core::hub::supervisor::HubProgram;
use amai_node_core::instance::{BaseDirectories, Environment, Instance, NodePaths, Os};
use amai_node_core::node::{Node, NodeOptions};
use amai_node_core::preferences::PreferenceStore;

const VERSION: &str = env!("CARGO_PKG_VERSION");

#[cfg(target_os = "macos")]
#[global_allocator]
static ALLOCATOR: amai_node_platform::macos::LargeBlocks = amai_node_platform::macos::LargeBlocks;

fn main() -> ExitCode {
    record_only_where();
    let instance = amai_node_platform::instance(&environment);
    // 应用内选过的语言在核心里，它起不来时用系统的。
    let language = Language::for_interface(&amai_node_platform::device().languages);
    let error = match start(instance, language) {
        Ok(code) => return code,
        Err(error) => error,
    };
    tracing::error!(%error, "the app could not run");
    eprintln!("{error}");
    explain(&error, language);
    ExitCode::FAILURE
}

fn start(instance: Instance, language: Language) -> Result<ExitCode, RunError> {
    let Some(base) = BaseDirectories::from_environment(Os::CURRENT, &environment) else {
        return Err(RunError::DataDirectory { directory: PathBuf::new(), error: ErrorKind::NotFound.into() });
    };
    let paths = NodePaths::locate(&instance, &base, Os::CURRENT, &environment);
    // 安装程序（src/node/app/bundle/windows/hooks.nsh）替换或删除文件之前这样运行。不建目录：应用可能从来没有打开过。
    #[cfg(windows)]
    if std::env::args_os().nth(1).is_some_and(|argument| argument == "--quit") {
        let has_quit = amai_node_app::quit_running(paths.root());
        return Ok(if has_quit { ExitCode::SUCCESS } else { ExitCode::FAILURE });
    }
    // 建不出来时外壳也用不了这个目录，由它报告。
    if let Err(error) = paths.create().and_then(|()| logging::start(&paths.logs())) {
        eprintln!("there will be no log: {error}");
    }
    tracing::info!(version = VERSION, instance = instance.id(), "starting");

    let state_directory = paths.root().to_owned();
    // 读不出来时不当作空的继续：连着哪个 Hub、有没有选择暂停都在里面。
    let preferences = amai_node_platform::preferences(&instance, &paths)
        .map_err(|error| RunError::DataDirectory { directory: state_directory.clone(), error: error.0 })?;
    let options = Options { instance: instance.clone(), state_directory, version: VERSION.into(), language };
    run(options, move |handles| Arc::new(node(instance, base, paths, preferences, handles)))?;
    Ok(ExitCode::SUCCESS)
}

fn node(
    instance: Instance,
    base: BaseDirectories,
    paths: NodePaths,
    preferences: Arc<dyn PreferenceStore>,
    handles: Handles,
) -> CoreNode {
    let Handles { shell, updater } = handles;
    let mut platform = amai_node_platform::platform();
    if Verification::requested(&instance, paths.root()).is_some() {
        platform = without_screen(platform);
    }
    CoreNode::new(Node::new(NodeOptions {
        environment: &environment,
        platform,
        device: amai_node_platform::device(),
        preferences,
        shell,
        updater,
        clock: Arc::new(SystemClock),
        app_version: VERSION.into(),
        own_app_ids: vec![amai_node_platform::own_app_id(&instance)],
        hub_program: hub_program(&instance, &environment),
        local_agent: amai_node_platform::local_agent(&instance, &base.home, &environment),
        mcp_forwarder: amai_node_platform::mcp_forwarder(&instance, &environment),
        instance,
        base,
        paths,
    }))
}

fn environment(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|value| !value.is_empty())
}

/// 正式安装只用装在一起的那一份。别的实例可以换一个程序、附加参数：开发时直接运行编译出来的程序，以及打包之后的隔离验证。
fn hub_program(instance: &Instance, environment: Environment) -> HubProgram {
    let mut program = HubProgram::from(amai_node_platform::bundled_hub());
    if instance.is_official() {
        return program;
    }
    if let Some(other) = environment("AMAI_HUB_BIN") {
        program.executable = other.into();
    }
    program.arguments =
        environment("AMAI_HUB_ARGUMENTS").unwrap_or_default().split_whitespace().map(Into::into).collect();
    const BACKUPS: &str = "AMAI_HUB_BACKUP_DIR";
    program.environment = environment(BACKUPS).map(|directory| (BACKUPS.into(), directory)).into_iter().collect();
    program
}
