//! `serve`：没有外壳的完整 Node，界面在浏览器里打开（docs/node-architecture.md §4.1）。
//!
//! 与应用是同一个组合根：自己启动并监管 Hub，采集、封装、上传都是正式的。数据、偏好与凭据全部在 `--dir` 里，Hub 的主目录
//! 也在那里，所以不会碰到用户的数据与钥匙串；屏幕是合成的（[`Desktop`]），用户屏幕上的内容不会被看到。

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use amai_contract::node as pb;
use amai_node_core::agent::LocalAgent;
use amai_node_core::clock::SystemClock;
use amai_node_core::config::RegionalFormat;
use amai_node_core::hub::supervisor::HubProgram;
use amai_node_core::instance::{BaseDirectories, Instance, NodePaths, Os};
use amai_node_core::node::shell::{NoShell, Reveal, Shell, ShellError};
use amai_node_core::node::{Device, Node, NodeOptions};
use amai_node_core::platform::{Platform, SecretStore, SecretStoreError};
use amai_node_core::preferences::{CaptureIntent, JsonPreferences, set_capture_intent};
use amai_node_core::service::images::ImageFormats;
use amai_node_platform::platform;
use futures::future::BoxFuture;
use serde_json::json;
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

use crate::desktop::Desktop;
use crate::node::FileSecrets;
use crate::options::Options;
use crate::serve::{Backend, ServeOptions, Server, ShellActions};
use crate::{ProbeError, Result};

pub async fn serve(options: &Options) -> Result<()> {
    let installation = Installation::open(options)?;
    let origins = options.text("origin").into_iter().flat_map(|list| list.split(',')).map(str::to_owned).collect();
    let server = Server::bind(
        options.number_or("port", 0)?,
        ServeOptions {
            assets: options.text("assets").map(PathBuf::from),
            origins,
            image_formats: if options.is_on("jpeg") { ImageFormats::JpegOnly } else { ImageFormats::Any },
        },
    )
    .await?;
    // 使用者（人或端到端测试）从这一行得知在哪里打开。
    crate::emit(&json!({
        "address": format!("http://{}", server.address), "token": server.token, "url": server.url("index.html"),
    }))?;

    let limit = options.text("seconds").map(|_| options.number("seconds")).transpose()?.map(Duration::from_secs_f64);
    let stopped = async {
        match limit {
            Some(limit) => tokio::time::sleep(limit).await,
            None => std::future::pending().await,
        }
    };
    tokio::pin!(stopped);
    let stop_requested = stop_requested();
    tokio::pin!(stop_requested);
    let quit = Arc::new(Notify::new());
    loop {
        let node = installation.start().await?;
        let cancel = CancellationToken::new();
        let shell = ShellActions { assistant: node.assistant().clone(), quit: quit.clone() };
        let backend = Backend { api: node.api(), shell: Some(shell) };
        let is_over = tokio::select! {
            () = server.run(backend, &cancel) => true,
            () = installation.shell.relaunch.notified() => false,
            () = quit.notified() => true,
            () = &mut stopped => true,
            result = &mut stop_requested => { result?; true }
        };
        // 请求退出、重新启动的那次调用还没有收到回答。
        tokio::time::sleep(Duration::from_millis(200)).await;
        cancel.cancel();
        node.stop().await;
        if is_over {
            return Ok(());
        }
    }
}

/// Ctrl-C，以及 Unix 上的 SIGTERM。
async fn stop_requested() -> std::io::Result<()> {
    #[cfg(unix)]
    {
        let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
        tokio::select! {
            result = tokio::signal::ctrl_c() => result,
            _ = terminate.recv() => Ok(()),
        }
    }
    #[cfg(windows)]
    tokio::signal::ctrl_c().await
}

/// 一个目录里的一份安装。应用请求重新启动时，在同一个进程里停下，再从它打开。
struct Installation {
    directory: PathBuf,
    real: RealSources,
    pace: Duration,
    hub: HubProgram,
    agent: Option<LocalAgent>,
    mcp_forwarder: Option<Vec<String>>,
    device: Device,
    preferences: Arc<JsonPreferences>,
    shell: Arc<Browser>,
}

impl Installation {
    fn open(options: &Options) -> Result<Self> {
        let real = options.text("real").map(RealSources::parse).transpose()?.unwrap_or_default();
        let pace = Duration::from_millis(options.number_or("pace", 4000)?);
        let directory = std::path::absolute(options.path("dir")?)?;
        let home = directory.join("home");
        std::fs::create_dir_all(&home)?;
        let preferences = Arc::new(JsonPreferences::open(directory.join("preferences.json"))?);
        if options.is_on("record") {
            // 与早就在用的用户相同：不出现引导，打开就接着记录。
            set_capture_intent(&*preferences, CaptureIntent::Running)?;
        }
        let languages = options.text("language").unwrap_or("zh-Hans").split(',').map(str::to_owned).collect();
        let name = options.text("name").unwrap_or("Amai 测试设备").to_owned();
        let text = |name| options.text(name).unwrap_or_default();
        let regional_format = RegionalFormat::new(text("region"), text("time-format"));
        let device = Device { name, languages, regional_format, ..amai_node_platform::device() };
        let shell = Arc::new(Browser {
            relaunch: Notify::new(),
            opens_at_login: AtomicBool::new(false),
            folder: home.join("Documents"),
        });
        let mcp_forwarder =
            options.text("mcp-command").map(|command| command.split_whitespace().map(str::to_owned).collect());
        let agent = options.path("agent-home").ok().map(|agent| local_agent(agent, &home)).transpose()?;
        Ok(Self { hub: hub(options, &home)?, agent, mcp_forwarder, directory, real, pace, device, preferences, shell })
    }

    async fn start(&self) -> Result<Node> {
        let home = self.directory.join("home");
        let node = Node::new(NodeOptions {
            instance: instance(),
            base: BaseDirectories { app_data: home.clone(), home },
            paths: NodePaths::new(self.directory.join("Amai"), Os::CURRENT),
            environment: &|_| None,
            platform: self.platform()?,
            device: self.device.clone(),
            preferences: self.preferences.clone(),
            shell: self.shell.clone(),
            updater: Arc::new(NoShell),
            clock: Arc::new(SystemClock),
            app_version: env!("CARGO_PKG_VERSION").into(),
            own_app_ids: vec!["com.amai.app.test-serve".into()],
            hub_program: self.hub.clone(),
            local_agent: self.agent.clone(),
            mcp_forwarder: self.mcp_forwarder.clone(),
        });
        node.start().await;
        Ok(node)
    }

    /// 桌面、系统事件与凭据是合成的，识别、编码与其余的都是这个系统真正的。`--real` 点名的也是。
    fn platform(&self) -> Result<Platform> {
        let desktop = Desktop::open(self.pace)?;
        let system = platform();
        Ok(Platform {
            screen: desktop.clone(),
            windows: desktop.clone(),
            accessibility: desktop.clone(),
            counters: desktop.clone(),
            idle: desktop.clone(),
            secure_input: if self.real.secure_input { system.secure_input.clone() } else { desktop.clone() },
            frontmost: desktop.clone(),
            system: if self.real.system { system.system.clone() } else { desktop.clone() },
            permissions: desktop.clone(),
            selection: desktop,
            secrets: Arc::new(Secrets(self.directory.clone())),
            // 屏幕是合成的：照着它点真正的屏幕、在用户的电脑上运行命令都不行。
            control: amai_node_core::control::inert(),
            ..system
        })
    }
}

/// `--real`：这几项问真正的系统。它们只回答此刻能不能采集，不看屏幕上有什么，画面仍是合成的——
/// 所以能在用户的电脑上核对：锁着屏、密码框有焦点时，整个 Node 什么都没有留下。
#[derive(Debug, Default, PartialEq)]
struct RealSources {
    /// `secure-input`：有没有密码框在接收输入。
    secure_input: bool,
    /// `system`：睡眠、锁屏与屏保。
    system: bool,
}

impl RealSources {
    fn parse(names: &str) -> Result<Self> {
        let mut sources = Self::default();
        for name in names.split(',') {
            match name {
                "secure-input" => sources.secure_input = true,
                "system" => sources.system = true,
                _ => return Err(ProbeError::new(format!("--real {name}: only secure-input and system")).into()),
            }
        }
        Ok(sources)
    }
}

/// 每一项凭据各在一个文件里：连着哪个 Hub 用哪一个身份，没有存过的 API Key 就是没有。
struct Secrets(PathBuf);

impl Secrets {
    fn item(&self, service: &str, account: &str) -> FileSecrets {
        // 账户可以是本机端点的路径。
        let name = format!("{service} {account}").replace(|c: char| !c.is_ascii_alphanumeric(), "-");
        FileSecrets(self.0.join(name + ".secret"))
    }
}

impl SecretStore for Secrets {
    fn get(&self, service: &str, account: &str) -> std::result::Result<Option<Vec<u8>>, SecretStoreError> {
        self.item(service, account).get(service, account)
    }

    fn set(&self, service: &str, account: &str, value: &[u8]) -> std::result::Result<(), SecretStoreError> {
        self.item(service, account).set(service, account, value)
    }

    fn delete(&self, service: &str, account: &str) -> std::result::Result<(), SecretStoreError> {
        self.item(service, account).delete(service, account)
    }
}

/// 隔离的 Hub：主目录是临时的，凭据在文件里，不备份、不开对外的 MCP，这个进程被杀时它也退出。
fn hub(options: &Options, home: &Path) -> Result<HubProgram> {
    let mut program = HubProgram::from(std::path::absolute(options.path("hub-bin")?)?);
    let given = options.text("hub-arguments").unwrap_or_default().split_whitespace();
    program.arguments =
        ["--mcp-listen", "off", "--exit-with-parent"].into_iter().chain(given).map(Into::into).collect();
    let home = home.to_str().ok_or("the directory is not valid Unicode")?;
    program.environment = ["HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA"]
        .map(|variable| (variable, home))
        .into_iter()
        .chain([("AMAI_HUB_BACKUP_DIR", "off"), ("AMAI_HUB_SECRETS", "file")])
        .map(|(name, value)| (name.into(), value.into()))
        // 测试构建的 Hub 由它们选择按脚本回答的模型。监管者不把外面的 AMAI_* 带给 Hub。
        .chain(std::env::vars().filter(|(name, _)| name.starts_with("AMAI_HUB_TEST_")))
        .collect();
    Ok(program)
}

/// 使用者自己启动的 Agent 的数据目录。不附带程序，所以界面上不能安装它，也不会登记后台服务。
fn local_agent(directory: PathBuf, home: &Path) -> Result<LocalAgent> {
    let mut agent = LocalAgent::of_instance(&instance(), home, None, "/bin/sh".into());
    agent.home = std::path::absolute(directory)?;
    Ok(agent)
}

fn instance() -> Instance {
    Instance::test("serve").expect("a valid name")
}

/// 界面在浏览器里：窗口由使用者自己打开，系统的动作只当作做过了。
struct Browser {
    relaunch: Notify,
    opens_at_login: AtomicBool,
    /// 选择文件夹时总是选它。
    folder: PathBuf,
}

impl Shell for Browser {
    fn show_window(&self, window: pb::Window) {
        NoShell.show_window(window);
    }

    fn show_onboarding(&self) {}

    fn close_onboarding(&self) {}

    fn hide_panel(&self) {}

    fn show_panel_for_approvals(&self) {}

    fn approvals_settled(&self) {}

    /// 浏览器的窗口不是这个进程的，与桌面上的操作无关。
    fn set_mouse_transparent(&self, transparent: bool) -> BoxFuture<'static, bool> {
        NoShell.set_mouse_transparent(transparent)
    }

    fn yield_keyboard(&self) -> BoxFuture<'static, bool> {
        NoShell.yield_keyboard()
    }

    fn choose_folder(&self) -> BoxFuture<'static, Option<PathBuf>> {
        let folder = self.folder.clone();
        Box::pin(async move { std::fs::create_dir_all(&folder).is_ok().then_some(folder) })
    }

    fn reveal(&self, _: Reveal) -> std::result::Result<(), ShellError> {
        Ok(())
    }

    fn open_url(&self, _: &str) -> std::result::Result<(), ShellError> {
        Ok(())
    }

    fn open_at_login(&self) -> pb::OpenAtLogin {
        if self.opens_at_login.load(Ordering::SeqCst) { pb::OpenAtLogin::On } else { pb::OpenAtLogin::Off }
    }

    fn set_open_at_login(&self, enabled: bool) -> std::result::Result<pb::OpenAtLogin, ShellError> {
        self.opens_at_login.store(enabled, Ordering::SeqCst);
        Ok(self.open_at_login())
    }

    fn open_login_item_settings(&self) -> std::result::Result<(), ShellError> {
        Ok(())
    }

    fn relaunch(&self) {
        self.relaunch.notify_one();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 看得到内容的来源不能换成真的：这个工具从不看用户的屏幕。
    #[test]
    fn only_sources_without_content_can_be_real() {
        let parse = |names| RealSources::parse(names).ok();
        assert_eq!(parse("system"), Some(RealSources { secure_input: false, system: true }));
        assert_eq!(parse("secure-input,system"), Some(RealSources { secure_input: true, system: true }));
        for refused in ["screen", "system,windows", "accessibility", ""] {
            assert_eq!(parse(refused), None, "{refused}");
        }
    }
}
