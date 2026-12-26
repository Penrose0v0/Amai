//! 发件箱与真实 Hub：结论都从 Hub 读，不听 Node 自己怎么说。没有设置 `AMAI_HUB_BIN` 时跳过。
#![cfg(unix)]

mod outbox_support;
mod seal_fixtures;

use std::fs;
use std::path::Path;
use std::time::Duration;

use amai_contract::hub::PrivacyLevel;
use amai_node_core::capture::{CapturedSurface, OcrLine, OcrResult, TextExtraction};
use amai_node_core::geometry::{Rect, UnitRect};
use amai_node_core::image::PixelImage;
use amai_node_core::outbox::{
    EraseError, EraseScope, HubIngestTransport, IngestOptions, IngestTransport, Limits, OutboxStatus, TimeRange,
};
use connectrpc::ErrorCode;
use outbox_support::*;
use seal_fixtures::{SECRET, color, decoded, line, pictured, recognized, window};
use uuid::Uuid;

fn surfaces(device: u32, batches: std::ops::RangeInclusive<u32>) -> Vec<Uuid> {
    batches.map(|n| surface_id(device, n)).collect()
}

/// 这个流已经连续到了末尾，没有空洞。
async fn assert_complete(device: &Device, status: &OutboxStatus) {
    assert_eq!(device.stream(&status.stream_id).await, (status.last_seq, Vec::new()));
}

// MARK: 送到，且只送到一次

#[tokio::test]
async fn a_paired_device_uploads_and_goes_on_after_the_hub_restarts() {
    let Some(mut hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::remote(&hub, "laptop").await;
    let node = Node::open(root.path(), &device, options(100)).await;
    let secret = notes(surface_id(1, 1), &format!("deploy {SECRET}"), &format!("export KEY={SECRET}\nplain line"));
    node.capture([seal(batch_id(1, 1), time_of(1), vec![secret])]).await;
    node.capture((2..=4).map(|n| batch(1, n, 2))).await;
    node.upload().await;

    let found = contents.observation(surface_id(1, 1)).await.unwrap();
    assert_eq!((found.device_id, found.app_name.as_deref()), (device.id().await, Some("Notes")));
    let texts: Vec<_> = found.blocks.iter().map(|block| block.text.as_str()).collect();
    assert_eq!(texts, ["export KEY=[已脱敏]", "plain line"]);
    assert_eq!(found.window_title.as_deref(), Some("deploy [已脱敏]"));
    for n in 2..=4 {
        assert_eq!(contents.has_image(surface_id(1, n)).await, has_picture(n, 2), "batch {n}");
    }
    let listed = contents.device(&device.id().await).await;
    assert_eq!((listed.roles, listed.gaps, listed.behind_tombstones), (vec!["sensor".to_owned()], 0, false));

    // Hub 重启之后令牌全部失效、连接都断了：用自己的密钥重新登录，不需要新的配对码。
    hub.kill();
    node.capture((5..=6).map(|n| batch(1, n, 0))).await;
    node.next_failure().await;
    assert_eq!(node.pipeline.status().await.unwrap().pending(), 2);
    hub.start().await.unwrap();
    node.pipeline.retry_now();
    node.is_drained().await;
    assert_eq!(contents.counts().await, (6, 6));
    assert_complete(&device, &node.pipeline.status().await.unwrap()).await;
    assert_eq!(device.id().await, listed.device_id);
}

#[tokio::test]
async fn everything_arrives_once_although_a_response_is_lost_and_the_hub_is_killed_at_work() {
    let Some(mut hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::remote(&hub, "laptop").await;
    let node = Node::open(root.path(), &device, options(4)).await;
    node.capture((1..=24).map(|n| batch(1, n, 3))).await;
    // Hub 保存了第二次请求，而这台设备没有收到结论。
    node.line.script.lock().unwrap().lost_responses.insert(2);
    node.pipeline.start();
    // 第四次请求发出几毫秒之后：Hub 正在处理它。
    node.line.is_sending(4).await;
    tokio::time::sleep(Duration::from_millis(3)).await;
    hub.kill();
    node.next_failure().await;
    hub.start().await.unwrap();
    node.is_drained().await;

    assert_eq!(contents.counts().await, (24, 24));
    assert_eq!(contents.stored(surfaces(1, 1..=24)).await.len(), 24);
    for n in (1..=24).filter(|n| has_picture(*n, 3)) {
        assert!(contents.has_image(surface_id(1, n)).await, "batch {n}");
    }
    assert_complete(&device, &node.pipeline.status().await.unwrap()).await;
    let upload = node.pipeline.statistics().upload;
    assert!(upload.duplicates >= 4 && upload.failures >= 2, "{upload:?}");
    assert_eq!((upload.rejected, node.pipeline.status().await.unwrap().dead_letters), (0, 0));
}

/// 从备份恢复的发件箱：已经送到过的重发一遍，新的内容用着 Hub 早已确认过的序号。两种都不能丢。
#[tokio::test]
async fn an_outbox_restored_from_a_backup_loses_and_repeats_nothing() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let (used, backup) = (root.path().join("used"), root.path().join("backup"));
    let device = Device::local(&hub);
    let node = Node::open(&used, &device, options(100)).await;
    node.capture((1..=3).map(|n| batch(1, n, 2))).await;
    node.pipeline.stop().await;
    copy_directory(&used, &backup);
    let node = Node::open(&used, &device, options(100)).await;
    node.capture((4..=6).map(|n| batch(1, n, 0))).await;
    node.upload().await;
    node.pipeline.stop().await;

    let node = Node::open(&backup, &device, options(100)).await;
    node.capture((7..=8).map(|n| batch(1, n, 0))).await;
    node.upload().await;
    let upload = node.pipeline.statistics().upload;
    assert_eq!((upload.duplicates, upload.stored), (3, 2));
    assert_eq!(contents.stored(surfaces(1, 1..=8)).await, surfaces(1, 1..=8));
    assert!(contents.has_image(surface_id(1, 2)).await);
}

fn copy_directory(from: &Path, to: &Path) {
    fs::create_dir_all(to).unwrap();
    for entry in fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.path().is_dir() {
            copy_directory(&entry.path(), &target);
        } else {
            fs::copy(entry.path(), target).unwrap();
        }
    }
}

#[tokio::test]
async fn a_picture_is_sent_once_although_its_answer_is_lost_or_several_windows_show_it() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::remote(&hub, "laptop").await;
    let node = Node::open(root.path(), &device, options(100)).await;
    let (a, b) = (surface_id(1, 1), surface_id(2, 1));
    let same = |id| with_picture(notes(id, "Notes", "same picture"), 5);
    node.capture([seal(batch_id(1, 1), time_of(1), vec![same(a), same(b)])]).await;
    node.line.script.lock().unwrap().lost_uploads = 1;
    node.upload().await;
    assert!(contents.has_image(a).await && contents.has_image(b).await);
    {
        // 第二次先问：Hub 已经有了。
        let script = node.line.script.lock().unwrap();
        assert_eq!((script.uploads, script.known_images), (1, 1));
    }
    assert_eq!(node.pipeline.statistics().upload.retried_later, 0);
}

#[tokio::test]
async fn two_devices_with_the_same_content_keep_their_own_records() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let devices = [Device::remote(&hub, "one").await, Device::remote(&hub, "two").await];
    let mut nodes = Vec::new();
    for (index, device) in (1..).zip(&devices) {
        let node = Node::open(&root.path().join(index.to_string()), device, options(5)).await;
        node.capture((1..=12).map(|n| batch(index, n, 1))).await;
        node.pipeline.start();
        nodes.push(node);
    }
    for (index, (node, device)) in (1..).zip(nodes.iter().zip(&devices)) {
        node.is_drained().await;
        for n in 1..=12 {
            let found = contents.observation(surface_id(index, n)).await.unwrap();
            assert_eq!(found.device_id, device.id().await);
            assert!(contents.has_image(surface_id(index, n)).await, "device {index}, batch {n}");
        }
        assert_eq!(node.pipeline.status().await.unwrap().dead_letters, 0);
    }
    assert_eq!(contents.counts().await, (24, 24));
}

// MARK: 放弃的部分

#[tokio::test]
async fn a_device_that_could_not_keep_everything_says_what_is_missing() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::remote(&hub, "laptop").await;
    let limits = Limits { max_records: 10, ..Default::default() };
    let node = Node::open(root.path(), &device, IngestOptions { limits, ..options(3) }).await;
    node.capture((1..=25).map(|n| batch(1, n, 0))).await;
    let before = node.pipeline.status().await.unwrap();
    assert!(before.records() <= 10 && before.overflowed > 0 && before.gaps_declared > 0, "{before:?}");
    node.upload().await;

    let kept = 25 - u32::try_from(before.overflowed).unwrap();
    // 留下的是最新的。
    assert_eq!(contents.stored(surfaces(1, 1..=25)).await, surfaces(1, 25 - kept + 1..=25));
    assert_complete(&device, &node.pipeline.status().await.unwrap()).await;
    let gaps = contents.device(&device.id().await).await.gaps;
    assert_eq!(u64::try_from(gaps).unwrap(), before.gaps_declared);
}

// MARK: 删除

#[tokio::test]
async fn nothing_from_an_erased_range_is_sent_or_kept_although_uploads_are_under_way() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::local(&hub);
    let node = Node::open(root.path(), &device, options(2)).await;
    node.line.script.lock().unwrap().delay = Duration::from_millis(30);
    node.capture((1..=20).map(|n| batch(1, n, 4))).await;
    node.pipeline.start();
    // 删除时有的已经送到，有的还在发件箱里，一批正在路上。
    node.line.is_sending(3).await;
    let erased = during(5, 12);
    node.erase(erased).await.unwrap();
    // 删除之后才到的、落在这段时间里的。
    node.capture([seal(batch_id(1, 31), time_of(8), vec![notes(surface_id(1, 31), "late", "late")])]).await;
    node.is_drained().await;

    let kept: Vec<_> = surfaces(1, 1..=20).into_iter().filter(|id| !surfaces(1, 5..=12).contains(id)).collect();
    assert_eq!(contents.stored(surfaces(1, 1..=20)).await, kept);
    assert_eq!(contents.observation(surface_id(1, 31)).await, None);
    assert_eq!((contents.counts().await.0, node.pipeline.statistics().erased), (12, 1));
    {
        let script = node.line.script.lock().unwrap();
        let is_erase = |sent: &Sent| matches!(sent, Sent::Erase(_));
        let after = script.sent.iter().skip_while(|sent| !is_erase(sent)).filter_map(|sent| match sent {
            Sent::Batches(ids) => Some(ids),
            Sent::Erase(_) => None,
        });
        let in_range: Vec<_> = (5..=12).chain([31]).map(|n| id_text(batch_id(1, n))).collect();
        assert!(after.flatten().all(|id| !in_range.contains(id)), "{:?}", script.sent);
    }
    assert_complete(&device, &node.pipeline.status().await.unwrap()).await;
    // Hub 的墓碑回到这台设备，处理之后告诉了 Hub。
    let id = device.id().await;
    soon("the acknowledgement", async {
        while contents.device(&id).await.behind_tombstones {
            node.pipeline.retry_now();
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert_eq!(*node.purged.lock().unwrap(), [erased, erased]);
}

#[tokio::test]
async fn an_erase_waits_for_the_hub_across_a_restart_goes_first_and_leaves_other_devices_alone() {
    let Some(mut hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let devices = [Device::remote(&hub, "one").await, Device::remote(&hub, "two").await];
    let mut nodes = Vec::new();
    for (index, device) in (1..).zip(&devices) {
        let node = Node::open(&root.path().join(index.to_string()), device, options(100)).await;
        // 两台设备上完全相同：文字与图像在 Hub 上共用。
        node.capture((1..=4).map(|n| batch(index, n, 1))).await;
        node.upload().await;
        nodes.push(node);
    }
    hub.kill();
    for (index, node) in (1..).zip(&nodes) {
        node.capture((5..=8).map(|n| batch(index, n, 1))).await;
    }
    // 两批已经送到，两批还在发件箱里。
    let failed = nodes[0].erase(during(3, 6)).await.unwrap_err();
    assert!(matches!(failed, EraseError::Hub(_)), "{failed:?}");
    nodes[0].pipeline.stop().await;
    nodes[0] = Node::open(&root.path().join("1"), &devices[0], options(100)).await;
    assert_eq!(nodes[0].pipeline.status().await.unwrap().pending_erases, 1);
    nodes[0].pipeline.start();
    nodes[0].next_failure().await;
    assert_eq!(nodes[0].line.batches(), Vec::<String>::new());

    hub.start().await.unwrap();
    for node in &nodes {
        node.is_drained().await;
    }
    assert_eq!(nodes[0].pipeline.statistics().upload.hub_erases, 1);
    assert_eq!(nodes[1].pipeline.statistics().upload.tombstones, 0);
    for n in 1..=8 {
        let is_kept = !(3..=6).contains(&n);
        assert_eq!(contents.has_image(surface_id(1, n)).await, is_kept, "batch {n} of the first device");
        assert!(contents.has_image(surface_id(2, n)).await, "batch {n} of the second device");
    }
    assert_eq!(contents.counts().await.0, 4 + 8);
}

/// 从 Hub 的界面删除：设备上还没送到的也不能再出现。
#[tokio::test]
async fn an_erase_made_on_the_hub_reaches_what_a_device_still_holds() {
    let Some(mut hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::remote(&hub, "laptop").await;
    let node = Node::open(root.path(), &device, options(100)).await;
    node.capture((1..=2).map(|n| batch(1, n, 0))).await;
    node.upload().await;
    hub.kill();
    node.capture((3..=6).map(|n| batch(1, n, 0))).await;
    node.pipeline.stop().await;
    hub.start().await.unwrap();
    contents.erase(during(2, 4)).await;

    let node = Node::open(root.path(), &device, options(1)).await;
    node.upload().await;
    assert_eq!(contents.stored(surfaces(1, 1..=6)).await, [1, 5, 6].map(|n| surface_id(1, n)));
    let id = device.id().await;
    soon("the acknowledgement", async {
        while contents.device(&id).await.behind_tombstones {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert_eq!(*node.purged.lock().unwrap(), [during(2, 4)]);
    // 之后再采到这段时间的（时钟被调回去）也不写。
    node.capture([batch(1, 3, 0)]).await;
    assert_eq!(node.pipeline.statistics().erased, 1);
}

/// 在 Hub 那台机器上删除时另一台不在线：它还没送到的那部分，回来之后也不再出现。
#[tokio::test]
async fn an_erase_on_one_node_covers_what_another_recorded_while_it_was_away() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let (home, laptop) = (Device::local(&hub), Device::remote(&hub, "laptop").await);
    let [at_home, away] = ["home", "laptop"].map(|name| root.path().join(name));
    let node = Node::open(&at_home, &home, options(100)).await;
    node.capture((1..=6).map(|n| batch(1, n, 0))).await;
    node.upload().await;
    let other = Node::open(&away, &laptop, options(100)).await;
    other.capture((1..=2).map(|n| batch(2, n, 0))).await;
    other.upload().await;
    other.pipeline.stop().await;
    let other = Node::open(&away, &laptop, options(1)).await;
    other.capture((3..=6).map(|n| batch(2, n, 0))).await;

    let erased = during(2, 4);
    node.erase(erased).await.unwrap();
    for device in 1..=2 {
        let kept = contents.stored(surfaces(device, 1..=6)).await;
        assert!(!kept.iter().any(|id| surfaces(device, 2..=4).contains(id)), "device {device}: {kept:?}");
    }

    other.upload().await;
    for device in 1..=2 {
        assert_eq!(contents.stored(surfaces(device, 1..=6)).await, [1, 5, 6].map(|n| surface_id(device, n)));
    }
    // 第一批的回答里带着墓碑，从那以后这段时间的内容不再离开这台设备。
    assert_eq!(other.line.batches(), [3, 5, 6].map(|n| id_text(batch_id(2, n))));
    assert_eq!(*other.purged.lock().unwrap(), [erased]);
    let id = laptop.id().await;
    soon("the acknowledgement", async {
        while contents.device(&id).await.behind_tombstones {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
}

/// 两种删除的范围不同：没有权限时不自己换成另一种，那不再是用户要的删除。
#[tokio::test]
async fn a_device_that_may_only_report_cannot_erase_for_every_device() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::remote(&hub, "sensor").await;
    let node = Node::open(root.path(), &device, options(100)).await;
    node.capture((1..=2).map(|n| batch(1, n, 0))).await;
    node.upload().await;
    let everywhere = HubIngestTransport::new(device.hub.clone(), EraseScope::AllDevices);
    let refused = everywhere.erase(during(1, 2)).await.unwrap_err();
    assert_eq!(refused.error.code(), Some(ErrorCode::Unauthenticated));
    assert_eq!(contents.counts().await.0, 2);
}

// MARK: 复检

#[tokio::test]
async fn the_hub_checks_l4_again_and_what_it_cannot_take_yet_does_not_hold_up_the_rest() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::remote(&hub, "laptop").await;
    let node = Node::open(root.path(), &device, options(100)).await;
    let vault = CapturedSurface {
        app_name: Some("1Password".into()),
        app_id: Some("com.1password.1password".into()),
        ..notes(surface_id(1, 1), "Vault", "Bank login\nRecovery codes")
    };
    let batch_of = |n, surface| seal(batch_id(1, n), time_of(n), vec![surface]);
    let keyword = "my password is hunter2\nnothing here";
    let mut tampered = batch_of(3, notes(surface_id(1, 3), "Notes", keyword));
    // 有缺陷的 Node 漏了 L4 判定。
    tampered.surfaces[0].text.blocks.iter_mut().for_each(|block| block.l4 = false);
    let mut unchecked = batch_of(4, notes(surface_id(1, 4), "Plain", "ordinary text"));
    unchecked.l4_rules_version = None;
    // 规则比 Hub 的新：等 Hub 升级。没有脱敏版本：永远不收。
    let mut newer = batch(1, 5, 0);
    newer.l4_rules_version = Some("rules-99".into());
    let mut stale = batch(1, 6, 0);
    stale.redaction_version = 0;
    let keyword = batch_of(2, notes(surface_id(1, 2), "Notes", keyword));
    node.capture([batch_of(1, vault), keyword, tampered, unchecked, newer, stale, batch(1, 7, 0)]).await;
    node.pipeline.start();
    soon("the conclusions", async {
        while node.pipeline.status().await.unwrap().records() > 1 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;

    let (l4, none) = (PrivacyLevel::PRIVACY_LEVEL_L4, PrivacyLevel::PRIVACY_LEVEL_UNSPECIFIED);
    for (n, title, blocks) in
        [(1, l4, vec![l4, l4]), (2, none, vec![l4, none]), (3, none, vec![l4, none]), (4, l4, vec![l4])]
    {
        let found = contents.observation(surface_id(1, n)).await.unwrap();
        let levels: Vec<_> = found.blocks.iter().map(|block| block.privacy_level.as_known().unwrap()).collect();
        assert_eq!((found.title_privacy_level.as_known().unwrap(), levels), (title, blocks), "batch {n}");
    }
    assert_eq!(contents.stored(surfaces(1, 5..=7)).await, surfaces(1, 7..=7));
    let status = node.pipeline.status().await.unwrap();
    assert_eq!((status.batches, status.dead_letters), (1, 1));
    assert_eq!(device.stream(&status.stream_id).await, (4, vec![6, 7]));
    assert_eq!(node.pipeline.statistics().upload.retried_later, 1);
}

/// Hub 按内容块的坐标遮挡 L4 的行：坐标要正好落在那一行的像素上。只露出一部分的窗口，画面补到整个窗口大小之后也一样。
#[tokio::test]
async fn protected_lines_are_where_the_hub_masks_them() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let node = Node::open(root.path(), &Device::local(&hub), options(100)).await;
    // 只有右下的四分之一露在屏幕上，一单位两像素；画面里那一行是红的，其余是蓝的。
    let shown = Rect::new(300.0, 250.0, 200.0, 150.0);
    let is_line = |x: u32, y: u32| (80..320).contains(&x) && (180..210).contains(&y);
    let pixels = (0..300).flat_map(|y| (0..400).map(move |x| (x, y)));
    let pixels = pixels.flat_map(|(x, y)| if is_line(x, y) { [0, 0, 255, 255] } else { [255, 0, 0, 255] }).collect();
    let picture = PixelImage::from_bgra(400, 300, 400 * 4, pixels).unwrap();
    let line = OcrLine { bounds: Some(UnitRect::new(0.6, 0.8, 0.3, 0.05)), ..line("password: hunter2", 0.0) };
    let text = TextExtraction::Fresh(OcrResult { lines: vec![line] });
    let id = surface_id(1, 1);
    let surface = pictured(CapturedSurface { id, ..window(text) }, &picture, shown);
    node.capture([seal(batch_id(1, 1), time_of(1), vec![surface])]).await;
    node.upload().await;

    let found = contents.observation(id).await.unwrap();
    let [block] = &found.blocks[..] else { panic!("{:?}", found.blocks) };
    assert_eq!(block.privacy_level, PrivacyLevel::PRIVACY_LEVEL_L4);
    let image = decoded(&contents.image(id, 4320).await.unwrap());
    assert_eq!((image.width(), image.height()), (800, 600));
    let place = |unit: f64, length: u32| (unit * f64::from(length)).round() as u32;
    let (left, right) = (place(block.r#box.x, 800), place(block.r#box.x + block.r#box.width, 800));
    let (top, bottom) = (place(block.r#box.y, 600), place(block.r#box.y + block.r#box.height, 600));
    // 压缩会让边缘的几个像素混色。
    let is_red = |x, y| matches!(color(&image, x, y), [b, _, r] if r > 200 && b < 60);
    let is_blue = |x, y| matches!(color(&image, x, y), [b, _, r] if b > 200 && r < 60);
    for (x, y) in [(left + 4, top + 4), (right - 5, top + 4), (left + 4, bottom - 5), (right - 5, bottom - 5)] {
        assert!(is_red(x, y), "({x}, {y}) is {:?}", color(&image, x, y));
    }
    let (middle, center) = ((left + right) / 2, (top + bottom) / 2);
    for (x, y) in [(left - 9, center), (right + 8, center), (middle, top - 9), (middle, bottom + 8)] {
        assert!(is_blue(x, y), "({x}, {y}) is {:?}", color(&image, x, y));
    }
}

// MARK: 事后识别

#[tokio::test]
async fn text_that_is_recognized_later_completes_what_was_uploaded_before() {
    use amai_node_core::capture::DeferredRecognition;
    use amai_node_core::seal::deferred::RecognitionQueue;

    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::local(&hub);
    let node = Node::open(root.path(), &device, options(100)).await;
    let waiting = |n, same_as| {
        let deferral = DeferredRecognition {
            reason: "deferred".into(),
            raw_ref: "2026-12-27/segment.mp4#4".into(),
            region: UnitRect::new(0.5, 0.25, 0.25, 0.5),
            visible_parts: Vec::new(),
            coverage: seal_fixtures::FRAME,
            same_as,
        };
        let surface =
            CapturedSurface { text: TextExtraction::Deferred(deferral), ..notes(surface_id(1, n), "Reading list", "") };
        seal(batch_id(1, n), time_of(n), vec![surface])
    };
    let first = surface_id(1, 1);
    node.capture([waiting(1, None), waiting(2, Some(first)), waiting(3, None)]).await;
    node.upload().await;
    assert_eq!(contents.awaiting_recognition().await, 3);
    assert_eq!(contents.observation(first).await.unwrap().ocr_state, "deferred");

    // 识别期间用户删除了第三批的时间：做完的结果不写回去。
    let tasks = RecognitionQueue::pending(&*node.pipeline, 10).await.unwrap();
    assert_eq!(tasks.iter().map(|task| task.targets.len()).collect::<Vec<_>>(), [2, 1]);
    node.erase(during(3, 3)).await.unwrap();
    let recognized = recognized(&format!("Quantum computing\nexport KEY={SECRET}"));
    let completions =
        (1..=3).map(|n| sealer().seal_recognition(surface_id(1, n), Some("com.apple.Notes"), &recognized));
    RecognitionQueue::complete(&*node.pipeline, completions.collect()).await.unwrap();
    node.is_drained().await;
    for n in 1..=2 {
        let found = contents.observation(surface_id(1, n)).await.unwrap();
        let texts: Vec<_> = found.blocks.iter().map(|block| block.text.as_str()).collect();
        assert_eq!((found.ocr_state.as_str(), texts), ("fresh", vec!["Quantum computing", "export KEY=[已脱敏]"]));
    }
    assert_eq!(contents.observation(surface_id(1, 3)).await, None);
    assert_eq!(contents.awaiting_recognition().await, 0);
    assert_eq!(node.pipeline.status().await.unwrap().dead_letters, 0);
}

// MARK: 换身份、换 Hub

#[tokio::test]
async fn a_revoked_device_stops_and_after_pairing_again_recovers_what_was_left() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let lost = Device::remote(&hub, "Air").await;
    let other = Device::remote(&hub, "other").await;
    let node = Node::open(root.path(), &lost, options(3)).await;
    node.capture((1..=6).map(|n| batch(1, n, 2))).await;
    // Hub 保存了前三批，而这台设备没有收到结论就被吊销了。
    let old_id = lost.id().await;
    {
        let mut script = node.line.script.lock().unwrap();
        script.lost_responses.insert(1);
        script.delay = Duration::from_millis(50);
    }
    node.pipeline.start();
    node.next_failure().await;
    contents.revoke(&old_id).await;
    soon("the refusal", async {
        while !node.pipeline.statistics().upload.last_failure.unwrap().contains("unauthenticated") {
            node.next_failure().await;
        }
    })
    .await;
    node.pipeline.stop().await;
    assert_eq!(node.pipeline.status().await.unwrap().pending(), 6);
    // 身份没有被悄悄换掉：重新配对要用户来做。别的设备照常。
    assert_eq!(lost.id().await, old_id);
    let unaffected = Node::open(&root.path().join("other"), &other, options(100)).await;
    unaffected.capture([batch(2, 1, 0)]).await;
    unaffected.upload().await;

    let paired = Device::remote(&hub, "Air").await;
    assert_ne!(paired.id().await, old_id);
    let node = Node::open(root.path(), &paired, options(3)).await;
    node.capture((7..=8).map(|n| batch(1, n, 2))).await;
    node.upload().await;
    // 用户确认之前，旧的内容不上传。
    assert_eq!(contents.stored(surfaces(1, 1..=8)).await, [1, 2, 3, 7, 8].map(|n| surface_id(1, n)));
    let waiting = node.pipeline.set_aside().await.unwrap();
    assert_eq!(waiting.len(), 1);
    assert_eq!((waiting[0].records, waiting[0].is_same_hub), (6, true));
    assert_eq!((waiting[0].oldest, waiting[0].newest), (Some(time_of(1)), Some(time_of(6))));

    let recovered = node.pipeline.recover(waiting[0].id.clone()).await;
    assert_eq!((recovered.records, recovered.is_complete), (6, true));
    node.is_drained().await;
    assert_eq!(contents.stored(surfaces(1, 1..=8)).await, surfaces(1, 1..=8));
    for n in 1..=8 {
        assert_eq!(contents.has_image(surface_id(1, n)).await, has_picture(n, 2), "batch {n}");
    }
    // 以旧身份送到过的三批：Hub 不让另一台设备改写它们。内容一条不少，只留下元数据。
    assert_eq!(node.pipeline.status().await.unwrap().dead_letters, 3);
    assert_complete(&paired, &node.pipeline.status().await.unwrap()).await;
    assert!(node.pipeline.set_aside().await.unwrap().is_empty());
}

/// 同一台机器上的设备被吊销之后自动重新登记，发件箱还是原来那个：Hub 不收旧身份的流。
#[tokio::test]
async fn an_outbox_goes_on_in_a_new_stream_when_the_device_got_a_new_identity() {
    let Some(hub) = launch().await else { return };
    let (root, contents) = (tempfile::tempdir().unwrap(), Contents::of(&hub));
    let device = Device::local(&hub);
    let node = Node::open(root.path(), &device, options(100)).await;
    node.capture((1..=3).map(|n| batch(1, n, 0))).await;
    node.upload().await;
    let (before, old_id) = (node.pipeline.status().await.unwrap(), device.id().await);
    contents.revoke(&old_id).await;
    node.capture((4..=6).map(|n| batch(1, n, 2))).await;
    node.is_drained().await;

    let after = node.pipeline.status().await.unwrap();
    assert_ne!((&after.stream_id, &device.id().await), (&before.stream_id, &old_id));
    assert_eq!(contents.stored(surfaces(1, 1..=6)).await, surfaces(1, 1..=6));
    assert_complete(&device, &after).await;
    assert_eq!((after.dead_letters, after.overflowed), (0, 0));
}

#[tokio::test]
async fn moving_to_another_hub_takes_only_what_the_user_agreed_to() {
    let (Some(mut first), Some(second)) = (launch().await, launch().await) else { return };
    let root = tempfile::tempdir().unwrap();
    let old = Device::remote(&first, "Air").await;
    let node = Node::open(root.path(), &old, options(100)).await;
    node.capture((1..=3).map(|n| batch(1, n, 0))).await;
    node.upload().await;
    first.kill();
    node.capture((4..=6).map(|n| batch(1, n, 2))).await;
    // 在原来的 Hub 上还没有做成的删除。
    let failed: TimeRange = during(2, 2);
    assert!(matches!(node.erase(failed).await, Err(EraseError::Hub(_))));
    node.pipeline.stop().await;

    let new = Device::remote(&second, "Air").await;
    let contents = Contents::of(&second);
    let node = Node::open(root.path(), &new, options(100)).await;
    // 与原来的 Hub 上要删的时间相同，而这个 Hub 上的没有人要删。
    node.capture([seal(batch_id(2, 2), time_of(2), vec![notes(surface_id(2, 2), "Notes", "on the second hub")])]).await;
    node.upload().await;
    let waiting = node.pipeline.set_aside().await.unwrap();
    assert_eq!(waiting.iter().map(|outbox| (outbox.records, outbox.is_same_hub)).collect::<Vec<_>>(), [(3, false)]);
    assert_eq!(contents.counts().await.0, 1);
    assert!(node.pipeline.recover(waiting[0].id.clone()).await.is_complete);
    node.is_drained().await;
    assert_eq!(contents.stored(surfaces(1, 1..=6)).await, surfaces(1, 4..=6));
    assert!(contents.has_image(surface_id(1, 4)).await && contents.has_image(surface_id(1, 6)).await);
    assert!(contents.observation(surface_id(2, 2)).await.is_some());
    assert!(node.pipeline.set_aside().await.unwrap().is_empty());
    node.pipeline.stop().await;

    // 换回来：已经并走的不再送一份，欠着的删除在这里做完。
    first.start().await.unwrap();
    let node = Node::open(root.path(), &old, options(100)).await;
    node.capture([batch(1, 7, 0)]).await;
    node.upload().await;
    let contents = Contents::of(&first);
    assert_eq!(contents.stored(surfaces(1, 1..=7)).await, [1, 3, 7].map(|n| surface_id(1, n)));
    assert_complete(&old, &node.pipeline.status().await.unwrap()).await;
}
