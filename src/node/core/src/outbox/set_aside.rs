//! 没有在用的发件箱（ADR-0026 第 4 条）。
//!
//! ```text
//! <数据根目录>/
//! ├── outbox/                                           这台设备自己的 Hub
//! └── remote-hubs/<证书指纹的前 16 位>/outbox/<设备标识>/   远程的 Hub，每个身份一个
//! ```
//!
//! 重新配对、换到另一个 Hub 之后，还没有送到的记录留在原来的发件箱里。它们不自动上传：设备可能换了主人，或正是因为丢失才被吊销。
//! 用户确认之后才逐条并进现在的发件箱，以现在的身份上传；序号与墓碑的确认都是按（流、设备）算的，不能换个身份接着用。
//!
//! 用户删除时间段与 Hub 的墓碑对它们同样生效，保留期限也照样过期。

use std::collections::HashMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use jiff::Timestamp;
use tokio::time::{Instant, sleep};
use tokio_util::sync::CancellationToken;

use super::store::Outbox;
use super::{OutboxError, TimeRange, run_blocking, schema};
use crate::hub::remote::RemoteHub;
use crate::instance::NodePaths;

type Result<T> = std::result::Result<T, OutboxError>;

const OUTBOX: &str = "outbox";

/// 在用的发件箱放在哪里：由连着哪个 Hub、以哪个身份决定。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OutboxLocation {
    pub(super) directory: PathBuf,
    /// 远程 Hub 的目录名；`None` 是这台设备自己的 Hub。
    hub: Option<String>,
    paths: NodePaths,
}

impl OutboxLocation {
    /// 这台设备自己的 Hub。
    pub fn local(paths: &NodePaths) -> Self {
        Self { directory: paths.outbox(), hub: None, paths: paths.clone() }
    }

    /// 远程的 Hub。它给这台设备的标识不能用作目录名时出错。
    pub fn remote(paths: &NodePaths, hub: &RemoteHub) -> Result<Self> {
        let device = &hub.device_id;
        if device.is_empty() || !device.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_') {
            return Err(OutboxError::File(io::ErrorKind::InvalidInput));
        }
        let directory = hub.directory(paths).join(OUTBOX).join(device);
        Ok(Self { directory, hub: Some(hub.address.fingerprint.key()), paths: paths.clone() })
    }
}

/// 一个换下来的发件箱，里面还有没送到的记录。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetAsideOutbox {
    pub id: String,
    pub records: u64,
    pub oldest: Option<Timestamp>,
    pub newest: Option<Timestamp>,
    /// 记录与图像文件的字节数。
    pub bytes: u64,
    /// 原来就要交给现在连着的这个 Hub（换过身份），而不是另一个。
    pub is_same_hub: bool,
}

/// 恢复的结果。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Recovered {
    /// 并进来的条数。
    pub records: u64,
    /// `false`：没有全部并完，剩下的还在，可以再试。
    pub is_complete: bool,
}

/// 恢复时，现在的发件箱占用过半就等它上传；等了这么久还没有空出来就先停下。
const SPACE_TIMEOUT: Duration = Duration::from_secs(30);
const SPACE_POLL: Duration = Duration::from_secs(5);

pub(super) struct SetAsideOutboxes {
    location: OutboxLocation,
    current: Arc<Outbox>,
    /// 正在恢复的。每个操作从头到尾拿着这把锁，依次执行。
    recovering: Mutex<HashMap<String, Arc<Outbox>>>,
}

/// 一个没有在用的发件箱的位置。
struct Place {
    /// `<Hub 的目录名>/<设备标识>`。这台设备自己的 Hub 的没有：它不并到别的 Hub 去，换回来时接着用。
    id: Option<String>,
    directory: PathBuf,
    is_same_hub: bool,
}

/// 恢复的一步。
enum Step {
    Moved,
    /// 这条不用并，或还要再取一次。
    Again,
    /// 现在的发件箱占用过半。
    Full,
    Done,
}

impl SetAsideOutboxes {
    pub fn new(location: OutboxLocation, current: Arc<Outbox>) -> Self {
        Self { location, current, recovering: Mutex::default() }
    }

    fn lock(&self) -> MutexGuard<'_, HashMap<String, Arc<Outbox>>> {
        self.recovering.lock().unwrap_or_else(PoisonError::into_inner)
    }

    // MARK: 阻塞的操作

    /// 启动时整理一次：去掉过期的；旧的身份没来得及在同一个 Hub 上执行的删除，交给现在的发件箱去做（用户已经要求过，不再确认）。
    pub fn tidy(&self) {
        let _turn = self.lock();
        let tidied = self.places().and_then(|places| {
            let each = places.iter().map(|place| {
                let outbox = self.current.open_another(&place.directory)?;
                outbox.trim()?;
                self.carry_erases(&outbox, place)
            });
            each.fold(Ok(()), Result::and)
        });
        if let Err(error) = tidied.and_then(|()| self.remove_unreadable(Some(schema::UNREADABLE_LIFETIME))) {
            tracing::error!(%error, "an outbox that is not in use could not be tidied up");
        }
    }

    /// 可以恢复的。已经空了的顺带删掉。连着这台设备自己的 Hub 时不提供恢复，只留着。
    pub fn waiting(&self) -> Result<Vec<SetAsideOutbox>> {
        if self.location.hub.is_none() {
            return Ok(Vec::new());
        }
        let recovering = self.lock();
        let mut waiting = Vec::new();
        for place in self.places()? {
            let Some(id) = place.id.as_ref().filter(|id| !recovering.contains_key(*id)) else { continue };
            match self.describe(id, &place) {
                Ok(found) => waiting.extend(found),
                Err(error) => tracing::error!(%error, "a set-aside outbox cannot be read"),
            }
        }
        Ok(waiting)
    }

    fn describe(&self, id: &str, place: &Place) -> Result<Option<SetAsideOutbox>> {
        let outbox = self.current.open_another(&place.directory)?;
        outbox.trim()?;
        let status = outbox.status()?;
        drop(outbox);
        if status.pending() == 0 {
            self.remove_if_done(&place.directory)?;
            return Ok(None);
        }
        Ok(Some(SetAsideOutbox {
            id: id.to_owned(),
            records: status.pending(),
            oldest: status.oldest,
            newest: status.newest,
            bytes: status.bytes,
            is_same_hub: place.is_same_hub,
        }))
    }

    /// 清掉它们里面的一个时间段。读不出来的发件箱无法按时间段处理，整个删掉。
    ///
    /// 要在清理在用的发件箱**之前**调用：恢复正在进行时，先并过去的由随后的清理处理。
    pub fn erase(&self, range: TimeRange) -> Result<()> {
        let recovering = self.lock();
        // 有一个清不了时别的照样清，最后仍然报告没有清干净。
        let each = self.places()?.into_iter().map(|place| match place.id.and_then(|id| recovering.get(&id).cloned()) {
            Some(open) => open.erase_locally(range),
            None => self.current.open_another(&place.directory)?.erase_locally(range),
        });
        each.fold(Ok(()), Result::and).and(self.remove_unreadable(None))
    }

    /// 用户选择不恢复：删掉里面的记录。
    pub fn discard(&self, id: &str) -> Result<()> {
        let recovering = self.lock();
        if recovering.contains_key(id) {
            return Err(OutboxError::File(io::ErrorKind::ResourceBusy));
        }
        let Some(place) = self.place(id)? else { return Ok(()) };
        let outbox = self.current.open_another(&place.directory)?;
        self.carry_erases(&outbox, &place)?;
        // 先清空再删目录：目录暂时删不掉（文件正被别的程序打开）时，内容也已经不在了。
        outbox.clear()?;
        drop(outbox);
        self.remove_if_done(&place.directory)
    }

    /// 已经空了、也不欠别的 Hub 上的删除：删掉。还欠着的留着，以后再连上那个 Hub 时执行。
    fn remove_if_done(&self, directory: &Path) -> Result<()> {
        // 看完就关上：Windows 上打开着的文件删不掉。
        let status = self.current.open_another(directory)?.status()?;
        if status.pending() == 0 && status.pending_erases == 0 {
            remove(directory);
        }
        Ok(())
    }

    /// 同一个 Hub 上还没执行的删除交给现在的发件箱。换了 Hub 时不带过去：要删的内容在原来的 Hub 上。
    fn carry_erases(&self, from: &Outbox, place: &Place) -> Result<()> {
        if !place.is_same_hub {
            return Ok(());
        }
        for erase in from.pending_hub_erases()? {
            self.current.erase(erase.range)?;
            from.mark_hub_erased(erase.id)?;
        }
        Ok(())
    }

    // MARK: 恢复

    /// 用户确认之后，把一个换下来的发件箱并进现在的。`appended` 在每并进一条之后调用。
    ///
    /// 逐条进行，每条先写进现在的，再从旧的里结束：中途被杀时剩下的仍在旧的里，再恢复一次接着做，已经并过的不重复。
    ///
    /// Hub 不让一台设备改写另一台设备的记录，恢复不绕过这一条：以旧身份送到过、只是没收到结论的批次重发时被拒绝，
    /// 只留下元数据，内容在 Hub 上不少。
    pub async fn recover(
        self: Arc<Self>,
        id: String,
        stop: CancellationToken,
        appended: impl Fn() + Send,
    ) -> Recovered {
        let mut recovered = Recovered::default();
        let result = self.move_all(id, &stop, &mut recovered, appended).await;
        match result {
            Ok(()) => {
                tracing::info!(records = recovered.records, complete = recovered.is_complete, "recovered records")
            }
            Err(error) => tracing::error!(%error, "recovering a set-aside outbox stopped early"),
        }
        recovered
    }

    async fn move_all(
        self: Arc<Self>,
        id: String,
        stop: &CancellationToken,
        recovered: &mut Recovered,
        appended: impl Fn() + Send,
    ) -> Result<()> {
        let Some(mut recovery) = run_blocking(move || Recovery::begin(self, id)).await? else {
            // 已经没有这个发件箱了：之前并完了，或者删掉了。
            recovered.is_complete = true;
            return Ok(());
        };
        let mut full_since = None;
        while !stop.is_cancelled() {
            let step;
            (recovery, step) = run_blocking(move || {
                let step = recovery.step()?;
                Ok((recovery, step))
            })
            .await?;
            match step {
                Step::Moved => {
                    recovered.records += 1;
                    full_since = None;
                    appended();
                }
                Step::Again => {}
                Step::Full => {
                    if full_since.get_or_insert_with(Instant::now).elapsed() >= SPACE_TIMEOUT {
                        return Ok(());
                    }
                    tokio::select! {
                        () = stop.cancelled() => {}
                        () = sleep(SPACE_POLL) => {}
                    }
                }
                Step::Done => {
                    recovered.is_complete = true;
                    return run_blocking(move || recovery.finish()).await;
                }
            }
        }
        Ok(())
    }

    // MARK: 目录

    /// 全部没有在用的发件箱。
    fn places(&self) -> Result<Vec<Place>> {
        let OutboxLocation { directory: current, hub: current_hub, paths } = &self.location;
        let mut places = Vec::new();
        for (hub, outboxes) in self.remote_outboxes()? {
            // 名字里有点的是改名留下的、读不出来的发件箱。
            for device in names(&outboxes)?.into_iter().filter(|name| !name.contains('.')) {
                let directory = outboxes.join(&device);
                if directory != *current {
                    let is_same_hub = current_hub.as_ref() == Some(&hub);
                    places.push(Place { id: Some(format!("{hub}/{device}")), directory, is_same_hub });
                }
            }
        }
        let local = paths.outbox();
        if local != *current && local.is_dir() {
            places.push(Place { id: None, directory: local, is_same_hub: false });
        }
        Ok(places)
    }

    fn place(&self, id: &str) -> Result<Option<Place>> {
        // 标识来自界面，只用来比较，不用来拼路径。
        Ok(self.places()?.into_iter().find(|place| place.id.as_deref() == Some(id)))
    }

    /// 每个远程 Hub 的目录名，与放它的发件箱的目录。
    fn remote_outboxes(&self) -> Result<Vec<(String, PathBuf)>> {
        let hubs = self.location.paths.remote_hubs();
        let outboxes = names(&hubs)?.into_iter().map(|hub| {
            let outboxes = hubs.join(&hub).join(OUTBOX);
            (hub, outboxes)
        });
        Ok(outboxes.collect())
    }

    /// 改名留下的、读不出来的发件箱。它旁边的那个可能已经删掉，不会再有人打开它时顺带清理。
    fn remove_unreadable(&self, lifetime: Option<Duration>) -> Result<()> {
        let now = self.current.now();
        for (_, outboxes) in self.remote_outboxes()?.into_iter().filter(|(_, outboxes)| outboxes.is_dir()) {
            schema::remove_unreadable(&outboxes, None, lifetime, now)?;
        }
        Ok(schema::remove_unreadable(self.location.paths.root(), Some(OUTBOX), lifetime, now)?)
    }
}

/// 一次进行中的恢复。它存在期间，这个发件箱不再列出，也不能删掉。
struct Recovery {
    others: Arc<SetAsideOutboxes>,
    id: String,
    source: Arc<Outbox>,
}

impl Recovery {
    fn begin(others: Arc<SetAsideOutboxes>, id: String) -> Result<Option<Self>> {
        let mut recovering = others.lock();
        if recovering.contains_key(&id) {
            return Err(OutboxError::File(io::ErrorKind::ResourceBusy));
        }
        if others.location.hub.is_none() {
            return Ok(None);
        }
        let Some(place) = others.place(&id)? else { return Ok(None) };
        let source = Arc::new(others.current.open_another(&place.directory)?);
        others.carry_erases(&source, &place)?;
        recovering.insert(id.clone(), source.clone());
        drop(recovering);
        Ok(Some(Self { others, id, source }))
    }

    /// 并一条。
    fn step(&self) -> Result<Step> {
        // 与删除一个时间段依次执行。
        let _turn = self.others.lock();
        let current = &self.others.current;
        let Some(record) = self.source.next_to_move()? else { return Ok(Step::Done) };
        let (used, limits) = (current.status()?, current.limits());
        if used.records() > limits.max_records / 2 || used.bytes > limits.max_bytes / 2 {
            return Ok(Step::Full);
        }
        let mut images = Vec::with_capacity(record.images.len());
        for image in &record.images {
            let Some(data) = self.source.image(&image.sha256) else {
                // 图像文件丢了：去掉它，留下文字。记录因此换了版本，再取一次。
                self.source.drop_image(&record, &image.sha256)?;
                return Ok(Step::Again);
            };
            images.push(data);
        }
        let is_kept = current.adopt(&record, &images, &self.source)?;
        self.source.hand_over(&record)?;
        Ok(if is_kept { Step::Moved } else { Step::Again })
    }

    /// 并完了：删掉旧的。
    fn finish(self) -> Result<()> {
        let (others, stream_id) = (self.others.clone(), self.source.stream_id());
        let directory = self.source.directory().to_owned();
        drop(self);
        let _turn = others.lock();
        others.remove_if_done(&directory)?;
        others.current.forget_adopted(&stream_id)
    }
}

impl Drop for Recovery {
    fn drop(&mut self) {
        self.others.lock().remove(&self.id);
    }
}

/// 删掉一个已经空了的发件箱。删不掉时留着，下次再删。
fn remove(directory: &Path) {
    if let Err(error) = fs::remove_dir_all(directory) {
        tracing::warn!(kind = %error.kind(), "an empty outbox could not be removed");
    }
}

/// 一个目录里各个子目录的名字，按名字排列。没有这个目录时为空，隐藏的不算。
fn names(directory: &Path) -> io::Result<Vec<String>> {
    let entries = match fs::read_dir(directory) {
        Err(error) if matches!(error.kind(), io::ErrorKind::NotFound | io::ErrorKind::NotADirectory) => {
            return Ok(Vec::new());
        }
        entries => entries?,
    };
    let mut names = Vec::new();
    for entry in entries {
        let entry = entry?;
        if entry.path().is_dir() {
            names.extend(entry.file_name().into_string().ok().filter(|name| !name.starts_with('.')));
        }
    }
    names.sort();
    Ok(names)
}
