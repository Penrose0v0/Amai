//! 换成哪个程序、带什么参数。
//!
//! 参数与环境变量的名字写在用户的 Agent 配置里，不能改；改名之前的写法（`--host-binary`、`AMAI_HOST_…`）照样接受。

use std::ffi::{OsStr, OsString};
use std::path::PathBuf;
use std::process::{Command, ExitCode};
use std::{env, io};

use amai_node_core::hub::location::HubLocation;
use amai_node_core::hub::mcp_tokens;
use amai_node_core::instance::{BaseDirectories, Environment, Instance, NodePaths};

pub struct Inputs<'a> {
    /// 不含程序名。
    pub arguments: &'a [OsString],
    pub environment: Environment<'a>,
    pub instance: &'a Instance,
    pub base: &'a BaseDirectories,
    pub paths: &'a NodePaths,
    pub location: &'a HubLocation,
    /// 与这个程序装在一起的 `amai-hub`，版本与应用相同。
    pub bundled_hub: PathBuf,
}

#[derive(Debug, PartialEq, Eq)]
pub struct Forward {
    pub program: PathBuf,
    arguments: Vec<OsString>,
    environment: Vec<(&'static str, OsString)>,
}

/// 转发不了的原因。出现在 Agent 的日志里，说明用户该怎么做。
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum CannotForward {
    #[error(
        "there is no token for \"{client}\" on this device ({}). In Amai, open Settings > Privacy and add access for \
         an MCP client named \"{client}\"",
        file.display()
    )]
    TokenNotSaved { client: String, file: PathBuf },
    #[error(
        "there is no token for \"{client}\" ({file}). Issue one with: amai-hub mcp-token issue --client {client} \
         --out \"{file}\"",
        file = file.display()
    )]
    TokenNotIssued { client: String, file: PathBuf },
    #[error("the amai-hub program was not found (set AMAI_HUB_BIN or pass --hub-binary)")]
    HubNotFound,
}

impl Inputs<'_> {
    fn argument(&self, name: &str) -> Option<&OsStr> {
        let position = self.arguments.iter().position(|argument| argument == name)?;
        self.arguments.get(position + 1).map(OsString::as_os_str)
    }

    /// 命令行或环境变量里给出的第一个。
    fn given(&self, arguments: &[&str], variables: &[&str]) -> Option<String> {
        let argument = arguments.iter().find_map(|name| self.argument(name));
        let argument = argument.map(|value| value.to_string_lossy().into_owned());
        argument.or_else(|| variables.iter().find_map(|name| (self.environment)(name)))
    }

    fn given_path(&self, arguments: &[&str], variables: &[&str]) -> Option<PathBuf> {
        self.given(arguments, variables).map(|path| self.base.expand(&path))
    }

    fn token_file(&self) -> Result<PathBuf, CannotForward> {
        let client = client_name(&self.given(&["--client"], &[]).unwrap_or_default());
        let file = self
            .given_path(&["--token-file"], &["AMAI_MCP_TOKEN_FILE"])
            .unwrap_or_else(|| mcp_tokens::file(&self.location.data_directory(self.paths), &client));
        if file.is_file() {
            return Ok(file);
        }
        Err(match self.location {
            HubLocation::External { .. } => CannotForward::TokenNotIssued { client, file },
            HubLocation::Managed(_) | HubLocation::Remote(_) => CannotForward::TokenNotSaved { client, file },
        })
    }

    fn hub(&self) -> Result<PathBuf, CannotForward> {
        let given = self.given_path(&["--hub-binary", "--host-binary"], &["AMAI_HUB_BIN", "AMAI_HOST_BIN"]);
        let mut candidates = vec![given.clone().unwrap_or_else(|| self.bundled_hub.clone())];
        // 应用自己监管的只用装在一起的那一份：PATH 里另一个版本可能说不同的协议。
        if given.is_none() && matches!(self.location, HubLocation::External { .. }) {
            let name = self.bundled_hub.file_name().unwrap_or_default();
            let path = (self.environment)("PATH").unwrap_or_default();
            candidates.extend(env::split_paths(&path).map(|directory| directory.join(name)));
        }
        candidates.into_iter().find(|program| program.is_file()).ok_or(CannotForward::HubNotFound)
    }
}

impl Forward {
    pub fn plan(inputs: &Inputs) -> Result<Self, CannotForward> {
        // 令牌经文件传，不出现在进程列表里。
        let token_file = inputs.token_file()?.into_os_string();
        let program = inputs.hub()?;
        if let HubLocation::Remote(remote) = inputs.location {
            // 经 TLS 直接到那台设备，固定配对时确认过的指纹。这台设备上的应用没有运行时照样可用。
            let address = &remote.address;
            let arguments = [
                "mcp".into(),
                "--url".into(),
                format!("https://{}/mcp", address.address).into(),
                "--fingerprint".into(),
                address.fingerprint.to_string().into(),
                "--token-file".into(),
                token_file,
            ];
            return Ok(Self { program, arguments: arguments.into(), environment: Vec::new() });
        }

        // 其余的由 `amai-hub mcp` 从数据目录里的运行信息找到。
        let mut arguments: Vec<OsString> = vec!["mcp".into(), "--token-file".into(), token_file];
        if let HubLocation::Managed(layout) = inputs.location {
            // 应用没有运行时由它按需起一个只读的 Hub，空闲之后自行退出；应用启动时让它退出，再起自己的。
            arguments.push("--start-hub".into());
            for (name, value) in [
                ("--hub-socket", layout.endpoint.as_os_str().to_owned()),
                ("--hub-config", layout.config_file().into()),
                ("--swift-root", inputs.paths.root().into()),
                ("--app-lock", layout.supervisor_lock_file().into()),
                ("--hub-log", layout.log_directory.join("host-on-demand.log").into()),
            ] {
                arguments.extend([name.into(), value]);
            }
            if let Some(idle) = inputs.given(&[], &["AMAI_MCP_HUB_IDLE", "AMAI_MCP_HOST_IDLE"]) {
                arguments.extend(["--idle-exit".into(), idle.into()]);
            }
        }
        let data_directory = inputs.location.data_directory(inputs.paths);
        let mut environment = vec![("AMAI_HUB_DATA_DIR", data_directory.into_os_string())];
        // 按需起的 Hub 继承这个环境。
        environment.extend(inputs.instance.hub_environment().into_iter().map(|(name, value)| (name, value.into())));
        Ok(Self { program, arguments, environment })
    }

    /// 把这个进程换成它。标准输入输出原样交过去；只在没有换成时返回。
    #[cfg(unix)]
    pub fn run(self) -> io::Result<ExitCode> {
        use std::os::unix::process::CommandExt;

        Err(self.command().exec())
    }

    /// Windows 不能换掉自己：作为子进程运行，等它结束。它与这个进程用同样的标准输入输出，Agent 关掉输入时自行退出。
    #[cfg(windows)]
    pub fn run(self) -> io::Result<ExitCode> {
        let status = self.command().status()?;
        Ok(if status.success() { ExitCode::SUCCESS } else { ExitCode::FAILURE })
    }

    fn command(&self) -> Command {
        let mut command = Command::new(&self.program);
        command.args(&self.arguments).envs(self.environment.iter().map(|(name, value)| (name, value)));
        command
    }
}

/// 它是 Hub 授权表里的名字，也是令牌的文件名：只留字母、数字与 `-_.`，至多 64 个。
fn client_name(given: &str) -> String {
    let kept: String = given.chars().filter(|c| c.is_alphanumeric() || "-_.".contains(*c)).take(64).collect();
    if kept.is_empty() { "default".into() } else { kept }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::path::Path;
    use std::sync::Arc;

    use amai_node_core::hub::endpoint::RemoteHubAddress;
    use amai_node_core::hub::location::LocationInputs;
    use amai_node_core::hub::remote::RemoteHub;
    use amai_node_core::instance::{HubLayout, Os};
    use amai_node_core::preferences::{MemoryPreferences, Preference, PreferenceStore};
    use tempfile::TempDir;

    use super::*;

    /// 一台设备：数据、装在一起的程序与 PATH 都在同一个临时目录里。
    struct Device {
        root: TempDir,
        instance: Instance,
        environment: HashMap<&'static str, String>,
        preferences: Arc<MemoryPreferences>,
    }

    impl Device {
        fn new(instance: Instance) -> Self {
            let device = Self {
                root: tempfile::tempdir().unwrap(),
                instance,
                environment: HashMap::new(),
                preferences: Arc::default(),
            };
            device.add("app/amai-hub");
            device
        }

        fn path(&self, name: &str) -> PathBuf {
            self.root.path().join(name.split('/').collect::<PathBuf>())
        }

        fn add(&self, name: &str) -> PathBuf {
            let path = self.path(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, "").unwrap();
            path
        }

        fn set(&mut self, variable: &'static str, value: impl AsRef<Path>) {
            self.environment.insert(variable, value.as_ref().to_string_lossy().into_owned());
        }

        fn prefer(&self, key: &str, value: impl AsRef<Path>) {
            self.preferences.set(key, Preference::Text(value.as_ref().to_string_lossy().into_owned())).unwrap();
        }

        fn base(&self) -> BaseDirectories {
            BaseDirectories { app_data: self.path("support"), home: self.path("home") }
        }

        fn paths(&self) -> NodePaths {
            NodePaths::locate(&self.instance, &self.base(), Os::CURRENT, &|name| self.environment.get(name).cloned())
        }

        fn plan(&self, arguments: &[&str]) -> Result<Forward, CannotForward> {
            let (base, paths) = (self.base(), self.paths());
            let environment = |name: &str| self.environment.get(name).cloned();
            let location = HubLocation::find(&LocationInputs {
                preferences: self.preferences.clone(),
                environment: &environment,
                instance: &self.instance,
                base: &base,
                paths: &paths,
                uid: 501,
            });
            let arguments: Vec<OsString> = arguments.iter().map(Into::into).collect();
            Forward::plan(&Inputs {
                arguments: &arguments,
                environment: &environment,
                instance: &self.instance,
                base: &base,
                paths: &paths,
                location: &location,
                bundled_hub: self.path("app/amai-hub"),
            })
        }
    }

    fn texts(values: &[OsString]) -> Vec<&str> {
        values.iter().map(|value| value.to_str().unwrap()).collect()
    }

    /// 应用自己监管的 Hub：令牌、端点、锁与日志都在这个实例的目录下；应用没有运行时由转发的一方按需起。
    #[test]
    fn the_applications_own_hub_is_started_on_demand() {
        for (instance, prefix) in [(Instance::official(), None), (Instance::dev(), Some("com.amai.host.dev"))] {
            let mut device = Device::new(instance);
            let paths = device.paths();
            let layout = HubLayout::new(&paths, &device.instance, 501);
            let token = mcp_tokens::file(&layout.data_directory, "claude");
            device.add(token.strip_prefix(device.root.path()).unwrap().to_str().unwrap());
            device.set("AMAI_MCP_HUB_IDLE", "30s");

            let forward = device.plan(&["--client", "claude"]).unwrap();
            assert_eq!(forward.program, device.path("app/amai-hub"));
            let text = |path: PathBuf| path.to_str().unwrap().to_owned();
            let expected = [
                "mcp".to_owned(),
                "--token-file".into(),
                text(token),
                "--start-hub".into(),
                "--hub-socket".into(),
                layout.endpoint.as_os_str().to_str().unwrap().into(),
                "--hub-config".into(),
                text(layout.config_file()),
                "--swift-root".into(),
                text(paths.root().to_owned()),
                "--app-lock".into(),
                text(layout.supervisor_lock_file()),
                "--hub-log".into(),
                text(layout.log_directory.join("host-on-demand.log")),
                "--idle-exit".into(),
                "30s".into(),
            ];
            assert_eq!(texts(&forward.arguments), expected);
            let mut environment = vec![("AMAI_HUB_DATA_DIR", layout.data_directory.clone().into_os_string())];
            environment.extend(prefix.map(|prefix| ("AMAI_HUB_KEYRING_PREFIX", prefix.into())));
            assert_eq!(forward.environment, environment);
        }
    }

    #[test]
    fn an_instance_does_not_pick_up_the_token_of_another() {
        let device = Device::new(Instance::dev());
        let official = NodePaths::locate(&Instance::official(), &device.base(), Os::CURRENT, &|_| None);
        let token = mcp_tokens::file(&official.hub_data(), "claude");
        device.add(token.strip_prefix(device.root.path()).unwrap().to_str().unwrap());
        let refused = device.plan(&["--client", "claude"]).unwrap_err();
        assert!(matches!(refused, CannotForward::TokenNotSaved { .. }));
        assert!(refused.to_string().contains("add access for an MCP client named \"claude\""), "{refused}");
    }

    #[test]
    fn a_hub_on_another_device_is_reached_directly() {
        let device = Device::new(Instance::official());
        let fingerprint = "0123456789abcdef".repeat(4);
        let hub = RemoteHub {
            address: RemoteHubAddress::parse("[fd00::2]:47800", &fingerprint).unwrap(),
            device_id: "dev-1".into(),
            name: "Studio".into(),
        };
        for (key, value) in [
            ("hostLaunch", "remote"),
            ("hostRemoteAddress", "[fd00::2]:47800"),
            ("hostRemoteFingerprint", &fingerprint),
            ("hostRemoteDevice", "dev-1"),
        ] {
            device.prefer(key, value);
        }
        // 这台设备自己的 Hub 的令牌不拿去给它。
        let paths = device.paths();
        let local = mcp_tokens::file(&paths.hub_data(), "claude");
        device.add(local.strip_prefix(device.root.path()).unwrap().to_str().unwrap());
        assert!(matches!(device.plan(&["--client", "claude"]), Err(CannotForward::TokenNotSaved { .. })));

        let token = mcp_tokens::file(&hub.directory(&paths), "claude");
        device.add(token.strip_prefix(device.root.path()).unwrap().to_str().unwrap());
        let forward = device.plan(&["--client", "claude"]).unwrap();
        let token = token.to_str().unwrap();
        let expected =
            ["mcp", "--url", "https://[fd00::2]:47800/mcp", "--fingerprint", &fingerprint, "--token-file", token];
        assert_eq!((texts(&forward.arguments), forward.environment), (expected.into(), Vec::new()));
    }

    /// 别人启动的 Hub：只转发。位置可以来自环境变量（含改名之前的写法）或应用的偏好。
    #[test]
    fn a_hub_somebody_else_runs_is_only_forwarded_to() {
        let mut device = Device::new(Instance::official());
        let (data, token) = (device.path("hub"), device.add("hub/mcp-tokens/claude.token"));
        let environment = vec![("AMAI_HUB_DATA_DIR", data.clone().into_os_string())];
        let expected = |program: PathBuf, token: &Path| Forward {
            program,
            arguments: vec!["mcp".into(), "--token-file".into(), token.into()],
            environment: environment.clone(),
        };
        let bundled = device.path("app/amai-hub");
        device.prefer("hostDataDirectory", &data);
        assert_eq!(device.plan(&["--client", "claude"]), Ok(expected(bundled.clone(), &token)));
        device.preferences.remove("hostDataDirectory").unwrap();
        device.set("AMAI_HOST_DATA_DIR", &data);
        assert_eq!(device.plan(&["--client", "claude"]), Ok(expected(bundled.clone(), &token)));

        // 明确给出的优先，命令行又先于环境变量。
        let (other, own_token) = (device.add("other/amai-hub"), device.add("own.token"));
        device.set("AMAI_HOST_BIN", device.path("missing"));
        let text = |path: &Path| path.to_str().unwrap().to_owned();
        for option in ["--hub-binary", "--host-binary"] {
            let arguments = ["--token-file", &text(&own_token), option, &text(&other)];
            assert_eq!(device.plan(&arguments), Ok(expected(other.clone(), &own_token)));
        }
        assert_eq!(device.plan(&["--client", "claude"]), Err(CannotForward::HubNotFound));
        device.set("AMAI_HOST_BIN", &other);
        assert_eq!(device.plan(&["--client", "claude"]), Ok(expected(other.clone(), &token)));

        // 没有装在一起的程序时才找 PATH。
        device.environment.remove("AMAI_HOST_BIN");
        std::fs::remove_file(&bundled).unwrap();
        assert_eq!(device.plan(&["--client", "claude"]), Err(CannotForward::HubNotFound));
        device.set("PATH", device.path("other"));
        assert_eq!(device.plan(&["--client", "claude"]), Ok(expected(other, &token)));

        let refused = device.plan(&["--client", "codex"]).unwrap_err().to_string();
        assert!(refused.contains("mcp-token issue --client codex"), "{refused}");
    }

    #[test]
    fn the_applications_own_hub_is_never_taken_from_the_path() {
        let mut device = Device::new(Instance::official());
        let token = mcp_tokens::file(&device.paths().hub_data(), "claude");
        device.add(token.strip_prefix(device.root.path()).unwrap().to_str().unwrap());
        device.add("other/amai-hub");
        device.set("PATH", device.path("other"));
        assert!(device.plan(&["--client", "claude"]).is_ok());
        std::fs::remove_file(device.path("app/amai-hub")).unwrap();
        assert_eq!(device.plan(&["--client", "claude"]), Err(CannotForward::HubNotFound));
    }

    #[test]
    fn a_client_name_is_safe_as_a_file_name() {
        assert_eq!(client_name("claude desktop/../x"), "claudedesktop..x");
        assert_eq!(client_name(""), "default");
        assert_eq!(client_name(&"a".repeat(80)).len(), 64);
    }
}
