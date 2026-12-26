//! 没有在用的发件箱：不自动上传，用户确认后并进现在的；删除时间段、期限对它们同样生效。

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

use amai_contract::hub::stream_record::Body;
use tokio_util::sync::CancellationToken;

use super::super::OutboxError;
use super::super::set_aside::{OutboxLocation, Recovered, SetAsideOutboxes};
use super::super::store::{Limits, Outbox, Settlement, Verdict};
use super::*;
use crate::hub::endpoint::RemoteHubAddress;
use crate::hub::remote::RemoteHub;
use crate::instance::{NodePaths, Os};

pub(super) const HUB: &str = "a1";
const OTHER_HUB: &str = "b2";

/// 证书指纹是 `byte` 重复 32 次的远程 Hub。
pub(super) fn remote(byte: &str, device: &str) -> RemoteHub {
    let address = RemoteHubAddress::parse("127.0.0.1:47800", &byte.repeat(32)).unwrap();
    RemoteHub { address, device_id: device.into(), name: "Studio".into() }
}

pub(super) fn paths(root: &Path) -> NodePaths {
    NodePaths::new(root, Os::MacOs)
}

pub(super) fn open(location: &OutboxLocation, limits: Limits) -> Outbox {
    Outbox::open(&location.directory, "macos", limits, Arc::new(TokioClock::new())).unwrap()
}

/// 六个批次，每隔半分钟一个，偶数的带图。
pub(super) fn fill(outbox: &Outbox, batches: RangeInclusive<u32>) {
    for n in batches {
        let seconds = i64::from(n) * 30;
        let batch = if n % 2 == 0 { batch_with_image(n, seconds, u8::try_from(n).unwrap()) } else { batch(n, seconds) };
        assert!(outbox.append(&batch).unwrap());
    }
}

struct Device {
    root: tempfile::TempDir,
    current: Arc<Outbox>,
    others: Arc<SetAsideOutboxes>,
    /// 旧的那个发件箱的目录。
    old: PathBuf,
}

/// 现在是 `HUB` 上的 `dev-new`；`old_hub` 上有以前的身份 `dev-old`，留着六个批次。
fn device(old_hub: &str) -> Device {
    device_with(old_hub, Limits::default())
}

fn device_with(old_hub: &str, limits: Limits) -> Device {
    let root = tempfile::tempdir().unwrap();
    let paths = paths(root.path());
    let old = OutboxLocation::remote(&paths, &remote(old_hub, "dev-old")).unwrap();
    fill(&open(&old, limits), 1..=6);
    let location = OutboxLocation::remote(&paths, &remote(HUB, "dev-new")).unwrap();
    let current = Arc::new(open(&location, limits));
    let others = Arc::new(SetAsideOutboxes::new(location, current.clone()));
    Device { root, current, others, old: old.directory }
}

impl Device {
    async fn recover(&self, id: &str) -> Recovered {
        self.others.clone().recover(id.into(), CancellationToken::new(), || {}).await
    }

    fn old(&self) -> Outbox {
        self.current.open_another(&self.old).unwrap()
    }
}

/// 发件箱里批次的标识，排好序。
fn batches(outbox: &Outbox) -> Vec<String> {
    let mut ids: Vec<_> = outbox.due(1000, 1 << 40).unwrap().into_iter().filter_map(|record| record.item_id).collect();
    ids.sort();
    ids
}

/// 发件箱里的记录占着哪些序号：缺口的原因（批次与补写为空），第一个与最后一个。
fn accounted(outbox: &Outbox) -> Vec<(&'static str, i64, i64)> {
    let ranges = outbox.due(1000, 1 << 40).unwrap().into_iter().map(|record| match record.body {
        Body::Gap(gap) => {
            let reason = ["erased", "reinstall"].into_iter().find(|reason| *reason == gap.reason);
            (reason.expect("an expected reason"), gap.seq_from, gap.seq_to)
        }
        _ => ("", record.seq, record.seq),
    });
    ranges.collect()
}

fn conclude_everything(outbox: &Outbox) {
    for record in outbox.due(1000, 1 << 40).unwrap() {
        let (seq, token) = (record.seq, record.token);
        outbox.settle(&[Settlement { seq, token, verdict: Verdict::Concluded }]).unwrap();
    }
}

#[tokio::test(start_paused = true)]
async fn recovering_moves_everything_once_and_removes_the_old_outbox() {
    let device = device(HUB);
    device.current.append(&batch(7, 300)).unwrap();
    let waiting = device.others.waiting().unwrap();
    let [item] = &waiting[..] else { panic!("{waiting:?}") };
    assert_eq!((item.records, item.oldest, item.newest, item.is_same_hub), (6, Some(at(30)), Some(at(180)), true));
    // 列出来不等于恢复。
    assert_eq!(batches(&device.current), ids(7..=7));

    // 上一次并到一半被杀：一条已经写进现在的，还没从旧的里结束。
    {
        let old = device.old();
        let first = old.next_to_move().unwrap().unwrap();
        assert!(device.current.adopt(&first, &[], &old).unwrap());
    }
    assert_eq!(device.recover(&item.id).await, Recovered { records: 6, is_complete: true });
    assert_eq!(batches(&device.current), ids(1..=7));
    assert_eq!(device.current.status().unwrap().images, 3);
    assert_eq!(device.others.waiting().unwrap(), []);
    assert!(!device.old.exists());
    // 再点一次：已经没有了，不是失败。
    assert_eq!(device.recover(&item.id).await, Recovered { records: 0, is_complete: true });
}

/// 原来的 Hub 还欠着一次删除：并完之后也留着它，换回去时接着用。
#[tokio::test(start_paused = true)]
async fn an_outbox_that_still_owes_a_deletion_stays_after_it_was_recovered() {
    let device = device(OTHER_HUB);
    device.old().erase(range(0, 60)).unwrap();
    let id = device.others.waiting().unwrap().remove(0).id;
    assert_eq!(device.recover(&id).await, Recovered { records: 4, is_complete: true });
    assert_eq!(batches(&device.current), ids(3..=6));
    assert_eq!(device.current.pending_hub_erases().unwrap(), []);
    assert_eq!(device.others.waiting().unwrap(), []);

    let old = device.old();
    let pending: Vec<_> = old.pending_hub_erases().unwrap().iter().map(|erase| erase.range).collect();
    assert_eq!(pending, [range(0, 60)]);
    old.append(&batch(7, 300)).unwrap();
    assert_eq!(accounted(&old), [("erased", 1, 2), ("reinstall", 3, 6), ("", 7, 7)]);
}

#[tokio::test(start_paused = true)]
async fn a_crash_while_recovering_loses_and_duplicates_nothing() {
    let device = device(HUB);
    let commits = AtomicU32::new(0);
    device.current.lock().before_commit =
        Some(Box::new(
            move || {
                if commits.fetch_add(1, Ordering::SeqCst) == 2 { Err(OutboxError::Damaged) } else { Ok(()) }
            },
        ));
    let item = device.others.waiting().unwrap().remove(0);
    assert_eq!(device.recover(&item.id).await, Recovered { records: 2, is_complete: false });
    device.current.lock().before_commit = None;
    let rest = device.others.waiting().unwrap().remove(0);
    assert_eq!((rest.id == item.id, rest.records), (true, 4));
    assert_eq!(device.recover(&rest.id).await, Recovered { records: 4, is_complete: true });
    assert_eq!(batches(&device.current), ids(1..=6));
}

#[tokio::test(start_paused = true)]
async fn recovering_waits_for_space_and_does_not_crowd_out_new_records() {
    let device = device_with(HUB, Limits { max_records: 8, ..Limits::default() });
    fill(&device.current, 11..=15);
    let item = device.others.waiting().unwrap().remove(0);
    // Hub 一直连不上：到了时限先停下，什么也不丢。
    let started = Instant::now();
    assert_eq!(device.recover(&item.id).await, Recovered { records: 0, is_complete: false });
    assert!(started.elapsed() >= Duration::from_secs(30) && started.elapsed() < Duration::from_secs(60));

    let recovery = tokio::spawn({
        let (others, id) = (device.others.clone(), item.id.clone());
        async move { others.recover(id, CancellationToken::new(), || {}).await }
    });
    tokio::time::sleep(Duration::from_secs(1)).await;
    // 恢复期间不再列出，也不能删掉。
    assert_eq!(device.others.waiting().unwrap(), []);
    assert!(device.others.discard(&item.id).is_err());
    assert_eq!(batches(&device.current), ids(11..=15));
    while !recovery.is_finished() {
        conclude_everything(&device.current);
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    assert_eq!(recovery.await.unwrap(), Recovered { records: 6, is_complete: true });
    assert_eq!(device.current.status().unwrap().overflowed, 0);
}

#[tokio::test(start_paused = true)]
async fn stopping_interrupts_a_recovery_that_can_be_continued() {
    let device = device_with(HUB, Limits { max_records: 8, ..Limits::default() });
    fill(&device.current, 11..=15);
    let item = device.others.waiting().unwrap().remove(0);
    let stop = CancellationToken::new();
    let recovery = tokio::spawn(device.others.clone().recover(item.id, stop.clone(), || {}));
    tokio::time::sleep(Duration::from_secs(1)).await;
    stop.cancel();
    let recovered = tokio::time::timeout(Duration::from_millis(100), recovery).await.expect("stops at once").unwrap();
    assert_eq!(recovered, Recovered { records: 0, is_complete: false });
    assert_eq!(device.others.waiting().unwrap()[0].records, 6);
}

#[tokio::test(start_paused = true)]
async fn what_waits_for_recognition_and_what_lost_its_image_are_recovered_too() {
    let device = device(HUB);
    {
        let old = device.old();
        old.append(&batch_of(7, 210, vec![deferred_surface(surface_id(7, 1), None)])).unwrap();
        old.append(&batch_of(8, 240, vec![deferred_surface(surface_id(8, 1), Some(surface_id(7, 1)))])).unwrap();
        std::fs::remove_file(device.old.join("blobs").join(sha256(2))).unwrap();
    }
    let id = device.others.waiting().unwrap().remove(0).id;
    assert_eq!(device.recover(&id).await, Recovered { records: 8, is_complete: true });
    assert_eq!(batches(&device.current), ids(1..=8));
    let status = device.current.status().unwrap();
    assert_eq!((status.images, status.gaps), (2, 0));
    // 仍然只识别一次。
    let waiting = device.current.pending_recognitions(10).unwrap();
    assert_eq!(waiting.len(), 1);
    let targets: Vec<_> = waiting[0].targets.iter().map(|target| target.surface_id).collect();
    assert_eq!(targets, [surface_id(7, 1), surface_id(8, 1)]);
}

#[tokio::test(start_paused = true)]
async fn deleting_a_time_range_covers_the_outboxes_not_in_use() {
    let device = device(HUB);
    let paths = paths(device.root.path());
    let local = OutboxLocation::local(&paths);
    fill(&open(&local, Limits::default()), 1..=6);
    // 读不出来而改名留下的，旁边已经没有同名的发件箱。
    let unreadable =
        [paths.root().join("outbox.unreadable-1792378800"), device.old.with_file_name("dev-gone.unreadable-1")];
    for directory in &unreadable {
        std::fs::create_dir(directory).unwrap();
    }

    device.others.erase(range(0, 100)).unwrap();
    let old = device.old().status().unwrap();
    assert_eq!((old.batches, old.pending_erases), (3, 0));
    assert_eq!(open(&local, Limits::default()).status().unwrap().batches, 3);
    assert!(unreadable.iter().all(|directory| !directory.exists()));

    // 现在的发件箱里删除过、旧的里还在的（第 4 批）：恢复时不并进来。
    device.current.erase(range(0, 130)).unwrap();
    let id = device.others.waiting().unwrap().remove(0).id;
    assert_eq!(device.recover(&id).await, Recovered { records: 2, is_complete: true });
    assert_eq!(batches(&device.current), ids(5..=6));
}

/// 以前的身份没来得及在 Hub 上执行的删除：同一个 Hub 时交给现在的发件箱；另一个 Hub 时留着，不丢掉。
#[test]
fn pending_deletions_follow_the_same_hub() {
    let device = device(HUB);
    device.old().erase(range(0, 1000)).unwrap();
    device.others.tidy();
    let carried: Vec<_> = device.current.pending_hub_erases().unwrap().iter().map(|erase| erase.range).collect();
    assert_eq!(carried, [range(0, 1000)]);
    // 里面已经没有别的：不列出，目录也清掉。
    assert_eq!(device.others.waiting().unwrap(), []);
    assert!(!device.old.exists());

    let device = self::device(OTHER_HUB);
    assert!(!device.others.waiting().unwrap()[0].is_same_hub);
    device.old().erase(range(0, 1000)).unwrap();
    device.others.tidy();
    assert_eq!(device.current.pending_hub_erases().unwrap(), []);
    assert_eq!(device.others.waiting().unwrap(), []);
    assert_eq!(device.old().status().unwrap().pending_erases, 1);
}

#[test]
fn a_discarded_outbox_is_gone_but_not_the_deletions_it_still_owes() {
    let device = device(OTHER_HUB);
    let id = device.others.waiting().unwrap().remove(0).id;
    // 标识只用来比较：不认识的、想跑到别处去的都没有作用。
    for strange in ["", "..", &format!("{id}/../dev-new"), &format!("{}/", id)] {
        device.others.discard(strange).unwrap();
    }
    assert_eq!(device.old().status().unwrap().batches, 6);
    device.old().erase(range(0, 30)).unwrap();
    device.others.discard(&id).unwrap();
    let old = device.old();
    let status = old.status().unwrap();
    assert_eq!((status.pending(), status.images, status.pending_erases), (0, 0, 1));
    assert_eq!(device.others.waiting().unwrap(), []);
    // 换回那个 Hub 时接着用：只有真正删除过的时间段还挡着，序号也都有交代。
    assert!(!old.append(&batch(7, 20)).unwrap());
    assert!(old.append(&batch(8, 60)).unwrap());
    assert_eq!(accounted(&old), [("erased", 1, 6), ("", 7, 7)]);
    drop(old);

    let device = self::device(HUB);
    device.others.discard(&device.others.waiting().unwrap()[0].id).unwrap();
    assert!(!device.old.exists());
}

#[test]
fn with_the_devices_own_hub_nothing_is_offered_and_nothing_is_removed() {
    let device = device(HUB);
    let location = OutboxLocation::local(&paths(device.root.path()));
    let current = Arc::new(open(&location, Limits::default()));
    let others = SetAsideOutboxes::new(location, current);
    others.tidy();
    assert_eq!(others.waiting().unwrap(), []);
    assert_eq!(device.old().status().unwrap().batches, 6);
}

#[test]
fn records_kept_past_their_time_go_away_at_the_next_start() {
    let device = device(HUB);
    let limits = Limits { max_age: Some(Duration::from_secs(3600 - 100)), ..Limits::default() };
    let location = OutboxLocation::remote(&paths(device.root.path()), &remote(HUB, "dev-next")).unwrap();
    let current = Arc::new(open(&location, limits));
    SetAsideOutboxes::new(location, current).tidy();
    assert_eq!(device.old().status().unwrap().batches, 3);
}

#[test]
fn a_device_id_that_is_not_a_plain_name_has_no_outbox() {
    let paths = paths(Path::new("/data"));
    for device in ["", "..", "a/b", "a\\b", "dev-1.unreadable-2"] {
        assert!(OutboxLocation::remote(&paths, &remote(HUB, device)).is_err(), "{device}");
    }
    let location = OutboxLocation::remote(&paths, &remote(HUB, "dev-1")).unwrap();
    assert_eq!(location.directory, Path::new("/data/remote-hubs/a1a1a1a1a1a1a1a1/outbox/dev-1"));
}
