//! 整个 Node：组合根与它接起来的一切都是真的，桌面与系统是假的。
//!
//! 需要 Hub 的测试由 Node 自己启动并监管 `AMAI_HUB_BIN` 指向的程序，没有设置时跳过。

use std::path::PathBuf;
use std::time::Duration;

use amai_contract::hub;
use buffa::Message;
use buffa_types::google::protobuf::FieldMask;
use bytes::Bytes;
use futures::StreamExt;
use http::{Request, StatusCode};
use http_body_util::BodyExt;
use jiff::Timestamp;
use tempfile::TempDir;
use tokio::time::{sleep, timeout};

mod device_control;

use super::shell::{NoShell, RecordingShell};
use super::*;
use crate::agent::LocalAgent;
use crate::clock::SystemClock;
use crate::config::RegionalFormat;
use crate::control::inert;
use crate::geometry::Rect;
use crate::hub::testing::{HUB_BINARY, IsolatedHub, MemorySecrets, local_endpoint};
use crate::image::PixelImage;
use crate::instance::Os;
use crate::perception::capturer::fixtures::{Desk, DeskCodec, Step, vault};
use crate::perception::coordinator::fixtures::{AC, Machine};
use crate::perception::extraction::fixtures::FakeRecognizer;
use crate::perception::spool::fixtures::PlainCodec;
use crate::perception::windows::fixtures::VAULT;
use crate::platform::{AppCatalog, AppInfo, ControlSources, EncodeError, ImageEncoder};
use crate::preferences::{CaptureIntent, MemoryPreferences, capture_intent, set_capture_intent};
use crate::sealed::ImageFormat;
use crate::service::images::ImageFormats;
use pb::RecordingState as State;

mod agent;

const SOON: Duration = Duration::from_secs(60);

/// 画成真正的 JPEG：Hub 要能认出来。
struct JpegImages;

impl ImageEncoder for JpegImages {
    fn format(&self) -> ImageFormat {
        ImageFormat::Jpeg
    }

    fn encode(&self, image: &PixelImage) -> Result<Bytes, EncodeError> {
        let pixels: Vec<u8> = (0..image.height()).flat_map(|y| image.row(y).to_vec()).collect();
        let mut jpeg = Vec::new();
        jpeg_encoder::Encoder::new(&mut jpeg, 80)
            .encode(&pixels, image.width() as u16, image.height() as u16, jpeg_encoder::ColorType::Bgra)
            .map_err(|error| EncodeError(error.to_string()))?;
        Ok(jpeg.into())
    }
}

struct NoApps;

impl AppCatalog for NoApps {
    fn info(&self, _: &str, _: u32) -> Option<AppInfo> {
        None
    }
}

/// 一台设备上的一份安装。数据、偏好与凭据在几次运行之间留着。
struct Installation {
    directory: TempDir,
    hub: PathBuf,
    desk: Desk,
    machine: Arc<Machine>,
    secrets: MemorySecrets,
    preferences: Arc<MemoryPreferences>,
    shell: Arc<RecordingShell>,
    control: ControlSources,
    /// Hub 的 `--mcp-listen`。
    mcp_listen: String,
    agent: Option<LocalAgent>,
}

impl Installation {
    /// 刚装好，还没有打开过。屏幕上有一个编辑器，被排除的应用有一半露在外面。
    fn new(hub: PathBuf) -> Self {
        let directory = tempfile::tempdir().unwrap();
        for name in ["home", "Amai"] {
            std::fs::create_dir(directory.path().join(name)).unwrap();
        }
        let config = serde_json::json!({
            "screen": { "interval": 5, "targetHeight": 720, "recognitionHeight": 720 },
            "exclusions": { "bundleIds": [VAULT], "defaultsRevision": 1000 },
        });
        std::fs::write(directory.path().join("Amai/config.json"), config.to_string()).unwrap();
        let desk = Desk::new();
        desk.change(|scene| scene.windows.push(vault(3, Rect::new(500.0, 300.0, 400.0, 400.0))));
        Self {
            directory,
            hub,
            desk,
            machine: Arc::new(Machine::new(AC, 0.0)),
            secrets: MemorySecrets::default(),
            preferences: Arc::default(),
            shell: Arc::default(),
            control: inert(),
            mcp_listen: "off".into(),
            agent: None,
        }
    }

    fn with_hub() -> Option<Self> {
        let hub = IsolatedHub::binary();
        if hub.is_none() {
            eprintln!("skipped: {HUB_BINARY} is not set");
        }
        hub.map(Self::new)
    }

    /// 应用里的 Hub 起不来。
    fn without_hub() -> Self {
        Self::new("/nowhere/amai-hub".into())
    }

    /// 用户完成了引导，上次退出时开着或暂停着记录。
    fn has_chosen(self, intent: CaptureIntent) -> Self {
        preferences::complete_onboarding(&*self.preferences).unwrap();
        set_capture_intent(&*self.preferences, intent).unwrap();
        self
    }

    fn path(&self, name: &str) -> PathBuf {
        self.directory.path().join(name)
    }

    fn paths(&self) -> NodePaths {
        NodePaths::new(self.path("Amai"), Os::CURRENT)
    }

    /// 打开应用。
    async fn open(&self) -> Node {
        let text = |name: &str| self.path(name).to_str().unwrap().to_owned();
        let mut hub_program = HubProgram::from(self.hub.clone());
        // 测试进程被杀时 Hub 也不留下。
        hub_program.arguments =
            ["--memory-generation=off", "--mcp-listen", &self.mcp_listen, "--exit-with-parent"].map(Into::into).into();
        hub_program.environment = ["HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA"]
            .map(|variable| (variable.into(), text("home")))
            .into_iter()
            .chain([("AMAI_HUB_BACKUP_DIR".into(), "off".into())])
            .collect();
        let node = Node::new(NodeOptions {
            instance: Instance::test("node").unwrap(),
            base: BaseDirectories { app_data: self.path("home"), home: self.path("home") },
            paths: self.paths(),
            environment: &|_| None,
            platform: self.platform(),
            device: Device {
                name: "Test Device".into(),
                languages: vec!["en".into()],
                regional_format: RegionalFormat::default(),
                time_zone: TimeZone::UTC,
                uid: 501,
                local_addresses: Arc::new(Vec::new),
            },
            preferences: self.preferences.clone(),
            shell: self.shell.clone(),
            updater: Arc::new(NoShell),
            clock: Arc::new(SystemClock),
            app_version: "1.2.3".into(),
            own_app_ids: vec!["com.amai.node".into()],
            hub_program,
            local_agent: self.agent.clone(),
            mcp_forwarder: Some(vec!["amai-mcp".into()]),
        });
        node.start().await;
        node
    }

    fn platform(&self) -> Platform {
        let (desk, machine) = (Arc::new(self.desk.clone()), self.machine.clone());
        Platform {
            name: if cfg!(windows) { "windows" } else { "macos" },
            screen: desk.clone(),
            windows: desk.clone(),
            accessibility: desk.clone(),
            recognizer: Arc::new(FakeRecognizer::new()),
            images: Arc::new(JpegImages),
            frames: Arc::new(DeskCodec { desk: self.desk.clone(), plain: PlainCodec::default() }),
            counters: machine.clone(),
            idle: desk.clone(),
            secure_input: desk.clone(),
            frontmost: desk,
            system: machine.clone(),
            power: machine.clone(),
            permissions: machine.clone(),
            selection: machine,
            secrets: Arc::new(self.secrets.clone()),
            apps: Arc::new(NoApps),
            control: self.control.clone(),
            #[cfg(windows)]
            pipes: Arc::new(crate::hub::testing::UncheckedPipes),
        }
    }

    /// 用户在编辑器里写了点东西：下一次截到的与之前不同。
    fn work(&self, content: u64) {
        self.desk.change(|scene| scene.window(1).content = content);
        self.machine.click();
    }

    /// 原始缓冲里的画面分段。
    fn segments(&self) -> usize {
        let days = std::fs::read_dir(self.paths().raw()).unwrap().map(|day| day.unwrap().path());
        let files = days.filter(|day| day.is_dir()).flat_map(|day| std::fs::read_dir(day).unwrap());
        files.filter(|file| file.as_ref().unwrap().path().extension().is_some_and(|name| name != "jsonl")).count()
    }

    /// 没有 Hub 在使用这份数据。
    fn is_vacant(&self) -> bool {
        std::fs::File::open(self.paths().hub_data().join("host.lock")).unwrap().try_lock().is_ok()
    }
}

/// 像界面那样调用。失败时是 Connect 的错误码。
async fn call<R: Message>(node: &Node, method: &str, request: impl Message) -> Result<R, String> {
    let request = Request::post(format!("/{method}"))
        .header("content-type", "application/proto")
        .header("connect-protocol-version", "1")
        .body(request.encode_to_vec().into())
        .unwrap();
    let response = node.api().call(request).await;
    let succeeded = response.status() == StatusCode::OK;
    let body = response.into_body().collect().await.unwrap().to_bytes();
    if succeeded {
        return Ok(R::decode_from_slice(&body).unwrap());
    }
    let error: serde_json::Value = serde_json::from_slice(&body).unwrap();
    Err(error["code"].as_str().unwrap().to_owned())
}

/// 直接到 Node 自己启动的 Hub，不经过 Node。
fn another_client(node: &Node, device: &Installation) -> HubClient {
    let HubLocation::Managed(layout) = &node.parts.location else { panic!("the hub is its own") };
    let token = LocalTokenAuthenticator::new(&device.paths().hub_data());
    HubClient::new(local_endpoint(&layout.endpoint), Arc::new(token))
}

async fn set_recording(node: &Node, recording: bool) -> Result<State, String> {
    let request = pb::SetRecordingRequest { recording, ..Default::default() };
    let answer: pb::SetRecordingResponse = call(node, "amai.node.v1.NodeService/SetRecording", request).await?;
    Ok(answer.recording.state.as_known().unwrap())
}

/// Hub 里的全部感知数据，新的在前。
async fn observations(node: &Node) -> Result<Vec<hub::ObservationHit>, String> {
    let request = hub::SearchObservationsRequest { page_size: 100, ..Default::default() };
    let found: hub::SearchObservationsResponse =
        call(node, "amai.v1.ObservationService/SearchObservations", request).await?;
    Ok(found.hits)
}

async fn until(what: &str, mut condition: impl AsyncFnMut() -> bool) {
    let reached = async {
        while !condition().await {
            sleep(Duration::from_millis(20)).await;
        }
    };
    timeout(SOON, reached).await.unwrap_or_else(|_| panic!("still waiting for: {what}"));
}

async fn until_status(node: &Node, what: &str, reached: impl Fn(&pb::NodeStatus) -> bool) -> pb::NodeStatus {
    let mut status = node.status();
    let status = timeout(SOON, status.wait_for(|status| reached(&status.node))).await;
    status.unwrap_or_else(|_| panic!("still waiting for: {what}")).unwrap().node.clone()
}

fn recording(status: &pb::NodeStatus) -> State {
    status.recording.state.as_known().unwrap()
}

fn phase(status: &pb::NodeStatus) -> pb::HubPhase {
    status.hub.phase.as_known().unwrap()
}

async fn waiting_in_the_outbox(node: &Node) -> u64 {
    node.parts.ingest.get().unwrap().status().await.unwrap().pending()
}

// MARK: 从记录到删除

#[tokio::test(flavor = "multi_thread")]
async fn what_is_recorded_reaches_the_hub_and_can_be_deleted_everywhere() {
    let Some(device) = Installation::with_hub() else { return };
    let node = device.open().await;
    let is_ready =
        |status: &pb::NodeStatus| phase(status) == pb::HubPhase::Connected && recording(status) == State::Paused;
    let status = until_status(&node, "the hub", is_ready).await;
    assert!(status.onboarding_required);
    assert_eq!(status.app_version, "1.2.3");
    // 引导完成之前不看屏幕。
    device.work(1);
    sleep(Duration::from_millis(300)).await;
    assert_eq!((device.desk.count(Step::Screenshot), observations(&node).await.unwrap().len()), (0, 0));

    let finished: pb::FinishOnboardingResponse =
        call(&node, "amai.node.v1.NodeService/FinishOnboarding", pb::FinishOnboardingRequest::default()).await.unwrap();
    assert!(!finished.relaunching);
    until("something recorded", async || !observations(&node).await.unwrap().is_empty()).await;
    let status = until_status(&node, "the device's identity", |status| !status.device_id.is_empty()).await;
    assert!(!status.onboarding_required && recording(&status) == State::Running);
    // Hub 说了可以保存画面之后截到的才有画面。
    let mut content = 1;
    let api = node.api();
    let with_picture = async |hit: &hub::ObservationHit| {
        let target = format!("/{}?max_height=360", hit.id);
        api.image(&target, ImageFormats::JpegOnly).await.status() == StatusCode::OK
    };
    until("a picture", async || {
        content += 2;
        device.work(content);
        sleep(Duration::from_millis(200)).await;
        let found = observations(&node).await.unwrap();
        for hit in &found {
            if with_picture(hit).await {
                return true;
            }
        }
        false
    })
    .await;
    for hit in observations(&node).await.unwrap() {
        // 整屏的画面不属于哪个窗口。
        let title = (hit.scope == "window").then_some("Untitled");
        assert_eq!((hit.bundle_id.as_deref(), hit.window_title.as_deref()), (Some("com.example.editor"), title));
        assert!(!hit.excerpt.contains("password"), "{}", hit.excerpt);
    }
    assert!(device.segments() > 0);

    // 暂停之后删除今天的全部：Hub、发件箱、这台设备上的原始画面都没有了。
    assert_eq!(set_recording(&node, false).await, Ok(State::Paused));
    until("everything delivered", async || waiting_in_the_outbox(&node).await == 0).await;
    let now = Timestamp::now();
    let (from, to) = (now - Duration::from_secs(3600), now + Duration::from_secs(3600));
    let range = hub::EraseRangeRequest {
        from_time: Some(crate::wire::timestamp(from)).into(),
        to_time: Some(crate::wire::timestamp(to)).into(),
        ..Default::default()
    };
    let erased: hub::EraseRangeResponse = call(&node, "amai.v1.ObservationService/EraseRange", range).await.unwrap();
    assert!(erased.tombstone_seq > 0 && erased.counts.is_set());
    assert_eq!((observations(&node).await.unwrap().len(), device.segments()), (0, 0));

    // 退出时自己的 Hub 一起退出。再打开时还是暂停的，也还是同一台设备。
    node.stop().await;
    assert!(device.is_vacant());
    let screenshots = device.desk.count(Step::Screenshot);
    let node = device.open().await;
    let again = until_status(&node, "the hub again", |status| !status.device_id.is_empty()).await;
    assert_eq!((again.device_id, recording(&node.status().borrow().node)), (status.device_id, State::Paused));
    device.work(100);
    sleep(Duration::from_millis(300)).await;
    assert_eq!(device.desk.count(Step::Screenshot), screenshots);

    assert_eq!(set_recording(&node, true).await, Ok(State::Running));
    until("recording again", async || !observations(&node).await.unwrap().is_empty()).await;
    node.stop().await;
    assert!(device.is_vacant());
}

/// 采集不等 Hub，也不因为它起不来而停下；采到的留在发件箱里，Hub 好了以后补上。
#[tokio::test(flavor = "multi_thread")]
async fn what_is_recorded_without_the_hub_is_delivered_later() {
    let Some(mut device) = Installation::with_hub() else { return };
    let works = std::mem::replace(&mut device.hub, "/nowhere/amai-hub".into());
    let device = Installation { hub: device.hub.clone(), ..device.has_chosen(CaptureIntent::Running) };
    let node = device.open().await;
    until("something recorded", async || waiting_in_the_outbox(&node).await > 0).await;
    let status = node.status().borrow().node.clone();
    assert_eq!(recording(&status), State::Running);
    assert_ne!(phase(&status), pb::HubPhase::Connected);
    assert_eq!(observations(&node).await, Err("unavailable".into()));
    device.work(5);
    until("more recorded", async || waiting_in_the_outbox(&node).await > 1).await;
    node.stop().await;

    let recorded = device.desk.count(Step::Screenshot);
    assert!(recorded >= 2);
    let device = Installation { hub: works, ..device };
    // 接着用同一个发件箱：暂停着打开，送到的只会是上次留下的。
    set_capture_intent(&*device.preferences, CaptureIntent::Paused).unwrap();
    let node = device.open().await;
    until("what was left", async || observations(&node).await.is_ok_and(|found| !found.is_empty())).await;
    until("everything delivered", async || waiting_in_the_outbox(&node).await == 0).await;
    let counts: i32 = observations(&node).await.unwrap().iter().map(|hit| hit.count).sum();
    assert!(counts >= 2, "{counts}");
    assert_eq!(device.desk.count(Step::Screenshot), recorded);
    node.stop().await;
}

/// 保不保存画面由 Hub 决定。在别处改了，这台设备几秒之内照做，不等下一次定时的重读。
#[tokio::test(flavor = "multi_thread")]
async fn a_setting_changed_elsewhere_is_followed_within_seconds() {
    let Some(device) = Installation::with_hub() else { return };
    let node = device.open().await;
    let mirror = &node.parts.mirror;
    until("the settings", async || mirror.stores_images()).await;

    let elsewhere = another_client(&node, &device);
    let settings = elsewhere.service(hub::SettingsServiceClient::new);
    let current = settings.get_settings(hub::GetSettingsRequest::default()).await.unwrap().into_owned();
    let change = hub::UpdateSettingsRequest {
        settings: Some(hub::HostSettings { stores_images: false, ..Default::default() }).into(),
        update_mask: Some(FieldMask { paths: vec!["stores_images".into()], ..Default::default() }).into(),
        expected_version: current.version,
        ..Default::default()
    };
    settings.update_settings(change).await.unwrap();
    let followed = until("the change", async || !mirror.stores_images());
    timeout(Duration::from_secs(10), followed).await.expect("within ten seconds");
    node.stop().await;
}

// MARK: 用户的选择

#[tokio::test(flavor = "multi_thread")]
async fn the_users_choice_survives_a_restart() {
    let device = Installation::without_hub().has_chosen(CaptureIntent::Running);
    let node = device.open().await;
    assert_eq!(
        recording(&until_status(&node, "recording", |status| recording(status) == State::Running).await),
        State::Running
    );
    assert_eq!(set_recording(&node, false).await, Ok(State::Paused));
    node.stop().await;
    assert_eq!(capture_intent(&*device.preferences), Some(CaptureIntent::Paused));
    // 停止之后不再接受。
    let _ = set_recording(&node, true).await;
    let screenshots = device.desk.count(Step::Screenshot);
    device.work(9);
    sleep(Duration::from_millis(200)).await;
    assert_eq!(device.desk.count(Step::Screenshot), screenshots);
}

/// 磁盘满了一类，偏好写不进去。要停下来的不能因此接着记录；要开始的说没有做成。
#[tokio::test(flavor = "multi_thread")]
async fn recording_pauses_even_when_the_choice_cannot_be_saved() {
    let device = Installation::without_hub().has_chosen(CaptureIntent::Running);
    let node = device.open().await;
    until_status(&node, "recording", |status| recording(status) == State::Running).await;
    device.preferences.refuse_changes();
    assert_eq!(set_recording(&node, false).await, Err("internal".into()));
    until_status(&node, "a pause", |status| recording(status) == State::Paused).await;
    assert_eq!(set_recording(&node, true).await, Err("internal".into()));
    let screenshots = device.desk.count(Step::Screenshot);
    device.work(9);
    sleep(Duration::from_millis(200)).await;
    assert_eq!(device.desk.count(Step::Screenshot), screenshots);
    node.stop().await;
}

/// 界面一显示"已暂停"用户就关掉窗口、退出应用：请求没有等到答复，选择照样记住，下次打开不会又在记录。
#[tokio::test(flavor = "multi_thread")]
async fn a_pause_is_remembered_when_nobody_waits_for_the_answer() {
    let device = Installation::without_hub().has_chosen(CaptureIntent::Running);
    let node = device.open().await;
    until_status(&node, "recording", |status| recording(status) == State::Running).await;
    tokio::select! {
        biased;
        _ = until_status(&node, "a pause", |status| recording(status) == State::Paused) => {}
        () = async { let _ = set_recording(&node, false).await; std::future::pending().await } => {}
    }
    assert_eq!(capture_intent(&*device.preferences), Some(CaptureIntent::Paused));
    node.stop().await;
}

/// 从设置里再看一遍引导，记录照常，菜单也照实显示；走完之后窗口关掉。
#[tokio::test(flavor = "multi_thread")]
async fn seeing_the_introduction_again_changes_nothing() {
    let device = Installation::without_hub().has_chosen(CaptureIntent::Running);
    let node = device.open().await;
    until_status(&node, "recording", |status| recording(status) == State::Running).await;
    let reopen = "amai.node.v1.NodeService/ReopenOnboarding";
    let _: pb::ReopenOnboardingResponse = call(&node, reopen, pb::ReopenOnboardingRequest::default()).await.unwrap();
    sleep(Duration::from_millis(100)).await;
    let is_as_before = |node: &Node| {
        let status = node.status().borrow().node.clone();
        !status.onboarding_required && recording(&status) == State::Running
    };
    assert!(is_as_before(&node) && device.shell.take_calls() == ["onboarding"]);
    let finish = "amai.node.v1.NodeService/FinishOnboarding";
    let finished: pb::FinishOnboardingResponse =
        call(&node, finish, pb::FinishOnboardingRequest::default()).await.unwrap();
    assert!(!finished.relaunching && is_as_before(&node));
    assert_eq!(device.shell.take_calls(), ["close onboarding"]);
    node.stop().await;
}

/// 排除名单读不全时，用户不许看的可能正在屏幕上。
#[tokio::test(flavor = "multi_thread")]
async fn recording_is_not_resumed_with_an_unreadable_exclusion_list() {
    let device = Installation::without_hub().has_chosen(CaptureIntent::Running);
    let config = r#"{"exclusions": {"bundleIds": "com.example.vault"}, "spool": {"maxAge": 60}}"#;
    std::fs::write(device.paths().config(), config).unwrap();
    let node = device.open().await;
    sleep(Duration::from_millis(300)).await;
    let status = node.status().borrow().node.clone();
    assert_eq!((recording(&status), device.desk.count(Step::Screenshot)), (State::Paused, 0));
    // 告诉用户是哪几项，以及可以写什么。
    let problems = status.issues.iter().flat_map(|issue| &issue.config_problems);
    let problems: Vec<_> = problems.map(|problem| (problem.item.as_str(), problem.values.concat())).collect();
    assert_eq!(problems, [("exclusions", String::new()), ("spool.maxAge", "600".into())]);
    // 看过之后可以自己开始。
    assert_eq!(set_recording(&node, true).await, Ok(State::Running));
    node.stop().await;
}

/// 屏幕录制的权限要重新启动之后才生效：引导结束时记下选择，再打开时直接开始。
#[tokio::test(flavor = "multi_thread")]
async fn a_permission_granted_while_running_takes_a_relaunch() {
    let device = Installation::without_hub();
    device.machine.allow_recording(false);
    let node = device.open().await;
    device.machine.allow_recording(true);
    let finish = "amai.node.v1.NodeService/FinishOnboarding";
    let finished: pb::FinishOnboardingResponse =
        call(&node, finish, pb::FinishOnboardingRequest::default()).await.unwrap();
    // 窗口留着，写着正在重新启动。
    assert!(finished.relaunching && device.shell.take_calls() == ["relaunch"]);
    until_status(&node, "no recording", |status| recording(status) == State::Paused).await;
    assert_eq!(device.desk.count(Step::Screenshot), 0);
    node.stop().await;

    let node = device.open().await;
    until("recording", async || device.desk.count(Step::Screenshot) > 0).await;
    assert_eq!(recording(&node.status().borrow().node), State::Running);
    node.stop().await;
}

/// 别的窗口里的"打开设置"：设置窗口的页面取到要去的那一页；没有指明时由它停在上次的那一页。
#[tokio::test(flavor = "multi_thread")]
async fn the_settings_open_on_the_page_that_was_asked_for() {
    let device = Installation::without_hub();
    let node = device.open().await;
    let mut opened = node.parts.navigator.watch(pb::Window::Settings).unwrap();
    for page in [pb::SettingsPage::Devices, pb::SettingsPage::Unspecified] {
        let request = pb::OpenSettingsRequest { page: page.into(), ..Default::default() };
        let _: pb::OpenSettingsResponse = call(&node, "amai.node.v1.NodeService/OpenSettings", request).await.unwrap();
        assert_eq!(opened.next().await, Some(shell::Destination::SettingsPage(page.into())));
    }
    node.stop().await;
}

// MARK: 不能用的部分

/// 起不来的部分有名字，设置等其余的照常可用。
#[tokio::test(flavor = "multi_thread")]
async fn a_part_that_cannot_start_is_named_and_the_rest_still_answers() {
    for (blocked, category) in [("Amai/raw", "data-directory"), ("Amai/outbox", "outbox")] {
        let device = Installation::without_hub().has_chosen(CaptureIntent::Running);
        std::fs::write(device.path(blocked), "a file where a folder should be").unwrap();
        let node = device.open().await;
        let status = node.status().borrow().node.clone();
        assert_eq!(status.issues.len(), 1, "{blocked}: {:?}", status.issues);
        assert_eq!(
            (status.issues[0].kind.as_known(), status.issues[0].detail.as_str()),
            (Some(pb::IssueKind::Startup), category)
        );
        assert_eq!(set_recording(&node, true).await, Err("failed_precondition".into()), "{blocked}");
        let preferences: Result<pb::GetPreferencesResponse, _> =
            call(&node, "amai.node.v1.NodeService/GetPreferences", pb::GetPreferencesRequest::default()).await;
        assert!(preferences.is_ok(), "{blocked}");
        assert_eq!(device.desk.count(Step::Screenshot), 0);
        node.stop().await;
    }
}

/// 数据还是旧版本的：不能一边往新的发件箱里写，一边等用户去别处迁移。用户的选择不变。
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread")]
async fn data_of_an_older_version_stops_recording() {
    use std::os::unix::fs::PermissionsExt;
    let mut device = Installation::without_hub().has_chosen(CaptureIntent::Running);
    // `amai-hub adopt` 以 4 表示这是没有迁移过的旧数据。
    device.hub = device.path("amai-hub");
    std::fs::write(&device.hub, "#!/bin/sh\nsleep 0.5\nexit 4\n").unwrap();
    std::fs::set_permissions(&device.hub, PermissionsExt::from_mode(0o755)).unwrap();
    let node = device.open().await;
    let stopped = |status: &pb::NodeStatus| {
        status.hub.failure.as_known() == Some(pb::HubFailure::LegacyData) && recording(status) == State::Paused
    };
    until_status(&node, "the hub to refuse the data", stopped).await;
    let screenshots = device.desk.count(Step::Screenshot);
    device.work(3);
    sleep(Duration::from_millis(300)).await;
    assert_eq!(device.desk.count(Step::Screenshot), screenshots);
    assert_eq!(capture_intent(&*device.preferences), Some(CaptureIntent::Running));
    node.stop().await;
}
