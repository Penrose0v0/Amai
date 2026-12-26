//! 发件箱集成测试共用的部分：经正式封装的合成批次、按脚本制造故障的传输、从 Hub 读回来核对。
//! 每个测试文件只用到其中一些。
#![allow(dead_code)]

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use amai_contract::hub::{
    DeviceSyncStatus, EraseRangeRequest, GetObservationRequest, GetStatisticsRequest, GetStatusRequest,
    GetStreamStateRequest, IngestServiceClient, ObservationDetail, ObservationServiceClient, PairingServiceClient,
    PrivacyServiceClient, RevokeDeviceRequest, StatusServiceClient, SubmitRequest, SubmitResponse, stream_record,
};
use amai_node_core::capture::{CaptureBatch, CapturedSurface, TextExtraction, TriggerKind};
use amai_node_core::clock::{Clock, SystemClock};
use amai_node_core::hub::auth::{DeviceDescription, DeviceKeyAuthenticator, Enrollment};
use amai_node_core::hub::endpoint::RemoteHubAddress;
use amai_node_core::hub::errors::HubTransportError;
use amai_node_core::hub::keys::DeviceKeyStore;
use amai_node_core::hub::remote::RemoteHub;
use amai_node_core::hub::testing::{HUB_BINARY, IsolatedHub, MemorySecrets};
use amai_node_core::hub::{HubClient, HubEndpoint, HubError};
use amai_node_core::image::PixelImage;
use amai_node_core::instance::{NodePaths, Os};
use amai_node_core::outbox::{
    EraseError, EraseScope, HubIngestTransport, ImageUpload, IngestOptions, IngestPipeline, IngestTransport,
    OutboxLocation, TimeRange, TransportError, UploadOptions,
};
use amai_node_core::platform::{EncodeError, ImageEncoder};
use amai_node_core::rules::PrivacyRules;
use amai_node_core::seal::{ImageSource, Sealer};
use amai_node_core::sealed::{ImageFormat, SealedBatch};
use buffa_types::Timestamp as WireTimestamp;
use bytes::Bytes;
use connectrpc::ErrorCode;
use futures::FutureExt;
use futures::future::BoxFuture;
use http::{HeaderMap, Method, StatusCode};
use jiff::Timestamp;
use tokio::sync::watch;
use uuid::Uuid;

use crate::seal_fixtures::{FRAME, jpeg, pictured, recognized, window};

/// 等一件应该很快发生的事。真的卡住时测试会失败而不是挂住。
pub const SOON: Duration = Duration::from_secs(60);

pub async fn soon<T>(what: &str, future: impl Future<Output = T>) -> T {
    tokio::time::timeout(SOON, future).await.unwrap_or_else(|_| panic!("{what}: not in time"))
}

/// 隔离启动的 Hub。没有设置 `AMAI_HUB_BIN` 时为 `None`，测试跳过。
pub async fn launch() -> Option<IsolatedHub> {
    let Some(binary) = IsolatedHub::binary() else {
        eprintln!("skipped: {HUB_BINARY} is not set");
        return None;
    };
    Some(IsolatedHub::launch(binary).await.unwrap())
}

// MARK: 合成的内容

/// 三天之前：在 Hub 与发件箱的保留期限之内。
static BASE: LazyLock<Timestamp> =
    LazyLock::new(|| Timestamp::from_second(SystemClock.now().as_second() - 3 * 86400).unwrap());

pub fn at(seconds: i64) -> Timestamp {
    *BASE + Duration::from_secs(seconds.try_into().unwrap())
}

/// 第 `first` 批到第 `last` 批的时间段。
pub fn during(first: u32, last: u32) -> TimeRange {
    TimeRange::new(time_of(first), time_of(last))
}

/// 每分钟一批。
pub fn time_of(n: u32) -> Timestamp {
    at(i64::from(n) * 60)
}

/// `device` 只区分标识：批次与面的标识在一个 Hub 上全局唯一。
pub fn batch_id(device: u32, n: u32) -> Uuid {
    format!("{device:08}-0000-7000-8000-{n:012}").parse().unwrap()
}

/// 第 `n` 批里的那个窗口。
pub fn surface_id(device: u32, n: u32) -> Uuid {
    format!("{device:08}-0000-7000-9000-{n:012}").parse().unwrap()
}

/// 契约里标识的写法。
pub fn id_text(id: Uuid) -> String {
    id.to_string().to_uppercase()
}

struct JpegEncoder;

impl ImageEncoder for JpegEncoder {
    fn format(&self) -> ImageFormat {
        ImageFormat::Jpeg
    }

    fn encode(&self, image: &PixelImage) -> Result<Bytes, EncodeError> {
        Ok(jpeg(image))
    }
}

pub fn sealer() -> Sealer {
    Sealer::new(PrivacyRules::default(), Arc::new(JpegEncoder), "boot-1")
}

pub fn seal(id: Uuid, wall_time: Timestamp, surfaces: Vec<CapturedSurface>) -> SealedBatch {
    seal_captured(&CaptureBatch { surfaces, ..CaptureBatch::new(id, wall_time, 42, TriggerKind::Click.into()) })
}

/// 与正式的路径一样封装：文字与图像都经过脱敏与 L4 判定。
pub fn seal_captured(batch: &CaptureBatch) -> SealedBatch {
    let sealer = sealer();
    let mut sealed = sealer.seal(batch).batch;
    for (surface, captured) in sealed.surfaces.iter_mut().zip(&batch.surfaces) {
        surface.image = ImageSource::of(captured).map(|source| sealer.seal_image(&source));
    }
    sealed
}

/// 一个窗口，几行文字。
pub fn notes(id: Uuid, title: &str, text: &str) -> CapturedSurface {
    CapturedSurface {
        id,
        app_name: Some("Notes".into()),
        app_id: Some("com.apple.Notes".into()),
        window_title: Some(title.into()),
        ..window(TextExtraction::Fresh(recognized(text)))
    }
}

/// 给窗口加上一张画面，`seed` 决定它的颜色。
pub fn with_picture(surface: CapturedSurface, seed: u32) -> CapturedSurface {
    let [seed, ..] = seed.to_le_bytes();
    pictured(surface, &PixelImage::filled(400, 300, [seed, 128, 200]), FRAME)
}

/// `device` 的第 `n` 批：一个窗口，两行文字；每 `pictures` 批里有一批带画面（0：都不带）。
/// 不同的设备上除了标识，内容、时间与画面完全相同。
pub fn batch(device: u32, n: u32, pictures: u32) -> SealedBatch {
    let surface = notes(surface_id(device, n), "Notes", &format!("line one of batch {n}\nsecond line {n} walrus"));
    let surface = if has_picture(n, pictures) { with_picture(surface, n) } else { surface };
    seal(batch_id(device, n), time_of(n), vec![surface])
}

pub fn has_picture(n: u32, pictures: u32) -> bool {
    pictures > 0 && n.is_multiple_of(pictures)
}

// MARK: 设备

/// 一台设备：它的身份，与到 Hub 的连接。
pub struct Device {
    pub hub: HubClient,
    keys: DeviceKeyStore,
    /// 不在同一台机器上的 Hub 的地址。
    address: Option<RemoteHubAddress>,
    scope: EraseScope,
}

impl Device {
    /// Hub 在另一台机器上：经 TLS，用一次性配对码登记，只能上报。
    pub async fn remote(hub: &IsolatedHub, name: &str) -> Self {
        let invitation = hub.invite(&["sensor"]).await.unwrap();
        let endpoint = HubEndpoint::Remote(invitation.address.clone());
        let device = Self::new(endpoint, Enrollment::Code(invitation.code), name, EraseScope::ThisDevice);
        Self { address: Some(invitation.address), ..device }
    }

    /// Hub 在同一台机器上：自动登记，既上报也是界面。
    #[cfg(unix)]
    pub fn local(hub: &IsolatedHub) -> Self {
        let token = amai_node_core::hub::auth::LocalTokenAuthenticator::new(&hub.data_directory());
        Self::new(HubEndpoint::UnixSocket(hub.socket()), Enrollment::Local(token), "local", EraseScope::AllDevices)
    }

    fn new(endpoint: HubEndpoint, enrollment: Enrollment, name: &str, scope: EraseScope) -> Self {
        let keys = DeviceKeyStore::new(Arc::new(MemorySecrets::default()), "com.amai.node-test.outbox", name);
        let device = DeviceDescription { name: name.into(), platform: "macos" };
        let authenticator = DeviceKeyAuthenticator::new(keys.clone(), enrollment, device, Arc::new(SystemClock));
        Self { hub: HubClient::new(endpoint, Arc::new(authenticator)), keys, address: None, scope }
    }

    /// 它在 Hub 上的标识。还没有登记时先登记。
    pub async fn id(&self) -> String {
        if self.keys.load().await.unwrap().is_none() {
            let path = format!("/v1/blobs/{}", "0".repeat(64));
            self.hub.http(Method::HEAD, &path, HeaderMap::new(), Bytes::new(), None).await.unwrap();
        }
        self.keys.load().await.unwrap().expect("an identity").device_id
    }

    /// 它的一个流，Hub 连续收到了哪里，与在那之后收到的。别的设备读不到。
    pub async fn stream(&self, stream_id: &str) -> (i64, Vec<i64>) {
        let request = GetStreamStateRequest { stream_id: stream_id.into(), ..Default::default() };
        let state = self.hub.service(IngestServiceClient::new).get_stream_state(request).await.unwrap().into_owned();
        (state.contiguous_ack, state.received_above_ack)
    }

    async fn location(&self, root: &Path) -> OutboxLocation {
        let paths = NodePaths::new(root, Os::MacOs);
        match self.address.clone() {
            Some(address) => {
                let hub = RemoteHub { address, device_id: self.id().await, name: "hub".into() };
                OutboxLocation::remote(&paths, &hub).unwrap()
            }
            None => OutboxLocation::local(&paths),
        }
    }
}

// MARK: Node

/// 失败之后很快再试，一次最多发 `max_records` 条。
pub fn options(max_records: usize) -> IngestOptions {
    let quickly = Duration::from_millis(200);
    let upload = UploadOptions {
        max_records,
        min_backoff: Duration::from_millis(50),
        max_backoff: quickly,
        denied_backoff: quickly,
        ..Default::default()
    };
    IngestOptions { upload, ..IngestOptions::new("macos") }
}

/// 一个 Node 的采集入库，经它与 Hub 之间的 [`Line`] 上传。
pub struct Node {
    pub pipeline: Arc<IngestPipeline>,
    pub line: Arc<Line>,
    /// 要求清掉设备上其他副本的时间段。
    pub purged: Arc<Mutex<Vec<TimeRange>>>,
}

impl Node {
    /// 打开 `root` 里属于这个身份的发件箱。还没有开始上传。
    pub async fn open(root: &Path, device: &Device, options: IngestOptions) -> Self {
        let line = Arc::new(Line::new(HubIngestTransport::new(device.hub.clone(), device.scope)));
        let purged = Arc::<Mutex<Vec<_>>>::default();
        let calls = purged.clone();
        let purge = Arc::new(move |range| {
            calls.lock().unwrap().push(range);
            async { Ok(()) }.boxed()
        });
        let location = device.location(root).await;
        let pipeline = IngestPipeline::open(location, line.clone(), purge, options, Arc::new(SystemClock));
        Self { pipeline: Arc::new(pipeline.await.unwrap()), line, purged }
    }

    pub async fn capture(&self, batches: impl IntoIterator<Item = SealedBatch>) {
        for batch in batches {
            self.pipeline.submit(batch).await.unwrap();
        }
        self.pipeline.flush().await.unwrap();
    }

    /// 等到全部有了结论，要在 Hub 上做的删除也都做了。
    pub async fn is_drained(&self) {
        let drained = async {
            loop {
                let status = self.pipeline.status().await.unwrap();
                if status.records() == 0 && status.pending_erases == 0 {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        };
        soon("emptying the outbox", drained).await;
    }

    /// 开始上传，等到全部有了结论。
    pub async fn upload(&self) {
        self.pipeline.start();
        self.is_drained().await;
    }

    /// 等到又失败了一次，返回失败的类别。
    pub async fn next_failure(&self) -> String {
        let failures = || self.pipeline.statistics().upload.failures;
        let before = failures();
        let failed = async {
            while failures() == before {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        };
        soon("a failed upload", failed).await;
        self.pipeline.statistics().upload.last_failure.unwrap()
    }

    /// 用户在这台设备上删除一个时间段，经它自己的连接在 Hub 上执行。
    pub async fn erase(&self, range: TimeRange) -> Result<(), EraseError<TransportError>> {
        let line = self.line.clone();
        self.pipeline.erase(range, async move { line.erase(range).await }).await
    }
}

// MARK: Node 与 Hub 之间

/// 发给 Hub 的事，按先后。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Sent {
    /// 一次请求里的批次。
    Batches(Vec<String>),
    Erase(TimeRange),
}

#[derive(Default)]
pub struct Script {
    pub sent: Vec<Sent>,
    /// 问过有没有的图像里，Hub 已经有的张数。
    pub known_images: usize,
    pub uploads: usize,
    /// 第几次请求（从 1 起）照常送到，但收不到结论。
    pub lost_responses: BTreeSet<usize>,
    /// 接下来这么多次图像上传照常送到，但收不到结论。
    pub lost_uploads: usize,
    /// 每次请求发出之前等这么久。
    pub delay: Duration,
}

impl Script {
    /// 发出过的批次，按先后。重发的再算一次。
    pub fn batches(&self) -> Vec<String> {
        let batches = self.sent.iter().filter_map(|sent| match sent {
            Sent::Batches(ids) => Some(ids.clone()),
            Sent::Erase(_) => None,
        });
        batches.flatten().collect()
    }
}

/// 正式的传输，按脚本制造故障，并记下发出过什么。
pub struct Line {
    hub: HubIngestTransport,
    pub script: Mutex<Script>,
    /// 发出的第几次请求。
    requests: watch::Sender<usize>,
}

impl Line {
    fn new(hub: HubIngestTransport) -> Self {
        Self { hub, script: Mutex::default(), requests: watch::Sender::new(0) }
    }

    pub fn batches(&self) -> Vec<String> {
        self.script.lock().unwrap().batches()
    }

    /// 等到第 `n` 次请求正要发出。
    pub async fn is_sending(&self, n: usize) {
        soon("a request", self.requests.subscribe().wait_for(|sent| *sent >= n)).await.unwrap();
    }
}

fn lost<T>() -> Result<T, TransportError> {
    Err(HubError::from(HubTransportError::Closed).into())
}

impl IngestTransport for Line {
    fn has_image<'a>(&'a self, sha256: &'a str, content_type: &'a str) -> BoxFuture<'a, Result<bool, TransportError>> {
        async move {
            let is_known = self.hub.has_image(sha256, content_type).await?;
            self.script.lock().unwrap().known_images += usize::from(is_known);
            Ok(is_known)
        }
        .boxed()
    }

    fn upload_image<'a>(
        &'a self,
        sha256: &'a str,
        content_type: &'a str,
        data: Bytes,
    ) -> BoxFuture<'a, Result<ImageUpload, TransportError>> {
        async move {
            let uploaded = self.hub.upload_image(sha256, content_type, data).await?;
            let mut script = self.script.lock().unwrap();
            script.uploads += 1;
            if script.lost_uploads > 0 {
                script.lost_uploads -= 1;
                return lost();
            }
            Ok(uploaded)
        }
        .boxed()
    }

    fn submit(&self, request: SubmitRequest) -> BoxFuture<'_, Result<SubmitResponse, TransportError>> {
        async move {
            let delay = self.script.lock().unwrap().delay;
            tokio::time::sleep(delay).await;
            let batches = request.records.iter().filter_map(|record| match &record.body {
                Some(stream_record::Body::Batch(batch)) => Some(batch.batch_id.clone()),
                _ => None,
            });
            self.script.lock().unwrap().sent.push(Sent::Batches(batches.collect()));
            self.requests.send_modify(|sent| *sent += 1);
            let n = *self.requests.borrow();
            let response = self.hub.submit(request).await?;
            if self.script.lock().unwrap().lost_responses.contains(&n) { lost() } else { Ok(response) }
        }
        .boxed()
    }

    fn read_stream<'a>(&'a self, stream_id: &'a str) -> BoxFuture<'a, Result<(), TransportError>> {
        self.hub.read_stream(stream_id)
    }

    fn erase(&self, range: TimeRange) -> BoxFuture<'_, Result<(), TransportError>> {
        async move {
            self.script.lock().unwrap().sent.push(Sent::Erase(range));
            self.hub.erase(range).await
        }
        .boxed()
    }
}

// MARK: Hub 里有什么

/// 以 Hub 自己的管理身份读它保存的内容。
pub struct Contents(HubClient);

impl Contents {
    #[cfg(unix)]
    pub fn of(hub: &IsolatedHub) -> Self {
        Self(hub.local())
    }

    pub async fn observation(&self, id: Uuid) -> Option<ObservationDetail> {
        let request = GetObservationRequest { id: id_text(id), ..Default::default() };
        match self.0.service(ObservationServiceClient::new).get_observation(request).await {
            Ok(reply) => Some(reply.into_owned().observation.into_option().unwrap()),
            Err(error) if error.code == ErrorCode::NotFound => None,
            Err(error) => panic!("{error}"),
        }
    }

    /// 这些面里保存下来的，按原来的先后。
    pub async fn stored(&self, ids: impl IntoIterator<Item = Uuid>) -> Vec<Uuid> {
        let mut stored = Vec::new();
        for id in ids {
            if self.observation(id).await.is_some() {
                stored.push(id);
            }
        }
        stored
    }

    /// 用户看到的画面，JPEG，至多 `max_height` 高。没有保存时为 `None`。
    pub async fn image(&self, id: Uuid, max_height: u32) -> Option<Bytes> {
        let path = format!("/v1/observations/{}/image?max_height={max_height}", id_text(id));
        let reply = self.0.http(Method::GET, &path, HeaderMap::new(), Bytes::new(), None).await.unwrap();
        (reply.status() == StatusCode::OK && !reply.body().is_empty()).then(|| reply.into_body())
    }

    pub async fn has_image(&self, id: Uuid) -> bool {
        self.image(id, 200).await.is_some()
    }

    /// 批次与面的个数。
    pub async fn counts(&self) -> (i32, i32) {
        let privacy = self.0.service(PrivacyServiceClient::new);
        let found = privacy.get_statistics(GetStatisticsRequest::default()).await.unwrap().into_owned();
        (found.captures, found.observations)
    }

    /// 还在等事后识别的面。
    pub async fn awaiting_recognition(&self) -> i32 {
        let status = self.0.service(StatusServiceClient::new).get_status(GetStatusRequest::default()).await.unwrap();
        status.into_owned().deferred_recognitions
    }

    pub async fn device(&self, id: &str) -> DeviceSyncStatus {
        let status = self.0.service(StatusServiceClient::new).get_status(GetStatusRequest::default()).await.unwrap();
        status.into_owned().devices.into_iter().find(|device| device.device_id == id).expect("a known device")
    }

    /// 用户在 Hub 的界面上删除一个时间段：全部设备的。
    pub async fn erase(&self, range: TimeRange) {
        let time = |time: Timestamp| Some(WireTimestamp::from_unix(time.as_second(), time.subsec_nanosecond())).into();
        let request =
            EraseRangeRequest { from_time: time(range.start()), to_time: time(range.end()), ..Default::default() };
        self.0.service(ObservationServiceClient::new).erase_range(request).await.unwrap();
    }

    pub async fn revoke(&self, device_id: &str) {
        let request = RevokeDeviceRequest { device_id: device_id.into(), ..Default::default() };
        self.0.service(PairingServiceClient::new).revoke_device(request).await.unwrap();
    }
}
