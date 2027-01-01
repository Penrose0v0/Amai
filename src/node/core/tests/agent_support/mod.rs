//! 这些测试对着的 Agent：缺省是 `amai_node_core::agent::testing::FakeAgent`；给出真的 amai-agent 时换成它。
//!
//! ```sh
//! AMAI_AGENT_BIN=<amai-agent 的路径>   旁边要有同一份源码编出来的 mock-acp（它的模拟执行层，不调用模型）
//! AMAI_E2E_RUNTIME=<装好的 ACPX>       amai-agent 的检出里 make e2e 装好的 .amai-agent/e2e/runtime
//! ```
//!
//! 真的 Agent 用临时的数据目录、临时的 HOME 与空闲的端口，不经 launchd，不碰用户自己的那一个。
#![allow(dead_code)]

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::Duration;

use amai_node_core::agent::testing::{FakeAgent, PAIRING_CODE};
use amai_node_core::agent::{Agent, AgentEndpoint, Attachment, ExchangeStatus, Outgoing, SendError, Timing};
use tokio::time::{Instant, sleep};

use crate::hub_support::tls::{Identity, TlsListener};

pub enum Server {
    Fake(FakeAgent),
    Real(RealAgent),
}

impl Server {
    pub async fn start() -> Self {
        match std::env::var_os("AMAI_AGENT_BIN") {
            Some(program) => Self::Real(RealAgent::start(program.into())),
            None => Self::Fake(FakeAgent::start().await),
        }
    }

    pub fn endpoint(&self) -> AgentEndpoint {
        match self {
            Self::Fake(agent) => agent.endpoint(),
            Self::Real(agent) => AgentEndpoint::Local { port: agent.port, token_file: agent.token_file() },
        }
    }

    pub fn token_file(&self) -> PathBuf {
        match self {
            Self::Fake(agent) => agent.token_file(),
            Self::Real(agent) => agent.token_file(),
        }
    }

    pub fn stop(&self) {
        match self {
            Self::Fake(agent) => agent.stop(),
            Self::Real(agent) => agent.end("TERM"),
        }
    }

    /// 不给它收尾的机会。
    pub fn crash(&self) {
        match self {
            Self::Fake(agent) => agent.stop(),
            Self::Real(agent) => agent.end("KILL"),
        }
    }

    pub async fn restart(&self) {
        match self {
            Self::Fake(agent) => agent.restart().await,
            Self::Real(agent) => agent.launch(),
        }
    }

    pub fn freeze(&self) {
        match self {
            Self::Fake(agent) => agent.freeze(),
            Self::Real(agent) => agent.signal("STOP"),
        }
    }

    pub fn unfreeze(&self) {
        match self {
            Self::Fake(agent) => agent.unfreeze(),
            Self::Real(agent) => agent.signal("CONT"),
        }
    }

    /// 给其他设备的地址。
    pub async fn remote_address(&self) -> String {
        match self {
            Self::Fake(agent) => serve_tls(agent).await,
            Self::Real(agent) => format!("127.0.0.1:{}", agent.remote_port),
        }
    }

    /// 那台机器上为 `name` 显示的验证码。
    pub async fn pairing_code(&self, name: &str) -> String {
        let Self::Real(agent) = self else { return PAIRING_CODE.into() };
        let shown: Vec<serde_json::Value> = serde_json::from_str(&agent.get("/v1/pairing")).unwrap();
        let shown = shown.iter().find(|shown| shown["name"] == name).expect("a request with this name");
        shown["code"].as_str().unwrap().into()
    }
}

/// 让假的 Agent 也经 TLS 接受连接。
pub async fn serve_tls(agent: &FakeAgent) -> String {
    let identity = Identity::generate();
    let fingerprint = identity.fingerprint();
    let listener = TlsListener::bind(identity).await;
    let address = listener.address().to_string();
    let agent = agent.clone();
    tokio::spawn(async move {
        loop {
            if let Ok(stream) = listener.accept().await {
                tokio::spawn(agent.clone().serve(stream, Some(fingerprint)));
            }
        }
    });
    address
}

pub struct RealAgent {
    root: tempfile::TempDir,
    program: PathBuf,
    port: u16,
    remote_port: u16,
    process: Mutex<Option<Child>>,
}

impl RealAgent {
    fn start(program: PathBuf) -> Self {
        // 执行层的套接字路径有长度上限，不能放在系统的临时目录里。
        let root = tempfile::Builder::new().prefix("amai-agent-test-").tempdir_in("/tmp").unwrap();
        for directory in ["agent", "user", "mock"] {
            std::fs::create_dir(root.path().join(directory)).unwrap();
        }
        let runtime = std::env::var_os("AMAI_E2E_RUNTIME").expect("AMAI_E2E_RUNTIME is not set");
        let copied = Command::new("cp").arg("-Rc").arg(runtime).arg(root.path().join("agent/runtime")).status();
        assert!(copied.unwrap().success(), "cannot copy the runtime");
        let free_port = || std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let (port, remote_port) = (free_port(), free_port());
        let mock = program.with_file_name("mock-acp");
        let (mock, sessions) = (mock.display(), root.path().join("mock"));
        let mut config = format!(
            "default_backend = \"one\"\nwarm_ttl = \"1s\"\n[server]\n\
             listen = \"127.0.0.1:{port}\"\nremote = \"127.0.0.1:{remote_port}\"\n"
        );
        for name in ["one", "two"] {
            config += &format!(
                "[backends.{name}]\nargv = [\"{mock}\", \"{name}\"]\nenv = {{ MOCK_ACP_DIR = \"{}\" }}\n",
                sessions.display()
            );
        }
        std::fs::write(root.path().join("agent/config.toml"), config).unwrap();
        let agent = Self { root, program, port, remote_port, process: Mutex::default() };
        agent.launch();
        agent
    }

    fn token_file(&self) -> PathBuf {
        self.root.path().join("agent/credentials/api-token")
    }

    fn get(&self, path: &str) -> String {
        let token = std::fs::read_to_string(self.token_file()).unwrap();
        let mut stream = std::net::TcpStream::connect(("127.0.0.1", self.port)).unwrap();
        write!(stream, "GET {path} HTTP/1.0\r\nAuthorization: Bearer {}\r\n\r\n", token.trim()).unwrap();
        let mut reply = String::new();
        stream.read_to_string(&mut reply).unwrap();
        reply.split_once("\r\n\r\n").unwrap().1.into()
    }

    fn launch(&self) {
        // 配对时它会弹出一个对话框显示验证码：测试不打扰用这台机器的人，验证码从接口读。
        const QUIET: &str = r#"(version 1)(allow default)(deny process-exec (literal "/usr/bin/osascript"))"#;
        let mut command = Command::new("/usr/bin/sandbox-exec");
        command.args(["-p", QUIET]).arg(&self.program).arg("serve");
        command.env("AMAI_AGENT_HOME", self.root.path().join("agent")).env("HOME", self.root.path().join("user"));
        command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        *self.process.lock().unwrap() = Some(command.spawn().unwrap());
    }

    fn signal(&self, name: &str) {
        if let Some(process) = &*self.process.lock().unwrap() {
            Command::new("kill").arg(format!("-{name}")).arg(process.id().to_string()).status().unwrap();
        }
    }

    fn end(&self, signal: &str) {
        self.signal(signal);
        if let Some(mut process) = self.process.lock().unwrap().take() {
            process.wait().unwrap();
        }
    }
}

impl Drop for RealAgent {
    fn drop(&mut self) {
        self.signal("CONT");
        self.end("TERM");
        // ACPX 的后台进程过一会儿才退出，退出时还会写一次状态文件。
        let root: &Path = self.root.path();
        let _ = Command::new("/bin/sh").args(["-c", "sleep 4; rm -rf \"$0\""]).arg(root).spawn();
        self.root.disable_cleanup(true);
    }
}

pub fn quick() -> Timing {
    let backoff = [100, 300].map(Duration::from_millis).into();
    Timing { backoff, patience: Duration::from_secs(2), ..Timing::default() }
}

/// 等到成立为止。
pub async fn until(what: &str, mut condition: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while !condition() {
        assert!(Instant::now() < deadline, "timed out waiting for: {what}");
        sleep(Duration::from_millis(10)).await;
    }
}

/// 一个客户端：连着的 Agent 与面板里的对话。
#[derive(Clone)]
pub struct Panel(pub Agent);

impl Panel {
    pub fn new(server: &Server) -> Self {
        Self::patient(server, Duration::from_secs(15))
    }

    pub fn patient(server: &Server, patience: Duration) -> Self {
        let agent = Agent::new(quick(), patience);
        agent.use_endpoint(Some(server.endpoint()));
        Self(agent)
    }

    pub async fn connected(&self) {
        until("connected", || self.0.is_connected()).await;
    }

    pub async fn say(&self, said: Outgoing) -> Result<(), SendError> {
        self.0.send(said, async { Attachment::default() }).await
    }

    pub async fn send(&self, text: &str) -> Result<(), SendError> {
        self.say(Outgoing::new(text)).await
    }

    pub async fn retry(&self, text: &str) -> Result<(), SendError> {
        self.say(Outgoing { retry: true, ..Outgoing::new(text) }).await
    }

    pub async fn idle(&self) {
        until("idle", || !self.0.is_busy()).await;
    }

    pub async fn ask(&self, text: &str) {
        self.send(text).await.unwrap();
        self.idle().await;
    }

    pub async fn question(&self) -> amai_node_core::agent::Question {
        until("question", || !self.0.questions().is_empty()).await;
        self.0.questions().remove(0)
    }

    pub fn texts(&self) -> Vec<(String, String)> {
        let exchanges = self.0.chat().exchanges;
        exchanges.iter().map(|exchange| (exchange.question.clone(), exchange.answer.clone())).collect()
    }

    pub fn statuses(&self) -> Vec<ExchangeStatus> {
        self.0.chat().exchanges.iter().map(|exchange| exchange.status).collect()
    }
}

pub fn pairs(expected: &[(&str, &str)]) -> Vec<(String, String)> {
    expected.iter().map(|(question, answer)| ((*question).into(), (*answer).into())).collect()
}
