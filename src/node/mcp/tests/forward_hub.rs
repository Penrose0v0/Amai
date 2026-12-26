//! 从外部 Agent 的角度走一遍：启动 `amai-mcp`，经 stdio 列出工具。隔离启动 `AMAI_HUB_BIN` 指向的程序，没有设置时跳过。

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use amai_node_core::hub::HubClient;
use amai_node_core::hub::auth::LocalTokenAuthenticator;
use amai_node_core::hub::client::ClientInfo;
use amai_node_core::hub::mcp_tokens::McpTokens;
use amai_node_core::hub::supervisor::{HubProcessPhase, HubProgram, HubSupervisor, SupervisorConfig};
use amai_node_core::hub::testing::{HUB_BINARY, IsolatedHub, local_endpoint};
use amai_node_core::instance::{HubLayout, Instance, NodePaths, Os};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time::{sleep, timeout};

const SOON: Duration = Duration::from_secs(60);

/// 一份隔离的安装：两个程序装在一起，数据与主目录都在自己的临时目录里。
struct Installation {
    directory: tempfile::TempDir,
    instance: Instance,
    paths: NodePaths,
    layout: HubLayout,
}

impl Installation {
    fn new() -> Option<Self> {
        let Some(hub) = IsolatedHub::binary() else {
            eprintln!("skipped: {HUB_BINARY} is not set");
            return None;
        };
        let directory = tempfile::tempdir().unwrap();
        let path = |name: &str| directory.path().join(name);
        for name in ["home", "app"] {
            std::fs::create_dir(path(name)).unwrap();
        }
        for (program, name) in [(hub, "amai-hub"), (env!("CARGO_BIN_EXE_amai-mcp").into(), "amai-mcp")] {
            std::fs::copy(program, path("app").join(name).with_extension(std::env::consts::EXE_EXTENSION)).unwrap();
        }
        let instance = Instance::test("mcp").unwrap();
        let paths = NodePaths::new(path("Amai"), Os::CURRENT);
        let layout = HubLayout::new(&paths, &instance, amai_node_platform::uid());
        Some(Self { directory, instance, paths, layout })
    }

    fn program(&self, name: &str) -> PathBuf {
        self.directory.path().join("app").join(name).with_extension(std::env::consts::EXE_EXTENSION)
    }

    /// 把主目录换掉的环境变量，再加上不备份。
    fn environment(&self) -> Vec<(String, String)> {
        let text = |path: &Path| path.to_str().unwrap().to_owned();
        let home = text(&self.directory.path().join("home"));
        let mut variables: Vec<_> = ["HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA"]
            .map(|variable| (variable.to_owned(), home.clone()))
            .into();
        variables.push(("AMAI_HUB_BACKUP_DIR".into(), "off".into()));
        variables
    }

    /// 像应用那样监管一个 Hub，等到它就绪。
    async fn run_hub(&self) -> HubSupervisor {
        let program = HubProgram {
            executable: self.program("amai-hub"),
            arguments: ["--memory-generation=off", "--exit-with-parent"].map(Into::into).into(),
            environment: self.environment(),
        };
        let memory = self.directory.path().join("memory");
        let config = SupervisorConfig::new(program, self.layout.clone(), &self.instance, &self.paths, memory);
        let info = ClientInfo { version: "test".into(), platform: std::env::consts::OS };
        let supervisor = HubSupervisor::start(config, &self.client(), info);
        let mut phase = supervisor.subscribe();
        let ready = phase.wait_for(|phase| match phase {
            HubProcessPhase::Failed(failure) => panic!("{failure:?}"),
            phase => matches!(phase, HubProcessPhase::Running { .. }),
        });
        timeout(SOON, ready).await.expect("the hub did not become ready").unwrap();
        supervisor
    }

    fn client(&self) -> HubClient {
        let token = LocalTokenAuthenticator::new(&self.layout.data_directory);
        HubClient::new(local_endpoint(&self.layout.endpoint), Arc::new(token))
    }

    /// 像用户的 Agent 那样启动。
    fn agent(&self, client: &str) -> Agent {
        let mut command = Command::new(self.program("amai-mcp"));
        for (variable, _) in std::env::vars_os().filter(|(name, _)| name.to_string_lossy().starts_with("AMAI_")) {
            command.env_remove(variable);
        }
        command.args(["--client", client]).envs(self.environment());
        command.env("AMAI_INSTANCE", self.instance.id()).env("AMAI_SUPPORT_DIR", self.paths.root());
        command.env("AMAI_MCP_HUB_IDLE", "300ms");
        command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
        let mut process = command.spawn().unwrap();
        let output = BufReader::new(process.stdout.take().unwrap()).lines();
        Agent { input: process.stdin.take().unwrap(), output, process }
    }

    /// 没有进程在使用数据目录。
    fn is_vacant(&self) -> bool {
        std::fs::File::open(self.layout.data_directory.join("host.lock")).unwrap().try_lock().is_ok()
    }
}

struct Agent {
    input: ChildStdin,
    output: Lines<BufReader<ChildStdout>>,
    process: Child,
}

impl Agent {
    async fn send(&mut self, message: Value) {
        self.input.write_all(format!("{message}\n").as_bytes()).await.unwrap();
    }

    async fn call(&mut self, id: u32, method: &str, parameters: Value) -> Value {
        self.send(json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": parameters })).await;
        let answer = async {
            loop {
                let line = self.output.next_line().await.unwrap().expect("amai-mcp ended");
                let message: Value = serde_json::from_str(&line).unwrap();
                if message["id"] == id {
                    return message["result"].clone();
                }
            }
        };
        timeout(SOON, answer).await.expect("no answer")
    }

    /// 握手并列出工具，再像 Agent 退出时那样关掉输入。
    async fn tools(mut self) -> Vec<String> {
        let client = json!({ "name": "test", "version": "1" });
        let hello = json!({ "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": client });
        assert_eq!(self.call(1, "initialize", hello).await["serverInfo"]["name"], "amai");
        self.send(json!({ "jsonrpc": "2.0", "method": "notifications/initialized" })).await;
        let listed = self.call(2, "tools/list", json!({})).await;
        drop(self.input);
        let ended = timeout(SOON, self.process.wait()).await.expect("amai-mcp did not end with its input").unwrap();
        assert!(ended.success(), "{ended}");
        listed["tools"].as_array().unwrap().iter().map(|tool| tool["name"].as_str().unwrap().to_owned()).collect()
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn an_agent_reaches_the_hub_whether_or_not_the_application_runs() {
    let Some(installation) = Installation::new() else { return };
    let supervisor = installation.run_hub().await;
    let tokens = McpTokens::new(Arc::new(installation.client()), &installation.layout.data_directory, None);
    tokens.before_grant("external:mcp:claude").await.unwrap();

    let tools = installation.agent("claude").tools().await;
    assert!(tools.iter().any(|tool| tool == "search_memory"), "{tools:?}");

    // 应用退出之后由转发的一方按需起一个，用完自行退出。
    supervisor.stop().await;
    assert!(installation.is_vacant());
    assert_eq!(installation.agent("claude").tools().await, tools);
    let gone = async {
        while !installation.is_vacant() {
            sleep(Duration::from_millis(20)).await;
        }
    };
    timeout(SOON, gone).await.expect("the hub started on demand is still running");

    // 没有令牌的客户端：说明怎么办，不启动任何东西。
    let refused = installation.agent("codex").process.wait_with_output().await.unwrap();
    assert_eq!(refused.status.code(), Some(2));
    let reason = String::from_utf8(refused.stderr).unwrap();
    assert!(reason.contains("add access for an MCP client named \"codex\""), "{reason}");
    assert!(installation.is_vacant());
}
