//! 这个进程属于哪一个 Amai 实例，以及它在这台设备上的名称与位置（docs/switch-to-host.md「实例隔离」）。
//!
//! 正式安装、开发构建与测试可以同时在一台设备上运行。凡是它们可能共用的名称与位置都从这里推导，别处不写死。
//!
//! 正式与开发两个实例在 macOS 上的名称已经存在用户的设备上：数据目录、钥匙串条目、偏好与系统授权都按它们归属。
//! 改掉任何一个，用户就会丢掉对应的数据或授权。
//!
//! 核心不读系统目录：基准目录、用户编号与环境变量都由外壳给出。

use std::ffi::OsStr;
use std::io;
use std::path::{Component, Path, PathBuf};

use sha2::{Digest, Sha256};

/// 目录、快捷键与文件名的规则按系统不同的部分。作为参数传入，不在编译期选择：两套规则在任何机器上都能测试。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Os {
    MacOs,
    Windows,
}

impl Os {
    pub const CURRENT: Self = if cfg!(windows) { Self::Windows } else { Self::MacOs };
}

/// 读一个环境变量；没有设置或为空时是 `None`。
pub type Environment<'a> = &'a dyn Fn(&str) -> Option<String>;

#[derive(Clone, Debug, PartialEq, Eq)]
enum Variant {
    Official,
    Dev,
    Test(String),
}

/// 一个 Amai 实例。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Instance(Variant);

impl Instance {
    /// macOS 应用包的 Info.plist 里写明实例的键；正式安装没有这个键。
    pub const BUNDLE_KEY: &'static str = "AmaiInstanceVariant";
    /// 不在应用包里的程序（开发、测试）用的环境变量。
    pub const ENVIRONMENT_KEY: &'static str = "AMAI_INSTANCE";

    const TEST_PREFIX: &'static str = "test-";

    pub fn official() -> Self {
        Self(Variant::Official)
    }

    pub fn dev() -> Self {
        Self(Variant::Dev)
    }

    /// 隔离的测试实例。名称会进入服务名、目录名与 socket 路径，所以只接受 1–24 个小写字母、数字与连字符。
    pub fn test(name: &str) -> Option<Self> {
        let valid = (1..=24).contains(&name.len())
            && name.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
        valid.then(|| Self(Variant::Test(name.to_owned())))
    }

    /// 从 [`Self::id`] 的写法还原。认不出来时为 `None`。
    pub fn parse(id: &str) -> Option<Self> {
        match id {
            "official" => Some(Self::official()),
            "dev" => Some(Self::dev()),
            _ => id.strip_prefix(Self::TEST_PREFIX).and_then(Self::test),
        }
    }

    /// `package` 是所在的包写明的取值（正式安装也要写明是 `official`），不在包里时为 `None`，由环境变量决定。
    ///
    /// 包里的取值不能被环境变量改掉：开发构建无论怎样启动都不会碰到正式的数据。都没有或认不出来时是开发构建，
    /// 直接运行编译出来的程序时也一样：正式的数据只由正式的包使用。
    pub fn resolve(package: Option<&str>, environment: Environment) -> Self {
        let id = package.map(str::to_owned).or_else(|| Some(environment(Self::ENVIRONMENT_KEY)?.to_ascii_lowercase()));
        id.and_then(|id| Self::parse(&id)).unwrap_or_else(Self::dev)
    }

    pub fn is_official(&self) -> bool {
        self.0 == Variant::Official
    }

    /// `official`、`dev` 或 `test-<名称>`。
    pub fn id(&self) -> String {
        self.name("official", "dev", |name| format!("{}{name}", Self::TEST_PREFIX))
    }

    // MARK: 身份

    /// 包标识符。偏好域与系统授权按它归属。
    pub fn bundle_identifier(&self) -> String {
        self.name("com.amai.app", "com.amai.app.dev", |name| format!("com.amai.app.test-{name}"))
    }

    /// 界面上的名字。
    pub fn display_name(&self) -> String {
        self.name("Amai", "Amai Dev", |name| format!("Amai Test {name}"))
    }

    // MARK: 数据

    /// 数据根目录在 [`BaseDirectories::app_data`] 下的名字。
    pub fn support_directory_name(&self) -> String {
        self.name("Amai", "Amai-Dev", |name| format!("Amai-Test-{name}"))
    }

    /// Hub 由别人启动、又没有给出数据目录时，它的数据目录名（与 `amai-hub serve` 的缺省同名）。
    pub fn external_hub_directory_name(&self) -> String {
        self.name("Amai-Host", "Amai-Dev-Host", |name| format!("Amai-Test-{name}-Host"))
    }

    /// 配置里没有写记忆目录时的缺省。
    pub fn default_memory_root(&self) -> String {
        self.name("~/.amai/memory", "~/.amai-dev/memory", |name| format!("~/.amai-test-{name}/memory"))
    }

    // MARK: 凭据

    /// 这个应用自己的凭据条目的服务名前缀（`<前缀>.anthropic` 等）。
    pub fn secret_service_prefix(&self) -> String {
        self.bundle_identifier()
    }

    /// Hub 在系统凭据存储里的服务名前缀。正式安装与 Hub 的缺省相同。
    fn hub_keyring_prefix(&self) -> String {
        self.name("com.amai.host", "com.amai.host.dev", |name| format!("com.amai.host.test-{name}"))
    }

    /// 登录本机 Hub 的设备密钥的服务名（账户是 Hub 的本机端点）。
    pub fn hub_device_key_service(&self) -> String {
        self.name("Amai Host Client", "Amai Dev Host Client", |name| format!("Amai Test {name} Host Client"))
    }

    /// 启动这个实例的 Hub 时给它的环境变量：凭据存在哪里。正式安装用 Hub 自己的缺省，或者它的启动配置里写的。
    pub fn hub_environment(&self) -> Vec<(&'static str, String)> {
        let prefix = ("AMAI_HUB_KEYRING_PREFIX", self.hub_keyring_prefix());
        match self.0 {
            Variant::Official => Vec::new(),
            Variant::Dev => vec![prefix],
            // 存在它自己的数据目录里：测试不能在用户的凭据存储里留下条目。
            Variant::Test(_) => vec![prefix, ("AMAI_HUB_SECRETS", "file".into())],
        }
    }

    // MARK: 进程间

    /// 允许其他设备连接时 Hub 监听的端口。各实例不同，可以同时打开；正式安装的与输入地址时省略的端口相同。
    pub fn hub_network_port(&self) -> u16 {
        match &self.0 {
            Variant::Official => 47800,
            Variant::Dev => 47810,
            Variant::Test(name) => {
                let digest = Sha256::digest(name.as_bytes());
                48000 + u16::from_be_bytes([digest[0], digest[1]]) % 1000
            }
        }
    }

    // MARK: 本机的 Amai Agent

    /// 装在这台设备上的 Agent 的数据目录，在用户的主目录下。
    pub fn agent_directory_name(&self) -> String {
        self.name(".amai-agent", ".amai-agent-dev", |name| format!(".amai-agent-test-{name}"))
    }

    /// 第一次安装 Agent 时让它监听的端口。各实例不同，可以同时运行。
    pub fn agent_port(&self) -> u16 {
        match self.0 {
            Variant::Official => 7717,
            Variant::Dev => 7727,
            Variant::Test(_) => self.hub_network_port() + 1000,
        }
    }

    /// 短名：放在 `/tmp` 与用户临时目录里的东西以它开头。
    pub fn short_name(&self) -> String {
        self.name("amai", "amai-dev", |name| format!("amai-test-{name}"))
    }

    fn name(&self, official: &str, dev: &str, test: impl FnOnce(&str) -> String) -> String {
        match &self.0 {
            Variant::Official => official.to_owned(),
            Variant::Dev => dev.to_owned(),
            Variant::Test(name) => test(name),
        }
    }
}

/// 各实例的目录所在的位置，由外壳按系统给出。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BaseDirectories {
    /// 应用数据：`~/Library/Application Support` 或 `%LOCALAPPDATA%`。
    pub app_data: PathBuf,
    /// 用户的主目录，路径开头的 `~` 展开成它。
    pub home: PathBuf,
}

impl BaseDirectories {
    /// 按环境变量推导。连主目录都不知道时为 `None`：宁可启动失败，也不把数据写到猜出来的位置。
    pub fn from_environment(os: Os, environment: Environment) -> Option<Self> {
        match os {
            Os::MacOs => {
                let home = PathBuf::from(environment("HOME")?);
                Some(Self { app_data: home.join("Library").join("Application Support"), home })
            }
            Os::Windows => {
                let home = PathBuf::from(environment("USERPROFILE")?);
                let app_data = environment("LOCALAPPDATA").map(PathBuf::from);
                Some(Self { app_data: app_data.unwrap_or_else(|| home.join("AppData").join("Local")), home })
            }
        }
    }

    /// 展开开头的 `~`。`~其他用户` 的写法不支持，原样当作相对路径。
    pub fn expand(&self, path: &str) -> PathBuf {
        match path.strip_prefix('~') {
            Some("") => self.home.clone(),
            Some(rest) if rest.starts_with(['/', '\\']) => {
                let rest = Path::new(rest.trim_start_matches(['/', '\\']));
                // 逐段拼接：Windows 上写 `/` 也认得，但拼出来的路径要用统一的分隔符。
                self.home.components().chain(rest.components()).collect()
            }
            _ => PathBuf::from(path),
        }
    }
}

/// 应用自己的目录布局（docs/architecture.md §4）。记忆的导出目录不在这里，它属于用户。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NodePaths {
    root: PathBuf,
    os: Os,
}

impl NodePaths {
    /// 数据根目录的显式位置，给隔离的验证用；正式运行不设。
    pub const ROOT_ENVIRONMENT_KEY: &'static str = "AMAI_SUPPORT_DIR";

    pub fn new(root: impl AsRef<Path>, os: Os) -> Self {
        Self { root: normalized(root.as_ref()), os }
    }

    /// 这个实例的数据根目录：环境变量里显式给出的优先。
    pub fn locate(instance: &Instance, base: &BaseDirectories, os: Os, environment: Environment) -> Self {
        let root = match environment(Self::ROOT_ENVIRONMENT_KEY) {
            Some(explicit) => base.expand(&explicit),
            None => base.app_data.join(instance.support_directory_name()),
        };
        Self::new(root, os)
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn os(&self) -> Os {
        self.os
    }

    pub fn config(&self) -> PathBuf {
        self.root.join("config.json")
    }

    /// 设备偏好的文件。macOS 的偏好在系统的偏好域里，不用它。
    pub fn preferences(&self) -> PathBuf {
        self.root.join("preferences.json")
    }

    /// 原始画面的短期缓冲。
    pub fn raw(&self) -> PathBuf {
        self.root.join("raw")
    }

    pub fn logs(&self) -> PathBuf {
        self.root.join("logs")
    }

    pub fn outbox(&self) -> PathBuf {
        self.root.join("outbox")
    }

    /// 连接过的远程 Hub 在这台设备上的目录，每个 Hub 一个。
    pub fn remote_hubs(&self) -> PathBuf {
        self.root.join("remote-hubs")
    }

    /// 本机 Hub 的数据目录。macOS 上沿用早先应用自己的数据库所在的位置，Hub 在原处接管。
    pub fn hub_data(&self) -> PathBuf {
        self.root.join(match self.os {
            Os::MacOs => "store",
            Os::Windows => "host",
        })
    }

    /// 只建 Node 自己写的目录。其余的由用到它们的模块在第一次写入时建立。
    pub fn create(&self) -> io::Result<()> {
        for directory in [&self.root, &self.raw(), &self.logs()] {
            std::fs::create_dir_all(directory)?;
        }
        Ok(())
    }
}

/// 同一台设备上的程序怎样连接 Hub。只有当前用户能连接。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LocalEndpoint {
    /// Unix socket 的路径。
    Socket(PathBuf),
    /// Windows 的命名管道。
    Pipe(String),
}

impl LocalEndpoint {
    /// 数据目录在 `data_directory` 的 Hub 缺省的端点，与它自己推导出的相同。
    pub fn in_directory(data_directory: &Path, os: Os) -> Self {
        match os {
            Os::MacOs => Self::Socket(data_directory.join(HubLayout::SOCKET)),
            Os::Windows => Self::Pipe(pipe_name(&data_directory.to_string_lossy())),
        }
    }

    /// 设置里写的端点：socket 的路径，或 `\\.\pipe\…`。
    pub fn parse(text: &str, base: &BaseDirectories) -> Self {
        let is_pipe = text.get(..PIPE_PREFIX.len()).is_some_and(|start| start.eq_ignore_ascii_case(PIPE_PREFIX));
        if is_pipe { Self::Pipe(text.to_owned()) } else { Self::Socket(base.expand(text)) }
    }

    /// 交给 `amai-hub --socket` 的写法。
    pub fn as_os_str(&self) -> &OsStr {
        match self {
            Self::Socket(path) => path.as_os_str(),
            Self::Pipe(name) => name.as_ref(),
        }
    }
}

/// 由应用启动与监管的 Hub 的位置。应用与外部 MCP 的转发程序用同一套推导。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HubLayout {
    pub data_directory: PathBuf,
    /// 运行用的文件：启动配置、进程号、监管锁。
    pub run_directory: PathBuf,
    pub log_directory: PathBuf,
    pub endpoint: LocalEndpoint,
    /// 数据目录的路径太长、放不下 socket 时改用的 `/tmp` 目录。启动前要确认它只属于当前用户。
    pub short_socket_directory: Option<PathBuf>,
}

impl HubLayout {
    /// `sun_path` 是 104 字节，含结尾的 0。
    pub const SOCKET_PATH_LIMIT: usize = 103;

    const SOCKET: &'static str = "host.sock";
    /// 对外 MCP 的 socket。由 Hub 从 [`Self::SOCKET`] 推导出来，放在一起。
    const MCP_SOCKET: &'static str = "host-mcp.sock";
    /// 早先随应用启动的推理服务的 socket。仍算进长度限制里：目录的位置要与已经安装的版本推导出的相同。
    const LEGACY_INFERENCE_SOCKET: &'static str = "inference.sock";

    /// `uid` 是当前用户的编号，只在 macOS 上有意义。
    pub fn new(paths: &NodePaths, instance: &Instance, uid: u32) -> Self {
        let data_directory = paths.hub_data();
        let (endpoint, short_socket_directory) = match paths.os {
            Os::MacOs => {
                let short = (!Self::fits(&data_directory)).then(|| {
                    let digest = Sha256::digest(data_directory.to_string_lossy().as_bytes());
                    let prefix = instance.short_name();
                    PathBuf::from(format!("/tmp/{prefix}-{uid}-{}", hex::encode(&digest[..4])))
                });
                let socket = short.as_ref().unwrap_or(&data_directory).join(Self::SOCKET);
                (LocalEndpoint::Socket(socket), short)
            }
            Os::Windows => (LocalEndpoint::in_directory(&data_directory, Os::Windows), None),
        };
        Self {
            run_directory: paths.root.join("host-run"),
            log_directory: paths.logs(),
            data_directory,
            endpoint,
            short_socket_directory,
        }
    }

    /// 设备密钥在凭据存储里的账户名。
    pub fn device_key_account(&self) -> String {
        self.endpoint.as_os_str().to_string_lossy().into_owned()
    }

    pub fn config_file(&self) -> PathBuf {
        self.run_directory.join("host.toml")
    }

    pub fn pid_file(&self) -> PathBuf {
        self.run_directory.join("host.pid")
    }

    /// 监管者运行期间持有它。外部 MCP 的转发程序见到它被持有时不另起 Hub，只等应用的。
    pub fn supervisor_lock_file(&self) -> PathBuf {
        self.run_directory.join("supervisor.lock")
    }

    pub fn log_file(&self) -> PathBuf {
        self.log_directory.join("host.log")
    }

    fn fits(directory: &Path) -> bool {
        [Self::SOCKET, Self::MCP_SOCKET, Self::LEGACY_INFERENCE_SOCKET]
            .iter()
            .all(|name| directory.join(name).as_os_str().len() <= Self::SOCKET_PATH_LIMIT)
    }
}

const PIPE_PREFIX: &str = r"\\.\pipe\";

/// 与 `amai-hub` 的缺省相同（src/hub/internal/localipc）：外部 MCP 的转发程序不经过应用也算得出来。
/// 名字由数据目录得出，不同数据目录上的 Hub 可以同时运行；路径不分大小写。
fn pipe_name(data_directory: &str) -> String {
    // 逐个字符取简单映射，与 Go 的 `strings.ToLower` 一致。整个字符串一起转换时，个别字母（İ、词尾的 Σ）的结果不同。
    let folded: String = data_directory.chars().map(|c| c.to_lowercase().next().unwrap_or(c)).collect();
    format!("{PIPE_PREFIX}amai-hub-{}", hex::encode(&Sha256::digest(folded.as_bytes())[..8]))
}

/// 去掉路径里的 `.` 与 `..`，不访问文件系统。路径的写法要唯一：socket 的短目录由它的散列得出。
fn normalized(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const SUPPORT: &str = "/Users/someone/Library/Application Support";

    fn no_environment(_: &str) -> Option<String> {
        None
    }

    fn base() -> BaseDirectories {
        BaseDirectories { app_data: SUPPORT.into(), home: "/Users/someone".into() }
    }

    fn names(instance: &Instance) -> [String; 9] {
        [
            instance.bundle_identifier(),
            instance.display_name(),
            instance.support_directory_name(),
            instance.external_hub_directory_name(),
            instance.default_memory_root(),
            instance.hub_keyring_prefix(),
            instance.hub_device_key_service(),
            instance.hub_network_port().to_string(),
            instance.short_name(),
        ]
    }

    #[test]
    fn every_instance_has_its_own_agent() {
        let test = Instance::test("takeover").unwrap();
        let places = [Instance::official(), Instance::dev(), test.clone()]
            .map(|instance| (instance.agent_directory_name(), instance.agent_port()));
        let expected = [(".amai-agent", 7717), (".amai-agent-dev", 7727), (".amai-agent-test-takeover", 49834)];
        assert_eq!(places, expected.map(|(directory, port)| (directory.to_owned(), port)));
        assert_eq!(test.agent_port(), test.hub_network_port() + 1000);
    }

    #[test]
    fn installed_instances_keep_every_name_already_on_users_machines() {
        assert_eq!(
            names(&Instance::official()),
            [
                "com.amai.app",
                "Amai",
                "Amai",
                "Amai-Host",
                "~/.amai/memory",
                "com.amai.host",
                "Amai Host Client",
                "47800",
                "amai"
            ]
        );
        assert_eq!(
            names(&Instance::dev()),
            [
                "com.amai.app.dev",
                "Amai Dev",
                "Amai-Dev",
                "Amai-Dev-Host",
                "~/.amai-dev/memory",
                "com.amai.host.dev",
                "Amai Dev Host Client",
                "47810",
                "amai-dev"
            ]
        );
        for instance in [Instance::official(), Instance::dev()] {
            assert_eq!(instance.secret_service_prefix(), instance.bundle_identifier());
        }
    }

    #[test]
    fn instances_share_nothing() {
        let instances =
            [Instance::official(), Instance::dev(), Instance::test("one").unwrap(), Instance::test("two").unwrap()];
        for (i, a) in instances.iter().enumerate() {
            for b in &instances[i + 1..] {
                for (left, right) in names(a).iter().zip(names(b)) {
                    assert_ne!(*left, right, "{} and {}", a.id(), b.id());
                }
                let (left, right) = (
                    NodePaths::locate(a, &base(), Os::MacOs, &no_environment),
                    NodePaths::locate(b, &base(), Os::MacOs, &no_environment),
                );
                assert!(!left.root().starts_with(right.root()) && !right.root().starts_with(left.root()));
                let (left, right) = (base().expand(&a.default_memory_root()), base().expand(&b.default_memory_root()));
                assert!(!left.starts_with(&right) && !right.starts_with(&left));
            }
        }
    }

    #[test]
    fn only_the_official_hub_uses_the_official_credentials() {
        let prefix = |value: &str| ("AMAI_HUB_KEYRING_PREFIX", value.to_owned());
        assert_eq!(Instance::official().hub_environment(), []);
        assert_eq!(Instance::dev().hub_environment(), [prefix("com.amai.host.dev")]);
        let test = Instance::test("one").unwrap().hub_environment();
        assert_eq!(test, [prefix("com.amai.host.test-one"), ("AMAI_HUB_SECRETS", "file".to_owned())]);
    }

    #[test]
    fn test_instance_names_are_restricted() {
        for name in ["", "Upper", "a/b", "a b", "..", &"x".repeat(25)] {
            assert_eq!(Instance::test(name), None, "{name:?}");
        }
        let instance = Instance::test("node-support").unwrap();
        assert_eq!(Instance::parse(&instance.id()), Some(instance));
    }

    #[test]
    fn the_package_decides_before_the_environment() {
        let environment = |value: &'static str| move |_: &str| Some(value.to_owned());
        assert_eq!(Instance::resolve(Some("official"), &environment("dev")), Instance::official());
        assert_eq!(Instance::resolve(Some("dev"), &environment("official")), Instance::dev());
        assert_eq!(Instance::resolve(None, &environment("Official")), Instance::official());
        assert_eq!(Instance::resolve(None, &environment("test-ci")), Instance::test("ci").unwrap());
        // 没有写明、写错了，都不会碰到正式的数据。
        assert_eq!(Instance::resolve(None, &no_environment), Instance::dev());
        assert_eq!(Instance::resolve(Some("staging"), &environment("official")), Instance::dev());
    }

    #[test]
    fn base_directories_come_from_the_environment() {
        let macos = |key: &str| (key == "HOME").then(|| "/Users/someone".to_owned());
        assert_eq!(BaseDirectories::from_environment(Os::MacOs, &macos), Some(base()));
        assert_eq!(BaseDirectories::from_environment(Os::MacOs, &no_environment), None);
        assert_eq!(BaseDirectories::from_environment(Os::Windows, &macos), None);

        let windows = |key: &str| match key {
            "USERPROFILE" => Some("/c/users/someone".to_owned()),
            "LOCALAPPDATA" => Some("/d/local".to_owned()),
            _ => None,
        };
        let directories = BaseDirectories::from_environment(Os::Windows, &windows).unwrap();
        assert_eq!(directories.app_data, PathBuf::from("/d/local"));
        let paths = NodePaths::locate(&Instance::official(), &directories, Os::Windows, &no_environment);
        assert_eq!(paths.root(), Path::new("/d/local/Amai"));
        assert_eq!(paths.hub_data(), Path::new("/d/local/Amai/host"));
        assert_eq!(directories.expand("~/.amai/memory"), PathBuf::from("/c/users/someone/.amai/memory"));

        let without_local = |key: &str| (key == "USERPROFILE").then(|| "/c/users/someone".to_owned());
        let directories = BaseDirectories::from_environment(Os::Windows, &without_local).unwrap();
        assert_eq!(directories.app_data, PathBuf::from("/c/users/someone/AppData/Local"));
    }

    #[test]
    fn only_a_leading_tilde_is_expanded() {
        assert_eq!(base().expand("~"), PathBuf::from("/Users/someone"));
        assert_eq!(base().expand("~/"), PathBuf::from("/Users/someone"));
        assert_eq!(base().expand("~//notes"), PathBuf::from("/Users/someone/notes"));
        assert_eq!(base().expand("/data/~x"), PathBuf::from("/data/~x"));
        assert_eq!(base().expand("~other/notes"), PathBuf::from("~other/notes"));
    }

    #[test]
    fn an_explicit_root_overrides_the_instance() {
        let environment =
            |key: &str| (key == NodePaths::ROOT_ENVIRONMENT_KEY).then(|| "~/verify/./x/../amai".to_owned());
        let paths = NodePaths::locate(&Instance::official(), &base(), Os::MacOs, &environment);
        assert_eq!(paths.root(), Path::new("/Users/someone/verify/amai"));
    }

    /// 期望的路径是 Unix 的写法。
    #[cfg(unix)]
    mod macos {
        use super::*;

        fn layout(root: &str, instance: &Instance) -> HubLayout {
            HubLayout::new(&NodePaths::new(root, Os::MacOs), instance, 501)
        }

        fn socket(path: String) -> LocalEndpoint {
            LocalEndpoint::Socket(path.into())
        }

        #[test]
        fn sockets_live_in_the_data_directory_when_they_fit() {
            for (instance, name) in [(Instance::official(), "Amai"), (Instance::dev(), "Amai-Dev")] {
                let root = format!("{SUPPORT}/{name}");
                let layout = layout(&root, &instance);
                assert_eq!(layout.data_directory, PathBuf::from(format!("{root}/store")));
                assert_eq!(layout.endpoint, socket(format!("{root}/store/host.sock")));
                assert_eq!(layout.device_key_account(), format!("{root}/store/host.sock"));
                assert_eq!(layout.short_socket_directory, None);
                assert_eq!(layout.run_directory, PathBuf::from(format!("{root}/host-run")));
                assert_eq!(layout.config_file(), PathBuf::from(format!("{root}/host-run/host.toml")));
                assert_eq!(layout.supervisor_lock_file(), PathBuf::from(format!("{root}/host-run/supervisor.lock")));
                assert_eq!(layout.pid_file(), PathBuf::from(format!("{root}/host-run/host.pid")));
                assert_eq!(layout.log_file(), PathBuf::from(format!("{root}/logs/host.log")));
            }
        }

        #[test]
        fn long_homes_fall_back_to_a_short_per_user_directory() {
            let support = format!("/Users/{}/Library/Application Support", "x".repeat(60));
            let official = layout(&format!("{support}/Amai"), &Instance::official());
            assert_eq!(official.data_directory, PathBuf::from(format!("{support}/Amai/store")));
            // 与已经安装的版本推导出的是同一个目录：外部 MCP 的转发程序可能还是旧的。
            assert_eq!(official.endpoint, socket("/tmp/amai-501-1e43ee5f/host.sock".into()));
            assert_eq!(layout(&format!("{support}/Amai"), &Instance::official()), official);

            let dev = layout(&format!("{support}/Amai-Dev"), &Instance::dev());
            assert!(dev.device_key_account().starts_with("/tmp/amai-dev-501-"));

            let longest = Instance::test(&"y".repeat(24)).unwrap();
            let layout = HubLayout::new(&NodePaths::new(format!("{support}/z"), Os::MacOs), &longest, u32::MAX);
            assert!(HubLayout::fits(layout.short_socket_directory.as_deref().unwrap()));
        }
    }

    #[test]
    fn the_limit_counts_bytes_and_includes_the_longest_socket_name() {
        // 最长的是 inference.sock（14 字节，加上分隔符）。
        let longest = HubLayout::SOCKET_PATH_LIMIT - 15;
        assert!(HubLayout::fits(Path::new(&"a".repeat(longest))));
        assert!(!HubLayout::fits(Path::new(&"a".repeat(longest + 1))));
        assert!(!HubLayout::fits(Path::new(&"字".repeat(longest / 3 + 1))));
    }

    #[test]
    fn windows_uses_the_pipe_the_hub_would_pick_by_itself() {
        // 期望值由 Go 的同一算式给出（src/hub/internal/localipc 的 Default）。
        for (directory, name) in [
            (r"C:\Users\someone\AppData\Local\Amai\host", r"\\.\pipe\amai-hub-fbb68beac88c2cf4"),
            (r"c:\users\SOMEONE\AppData\Local\Amai\host", r"\\.\pipe\amai-hub-fbb68beac88c2cf4"),
            (r"C:\Users\İΣ\AppData\Local\Amai\host", r"\\.\pipe\amai-hub-8fcdfdded67c472d"),
        ] {
            assert_eq!(pipe_name(directory), name);
        }
        let layout = HubLayout::new(&NodePaths::new("/local/Amai", Os::Windows), &Instance::official(), 0);
        let LocalEndpoint::Pipe(name) = &layout.endpoint else { panic!("{:?}", layout.endpoint) };
        assert_eq!((layout.device_key_account(), layout.short_socket_directory), (name.clone(), None));
    }

    #[test]
    fn creating_the_layout_leaves_legacy_directories_alone() {
        let temporary = tempfile::tempdir().unwrap();
        let paths = NodePaths::new(temporary.path().join("Amai"), Os::MacOs);
        paths.create().unwrap();
        let mut created: Vec<_> =
            std::fs::read_dir(paths.root()).unwrap().map(|entry| entry.unwrap().file_name()).collect();
        created.sort();
        assert_eq!(created, ["logs", "raw"]);
    }
}
