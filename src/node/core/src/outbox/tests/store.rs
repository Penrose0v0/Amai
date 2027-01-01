//! 发件箱本身：序号、持久化、上限与缺口、删除、事后识别的等待、文件权限、写到一半中断、打不开。

use std::path::Path;
use std::sync::mpsc;
use std::time::Duration;

use amai_contract::hub::{GapNotice, stream_record::Body};
use rusqlite::Connection;

use super::super::records::{Record, RecordKind};
use super::super::store::{Limits, Outbox, Settlement, Verdict};
use super::super::{OutboxError, unix_seconds};
use super::*;
use crate::clock::Clock;
use crate::wire;

const EVERYTHING: u64 = 1 << 40;

fn open(directory: &Path) -> Outbox {
    open_with(directory, Limits::default(), &clock())
}

fn open_with(directory: &Path, limits: Limits, clock: &Arc<ManualClock>) -> Outbox {
    Outbox::open(directory, "macos", limits, clock.clone()).unwrap()
}

fn due(outbox: &Outbox) -> Vec<Record> {
    outbox.due(1000, EVERYTHING).unwrap()
}

fn seqs(outbox: &Outbox) -> Vec<i64> {
    due(outbox).iter().map(|record| record.seq).collect()
}

fn settle(outbox: &Outbox, record: &Record, verdict: Verdict) {
    outbox.settle(&[Settlement { seq: record.seq, token: record.token, verdict }]).unwrap();
}

fn gap(record: &Record) -> &GapNotice {
    match &record.body {
        Body::Gap(gap) => gap,
        _ => panic!("record {} is not a gap", record.seq),
    }
}

/// 它占住的最后一个序号。
fn last_seq(record: &Record) -> i64 {
    if record.kind == RecordKind::Gap { gap(record).seq_to } else { record.seq }
}

fn stored_images(directory: &Path) -> usize {
    std::fs::read_dir(directory.join("blobs")).unwrap().count()
}

#[test]
fn sequence_numbers_and_the_stream_survive_reopening() {
    let directory = tempfile::tempdir().unwrap();
    let first = open(directory.path());
    assert!(first.append(&batch(1, 0)).unwrap());
    assert!(first.append(&batch(2, 10)).unwrap());
    let stream = first.stream_id();
    assert!(stream.starts_with("macos-"));
    drop(first);

    let outbox = open(directory.path());
    assert_eq!(outbox.stream_id(), stream);
    outbox.append(&batch(3, 20)).unwrap();
    let records = due(&outbox);
    assert_eq!(records.iter().map(|record| record.seq).collect::<Vec<_>>(), [1, 2, 3]);
    settle(&outbox, &records[1], Verdict::Concluded);
    assert_eq!(seqs(&outbox), [1, 3]);
    // 最后一条被结束之后，它的序号也不再给别的记录。
    settle(&outbox, &records[2], Verdict::Concluded);
    outbox.append(&batch(4, 30)).unwrap();
    assert_eq!(seqs(&outbox), [1, 4]);
}

#[test]
fn a_restarted_stream_keeps_its_records_and_accounts_for_every_earlier_number() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    for n in 1..=8 {
        outbox.append(&batch(n, i64::from(n))).unwrap();
    }
    outbox.erase(range(4, 5)).unwrap();
    // 剩下 1、缺口 4–5、7：头尾与中间都有已经交出的。
    for record in due(&outbox).iter().filter(|record| [2, 3, 6, 8].contains(&record.seq)) {
        settle(&outbox, record, Verdict::Concluded);
    }
    let old = outbox.stream_id();
    outbox.restart_stream().unwrap();
    let new = outbox.stream_id();
    assert_ne!(new, old);
    drop(outbox);

    let outbox = open(directory.path());
    assert_eq!(outbox.stream_id(), new);
    let records = due(&outbox);
    let ranges: Vec<_> = records.iter().map(|record| (record.seq, last_seq(record), record.kind)).collect();
    let (batch_, gap_) = (RecordKind::Batch, RecordKind::Gap);
    assert_eq!(ranges, [(1, 1, batch_), (2, 3, gap_), (4, 5, gap_), (6, 6, gap_), (7, 7, batch_), (8, 8, gap_)]);
    assert_eq!(
        [1, 2, 3, 5].map(|index| gap(&records[index]).reason.as_str()),
        ["reinstall", "erased", "reinstall", "reinstall"]
    );
    assert_eq!(gap(&records[1]).dropped_batches, 0);
    outbox.append(&batch(9, 9)).unwrap();
    assert_eq!(seqs(&outbox).last(), Some(&9));
}

#[test]
fn a_verdict_for_an_older_version_of_a_record_does_nothing() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    outbox.append(&batch(1, 0)).unwrap();
    let sent = due(&outbox).remove(0);
    outbox.erase(range(0, 0)).unwrap();
    // 同一个序号现在是缺口：批次的结论（甚至拒绝）不能把它删掉，Hub 还不知道这个缺口。
    settle(&outbox, &sent, Verdict::Concluded);
    settle(&outbox, &sent, Verdict::Rejected("invalid".into()));
    let now = due(&outbox).remove(0);
    assert_eq!((now.seq, now.kind), (1, RecordKind::Gap));
    assert_eq!(outbox.status().unwrap().dead_letters, 0);
}

#[test]
fn over_the_record_limit_the_oldest_become_a_gap_in_their_place() {
    let directory = tempfile::tempdir().unwrap();
    let limits = Limits { max_records: 10, max_age: None, ..Limits::default() };
    let outbox = open_with(directory.path(), limits, &clock());
    for n in 1..=11 {
        outbox.append(&batch(n, i64::from(n))).unwrap();
    }
    let records = due(&outbox);
    let first = gap(&records[0]);
    assert_eq!((records[0].seq, last_seq(&records[0])), (1, 2));
    assert_eq!((first.seq_from, first.seq_to, first.dropped_batches), (1, 2, 2));
    assert_eq!(first.reason, "capacity");
    assert_eq!(first.start_time.as_option().and_then(wire::from_timestamp), Some(at(1)));
    assert_eq!(first.end_time.as_option().and_then(wire::from_timestamp), Some(at(2)));
    assert_eq!(records[1..].iter().map(|record| record.seq).collect::<Vec<_>>(), (3..=11).collect::<Vec<_>>());

    // 反复裁剪并进同一条缺口，不攒出一串。
    for n in 12..=30 {
        outbox.append(&batch(n, i64::from(n))).unwrap();
    }
    let records = due(&outbox);
    let gaps: Vec<_> = records.iter().filter(|record| record.kind == RecordKind::Gap).collect();
    assert_eq!(gaps.len(), 1);
    let kept = records.len() - 1;
    assert_eq!(gap(gaps[0]).dropped_batches as usize, 30 - kept);
    assert_eq!(gap(gaps[0]).start_time.as_option().and_then(wire::from_timestamp), Some(at(1)));
    assert_eq!(last_seq(gaps[0]) + 1, records[1].seq);
    let status = outbox.status().unwrap();
    assert_eq!(status.overflowed as usize, 30 - kept);
    assert_eq!(status.pending() as usize, kept);
}

#[test]
fn over_the_byte_limit_images_go_first_with_their_own_gap() {
    let directory = tempfile::tempdir().unwrap();
    let probe = open(&directory.path().join("probe"));
    probe.append(&batch_with_image(99, 0, 99)).unwrap();
    let one = probe.status().unwrap().bytes;
    let limits = Limits { max_bytes: one * 7 / 2, max_age: None, ..Limits::default() };
    let path = directory.path().join("outbox");
    let outbox = open_with(&path, limits, &clock());
    for n in 1..=6 {
        outbox.append(&batch_with_image(n, i64::from(n), u8::try_from(n).unwrap())).unwrap();
    }
    let status = outbox.status().unwrap();
    assert_eq!((status.batches, status.overflowed), (6, 0));
    assert!(status.bytes <= limits.max_bytes);
    let records = due(&outbox);
    let mut lost = 0;
    for record in records.iter().filter(|record| record.kind == RecordKind::Gap) {
        let notice = gap(record);
        assert_eq!((notice.seq_from, notice.seq_to), (record.seq, record.seq));
        assert_eq!((notice.dropped_batches, notice.reason.as_str()), (0, "capacity"));
        lost += notice.dropped_images;
    }
    assert!(lost > 0);
    assert_eq!(status.images + u64::try_from(lost).unwrap(), 6);
    // 去掉图像的批次里不再引用图像，文字还在，文件也删了。
    let Body::Batch(stripped) = &records[0].body else { panic!("the oldest batch is gone") };
    assert!(records[0].images.is_empty() && stripped.surfaces[0].image.is_unset());
    assert_eq!(stripped.surfaces[0].text.blocks.len(), 2);
    assert_eq!(stored_images(&path) as u64, status.images);
}

#[test]
fn records_past_the_retention_period_become_a_gap_even_without_new_ones() {
    let directory = tempfile::tempdir().unwrap();
    let clock = clock();
    let outbox = open_with(directory.path(), Limits::default(), &clock);
    let mut expiring = batch_with_image(1, 0, 1);
    expiring.surfaces.push(deferred_surface(surface_id(1, 2), None));
    outbox.append(&expiring).unwrap();
    outbox.append(&batch(2, 7200)).unwrap();
    clock.set_now(at(30 * 86400 + 60));
    outbox.trim().unwrap();
    // Hub 上不会有这一批了，它的面不必再识别。
    assert_eq!(outbox.status().unwrap().awaiting_recognition, 0);
    let records = due(&outbox);
    assert_eq!(gap(&records[0]).reason, "retention");
    assert_eq!((gap(&records[0]).dropped_batches, gap(&records[0]).dropped_images), (1, 1));
    assert_eq!(records[1].seq, 2);
    assert_eq!(outbox.status().unwrap().overflowed, 1);
    assert_eq!(stored_images(directory.path()), 0);
}

#[test]
fn erasing_a_range_leaves_gaps_and_keeps_later_records_in_it_out() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    for n in 1..=6 {
        outbox.append(&batch_with_image(n, i64::from(n) * 60, u8::try_from(n).unwrap())).unwrap();
    }
    // 两端都包含；端点颠倒也一样。
    let id = outbox.erase(range(240, 120)).unwrap().unwrap();
    let records = due(&outbox);
    let kinds: Vec<_> = records.iter().map(|record| (record.seq, last_seq(record), record.kind)).collect();
    let expected =
        [(1, 1, RecordKind::Batch), (2, 4, RecordKind::Gap), (5, 5, RecordKind::Batch), (6, 6, RecordKind::Batch)];
    assert_eq!(kinds, expected);
    assert_eq!(gap(&records[1]).reason, "erased");
    assert_eq!(stored_images(directory.path()), 3);
    assert!(!outbox.append(&batch(7, 180)).unwrap());
    assert!(!outbox.append(&batch(8, 240)).unwrap());
    assert!(outbox.append(&batch(9, 241)).unwrap());
    // 用户自己删除的不算"放弃"。
    assert_eq!(outbox.status().unwrap().overflowed, 0);

    // 重新打开之后仍然记得：删除还没有在 Hub 上执行，时间段也还挡着。
    drop(outbox);
    let outbox = open(directory.path());
    assert!(!outbox.append(&batch(10, 200)).unwrap());
    let pending = outbox.pending_hub_erases().unwrap();
    assert_eq!(pending.iter().map(|erase| (erase.id, erase.range)).collect::<Vec<_>>(), [(id, range(120, 240))]);
    outbox.mark_hub_erased(id).unwrap();
    assert!(outbox.pending_hub_erases().unwrap().is_empty());
}

/// 删除"今天"时终点在未来：之后采到的不能被它一直丢掉。
#[test]
fn a_range_that_reaches_into_the_future_is_erased_up_to_now() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    let pending = || outbox.pending_hub_erases().unwrap().iter().map(|erase| erase.range).collect::<Vec<_>>();
    outbox.append(&batch(1, 3000)).unwrap();
    outbox.erase(range(0, 86_400)).unwrap();
    assert_eq!(pending(), [range(0, 3600)]);
    // 删除之前采到、现在才封装好的仍然不写。
    assert!(!outbox.append(&batch(2, 3600)).unwrap());
    assert!(outbox.append(&batch(3, 3601)).unwrap());

    // 整段都在未来：没有可删的，也不欠 Hub 什么。
    assert_eq!(outbox.erase(range(7200, 9000)).unwrap(), None);
    assert_eq!(pending().len(), 1);
    assert!(outbox.append(&batch(4, 8000)).unwrap());
}

/// 系统时间被往回调过：存着的内容可能晚于现在。它们在要删的时间段里，照样要删。
#[test]
fn what_is_dated_after_now_is_erased_too() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    // 批次已经上传，面还等着识别。
    outbox.append(&batch_of(1, 5400, vec![deferred_surface(surface_id(1, 1), None)])).unwrap();
    settle(&outbox, &due(&outbox)[0], Verdict::Concluded);
    outbox.append(&batch(2, 5000)).unwrap();
    outbox.append(&batch(3, 9000)).unwrap();

    outbox.erase(range(0, 6000)).unwrap();
    assert_eq!(outbox.pending_hub_erases().unwrap()[0].range, range(0, 5400));
    assert!(outbox.pending_recognitions(10).unwrap().is_empty());
    let kinds: Vec<_> = due(&outbox).iter().map(|record| (record.seq, record.kind)).collect();
    assert_eq!(kinds, [(2, RecordKind::Gap), (3, RecordKind::Batch)]);
}

/// 白天省下的文字识别晚上才补：要删的那一天散落在后来的批次之间，每一段换成一条缺口。
/// 删完之前新的内容写不进来，积压再多也要很快。为每一段都把积压扫描一遍的话，这里要十几秒。
#[test]
fn a_range_scattered_over_a_large_backlog_is_erased_quickly() {
    const RECORDS: u64 = 20_000;
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    let backlog = "WITH RECURSIVE n(seq) AS (SELECT 1 UNION ALL SELECT seq + 1 FROM n WHERE seq < ?1)
                   INSERT INTO record (seq, last_seq, token, kind, wall_time, body, digest, bytes)
                   SELECT seq, seq, seq, IIF(seq % 4 = 0, 'recognition', 'batch'), IIF(seq % 4 = 0, ?2, ?3),
                          zeroblob(1000), x'', 1000 FROM n";
    let filled = outbox.write(|tx, _| {
        let next = (RECORDS + 1).to_string();
        tx.execute(backlog, rusqlite::params![RECORDS, unix_seconds(at(0)), unix_seconds(at(3000))])?;
        tx.execute("INSERT OR REPLACE INTO meta VALUES ('next_seq', ?1), ('next_token', ?1)", [next])?;
        Ok(())
    });
    filled.unwrap();

    let started = Instant::now();
    outbox.erase(range(0, 60)).unwrap();
    let elapsed = started.elapsed();
    let status = outbox.status().unwrap();
    assert_eq!((status.batches, status.recognitions, status.gaps), (RECORDS * 3 / 4, 0, RECORDS / 4));
    assert!(elapsed < Duration::from_secs(3), "{elapsed:?}");
}

#[test]
fn erased_text_is_not_left_in_the_files() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    let mut secret = batch(1, 60);
    secret.surfaces[0].text = text(&["the walrus plan 7f3a"]);
    outbox.append(&secret).unwrap();
    outbox.append(&batch(2, 120)).unwrap();
    // 已经交给 Hub、从表里删掉的那一条同样不能还从空闲页里读出来。
    let mut sent = batch(3, 180);
    sent.surfaces[0].text = text(&["the walrus plan 9c1e"]);
    outbox.append(&sent).unwrap();
    settle(&outbox, &due(&outbox)[2], Verdict::Concluded);

    outbox.erase(range(60, 60)).unwrap();
    for name in ["outbox.sqlite", "outbox.sqlite-wal"] {
        let bytes = std::fs::read(directory.path().join(name)).unwrap();
        let found = |needle: &[u8]| bytes.windows(needle.len()).any(|window| window == needle);
        assert!(!found(b"walrus plan"), "{name} still holds erased text");
    }
    assert_eq!(due(&outbox).len(), 2);
}

#[test]
fn tombstones_erase_once_and_advance_the_acknowledgement() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    for n in 1..=3 {
        outbox.append(&batch(n, i64::from(n) * 60)).unwrap();
    }
    assert_eq!(outbox.tombstone_ack().unwrap(), 0);
    outbox.apply_tombstone(8, range(60, 60)).unwrap();
    outbox.apply_tombstone(8, range(60, 60)).unwrap();
    outbox.apply_tombstone(5, range(120, 120)).unwrap();
    // 编号较小的后到，不把确认往回拨。
    assert_eq!(outbox.tombstone_ack().unwrap(), 8);
    let records = due(&outbox);
    assert_eq!(records.len(), 2);
    assert_eq!((gap(&records[0]).seq_from, gap(&records[0]).seq_to), (1, 2));
    // Hub 上已经删过了，不需要再去删。
    assert!(outbox.pending_hub_erases().unwrap().is_empty());
    assert!(!outbox.append(&batch(4, 60)).unwrap());
    let database = Connection::open(directory.path().join("outbox.sqlite")).unwrap();
    let ranges: i64 = database.query_row("SELECT COUNT(*) FROM erased_range", [], |row| row.get(0)).unwrap();
    assert_eq!(ranges, 2);
}

#[test]
fn a_write_interrupted_before_its_commit_leaves_no_record_and_no_file() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    outbox.append(&batch_with_image(1, 1, 1)).unwrap();
    outbox.lock().before_commit = Some(Box::new(|| Err(OutboxError::Damaged)));
    // 新的图像删掉；与已有的记录共用的那张不能删。
    assert!(outbox.append(&batch_with_image(2, 2, 2)).is_err());
    assert!(outbox.append(&batch_with_image(3, 3, 1)).is_err());
    outbox.lock().before_commit = None;
    assert_eq!(stored_images(directory.path()), 1);
    assert_eq!(outbox.status().unwrap().images, 1);
    assert!(outbox.image(&due(&outbox)[0].images[0].sha256).is_some());
    // 没有提交的那几条从来没有发出去过，序号接着用。
    outbox.append(&batch(4, 4)).unwrap();
    assert_eq!(seqs(&outbox), [1, 2]);
}

#[test]
fn a_crash_in_the_middle_of_a_write_keeps_what_was_committed() {
    let directory = tempfile::tempdir().unwrap();
    let (path, crashed) = (directory.path().join("outbox"), directory.path().join("crashed"));
    let outbox = open(&path);
    for n in 1..=5 {
        outbox.append(&batch_with_image(n, i64::from(n), u8::try_from(n).unwrap())).unwrap();
    }
    // 图像已经落盘、记录还没提交的那一刻，磁盘上的样子；预写日志的末尾再加上写了一半的一页。
    let (from, to) = (path.clone(), crashed.clone());
    outbox.lock().before_commit = Some(Box::new(move || {
        copy_directory(&from, &to);
        Err(OutboxError::Damaged)
    }));
    assert!(outbox.append(&batch_with_image(6, 6, 6)).is_err());
    let log = crashed.join("outbox.sqlite-wal");
    let mut bytes = std::fs::read(&log).unwrap();
    bytes.extend((0..2048_u32).map(|index| (index * 31).to_le_bytes()[0]));
    std::fs::write(&log, bytes).unwrap();
    assert_eq!(stored_images(&crashed), 6);

    let restarted = open(&crashed);
    assert_eq!(restarted.stream_id(), outbox.stream_id());
    let status = restarted.status().unwrap();
    assert_eq!((status.batches, status.images), (5, 5));
    assert_eq!(stored_images(&crashed), 5);
    restarted.append(&batch_with_image(7, 7, 7)).unwrap();
    assert_eq!(seqs(&restarted), [1, 2, 3, 4, 5, 6]);
}

/// 数据库的共享内存文件不带上：下一个打开它的进程会按预写日志重建，Windows 上用着时也读不了。
fn copy_directory(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        if entry.file_name() == "outbox.sqlite-shm" {
            continue;
        }
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_directory(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), target).unwrap();
        }
    }
}

#[test]
fn an_image_released_by_one_record_while_another_appends_it_stays_on_disk() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = Arc::new(open(directory.path()));
    outbox.append(&batch_with_image(1, 1, 7)).unwrap();
    let first = due(&outbox).remove(0);
    let sha256 = first.images[0].sha256.clone();
    // 第二条写好了图像、还没有写记录时，另一个线程给第一条下结论，它释放的正是同一张图。
    let (started, start) = mpsc::channel();
    let concluding = {
        let outbox = outbox.clone();
        std::thread::spawn(move || {
            start.recv().unwrap();
            settle(&outbox, &first, Verdict::Concluded);
        })
    };
    outbox.lock().before_commit = Some(Box::new(move || {
        let _ = started.send(());
        std::thread::sleep(Duration::from_millis(50));
        Ok(())
    }));
    outbox.append(&batch_with_image(2, 2, 7)).unwrap();
    concluding.join().unwrap();
    let records = due(&outbox);
    assert_eq!(records.iter().map(|record| record.seq).collect::<Vec<_>>(), [2]);
    assert_eq!(records[0].images[0].sha256, sha256);
    assert!(outbox.image(&sha256).is_some());
}

#[test]
fn an_image_that_does_not_match_its_hash_is_declared_lost_and_the_text_is_kept() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    let mut damaged = batch(1, 0);
    let SealedImage::Encoded(good) = image(1) else { unreachable!() };
    let about = ImageDescription { sha256: "0".repeat(64), ..good.describe() };
    damaged.surfaces[0].image = Some(SealedImage::Encoded(EncodedImage::already_redacted(good.data().clone(), about)));
    outbox.append(&damaged).unwrap();
    let records = due(&outbox);
    let Body::Batch(sent) = &records[0].body else { panic!("no batch") };
    assert!(sent.surfaces[0].image.is_unset());
    assert_eq!(sent.surfaces[0].text.blocks.len(), 2);
    assert_eq!((gap(&records[1]).reason.as_str(), gap(&records[1]).dropped_images), ("failure", 1));
    assert_eq!(stored_images(directory.path()), 0);

    // 补写的也一样。
    let id = surface_id(2, 1);
    outbox.append(&batch_of(2, 10, vec![deferred_surface(id, None)])).unwrap();
    let result = RecognitionCompletion { image: damaged.surfaces.remove(0).image, ..completion(id, "hello") };
    assert_eq!(outbox.complete(&[result]).unwrap(), [id]);
    let records = due(&outbox);
    let kinds: Vec<_> = records[2..].iter().map(|record| record.kind).collect();
    assert_eq!(kinds, [RecordKind::Batch, RecordKind::Recognition, RecordKind::Gap]);
    let Body::Recognition(sent) = &records[3].body else { panic!("no completion") };
    assert!(sent.image.is_unset() && sent.text.blocks.len() == 1);
}

#[test]
fn a_damaged_record_becomes_a_gap_instead_of_blocking_the_rest() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    for n in 1..=3 {
        outbox.append(&batch(n, i64::from(n))).unwrap();
    }
    outbox.lock().connection.execute("UPDATE record SET body = x'00ff' WHERE seq = 2", []).unwrap();
    assert_eq!(seqs(&outbox), [1, 3]);
    let records = due(&outbox);
    assert_eq!(records.iter().map(|record| record.seq).collect::<Vec<_>>(), [1, 2, 3]);
    assert_eq!((gap(&records[1]).reason.as_str(), gap(&records[1]).dropped_batches), ("failure", 1));

    // 缺口声明自己坏了：它占住的序号仍然要告诉 Hub，也不能一直"到时刻了却发不出去"。
    outbox.erase(range(1, 3)).unwrap();
    outbox.lock().connection.execute("UPDATE record SET digest = x'00' WHERE seq = 1", []).unwrap();
    assert_eq!(seqs(&outbox), [2, 3]);
    let records = due(&outbox);
    assert_eq!((records[0].seq, last_seq(&records[0])), (1, 1));
    assert_eq!(gap(&records[0]).reason, "failure");
}

#[test]
fn what_is_due_is_limited_by_count_and_by_bytes_but_never_empty() {
    let directory = tempfile::tempdir().unwrap();
    let clock = clock();
    let outbox = open_with(directory.path(), Limits::default(), &clock);
    for n in 1..=4 {
        outbox.append(&batch_with_image(n, i64::from(n), u8::try_from(n).unwrap())).unwrap();
    }
    let records = due(&outbox);
    let one = records[0].bytes + records[0].images[0].bytes;
    assert_eq!(outbox.due(3, EVERYTHING).unwrap().len(), 3);
    assert_eq!(outbox.due(100, one * 2).unwrap().len(), 2);
    assert_eq!(outbox.due(100, 1).unwrap().len(), 1);
    // 已经在 Hub 上的图像不占请求的字节。
    outbox.mark_uploaded(&[records[0].images[0].sha256.clone()], true).unwrap();
    assert_eq!(outbox.due(100, one * 2).unwrap().len(), 2);
    assert_eq!(outbox.due(100, one * 2 + records[0].bytes).unwrap().len(), 3);

    // 推迟的到时刻才给出，不挡住后面的。
    let until = at(3600) + Duration::from_secs(60);
    settle(&outbox, &records[0], Verdict::Postponed { until, reason: "host_unavailable".into() });
    assert_eq!(seqs(&outbox), [2, 3, 4]);
    for record in &records[1..] {
        settle(&outbox, record, Verdict::Postponed { until: until + Duration::from_secs(1), reason: String::new() });
    }
    assert!(seqs(&outbox).is_empty());
    assert_eq!(outbox.next_attempt().unwrap(), Some(until));
    clock.advance(Duration::from_secs(60));
    let retried = due(&outbox);
    assert_eq!(retried.iter().map(|record| (record.seq, record.attempts)).collect::<Vec<_>>(), [(1, 1)]);
}

#[test]
fn a_clock_set_back_does_not_strand_postponed_records() {
    let directory = tempfile::tempdir().unwrap();
    let clock = clock();
    let outbox = open_with(directory.path(), Limits::default(), &clock);
    outbox.append(&batch(1, 1)).unwrap();
    outbox.append(&batch_of(2, 2, vec![deferred_surface(surface_id(2, 1), None)])).unwrap();
    // 系统时间一度快了三天。
    clock.set_now(at(3 * 86400));
    let until = clock.now() + Duration::from_secs(300);
    for record in due(&outbox) {
        settle(&outbox, &record, Verdict::Postponed { until, reason: String::new() });
    }
    outbox.postpone_recognition(surface_id(2, 1), 1, until).unwrap();
    assert!(due(&outbox).is_empty() && outbox.pending_recognitions(1).unwrap().is_empty());
    clock.set_now(at(3600));
    assert_eq!(seqs(&outbox), [1, 2]);
    assert_eq!(outbox.pending_recognitions(1).unwrap().len(), 1);
}

#[test]
fn rejected_records_leave_only_metadata_and_only_the_latest_are_kept() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    for n in 1..=1010 {
        outbox.append(&batch(n, 60)).unwrap();
    }
    let rejections: Vec<_> = outbox
        .due(1010, EVERYTHING)
        .unwrap()
        .iter()
        .map(|record| Settlement {
            seq: record.seq,
            token: record.token,
            verdict: Verdict::Rejected("redaction_too_old".into()),
        })
        .collect();
    outbox.settle(&rejections).unwrap();
    let status = outbox.status().unwrap();
    assert_eq!((status.pending(), status.dead_letters, status.bytes), (0, 1000, 0));
    // 用户删除那段时间时，连元数据一起去掉。
    outbox.erase(range(60, 60)).unwrap();
    assert_eq!(outbox.status().unwrap().dead_letters, 0);
}

#[test]
fn the_status_agrees_with_the_tables_after_every_kind_of_change() {
    let directory = tempfile::tempdir().unwrap();
    let limits = Limits { max_records: 20, max_bytes: 60_000, max_age: None };
    let outbox = open_with(directory.path(), limits, &clock());
    let check = |outbox: &Outbox| {
        let store = outbox.lock();
        let sum = |sql: &str| store.connection.query_row(sql, [], |row| row.get::<_, u64>(0)).unwrap();
        let expected = (
            sum("SELECT COUNT(*) FROM record WHERE kind = 'batch'"),
            sum("SELECT COUNT(*) FROM record WHERE kind = 'gap'"),
            sum("SELECT COUNT(*) FROM blob"),
            sum("SELECT COALESCE(SUM(bytes), 0) FROM record") + sum("SELECT COALESCE(SUM(bytes), 0) FROM blob"),
        );
        drop(store);
        let status = outbox.status().unwrap();
        assert_eq!((status.batches, status.gaps, status.images, status.bytes), expected);
    };
    for n in 1..=40 {
        outbox.append(&batch_with_image(n, i64::from(n), u8::try_from(n % 9).unwrap())).unwrap();
        check(&outbox);
        if n % 7 == 0 {
            let record = due(&outbox).remove(0);
            settle(&outbox, &record, Verdict::Concluded);
            check(&outbox);
        }
    }
    outbox.erase(range(30, 33)).unwrap();
    check(&outbox);
    // 失败的写入连同统计一起回滚。
    outbox.lock().before_commit = Some(Box::new(|| Err(OutboxError::Damaged)));
    assert!(outbox.append(&batch_with_image(50, 50, 50)).is_err());
    check(&outbox);
    drop(outbox);
    check(&open_with(directory.path(), limits, &clock()));
}

// MARK: 事后识别

#[test]
fn surfaces_with_the_same_picture_wait_for_one_recognition() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    let (a, b, c) = (surface_id(1, 1), surface_id(2, 1), surface_id(3, 1));
    outbox.append(&batch_of(1, 10, vec![deferred_surface(a, None)])).unwrap();
    outbox.append(&batch_of(2, 20, vec![deferred_surface(b, Some(a))])).unwrap();
    // 指向的那个自己也在等别人：直接指向最前面的。
    outbox.append(&batch_of(3, 30, vec![deferred_surface(c, Some(b))])).unwrap();
    let tasks = outbox.pending_recognitions(10).unwrap();
    assert_eq!(tasks.len(), 1);
    let task = &tasks[0];
    assert_eq!((task.surface_id, task.wall_time, task.attempts), (a, at(10), 0));
    assert_eq!((task.reason.as_str(), task.raw_ref.as_str()), ("deferred", "seg.mp4#4"));
    assert_eq!(task.region, UnitRect::new(0.5, 0.25, 0.25, 0.5));
    // 没有窗口几何时用画面的范围。
    assert_eq!(task.frame, Rect::new(700.0, 100.0, 500.0, 400.0));
    assert_eq!(task.targets.iter().map(|target| target.surface_id).collect::<Vec<_>>(), [a, b, c]);
    assert_eq!(task.targets[1].wall_time, at(20));
    assert_eq!(task.targets[1].app_id.as_deref(), Some("com.apple.Notes"));
    assert!(task.targets[1].is_window);
    let waiting = |outbox: &Outbox| {
        let status = outbox.status().unwrap();
        (status.awaiting_recognition, status.recognitions)
    };
    assert_eq!(waiting(&outbox), (3, 0));

    // 从早到晚写，不论交来的先后。
    let results = [completion(c, "hello"), completion(a, "hello"), completion(b, "hello")];
    assert_eq!(outbox.complete(&results).unwrap(), [a, b, c]);
    let written: Vec<_> = due(&outbox)[3..].iter().map(|record| record.wall_time).collect();
    assert_eq!(written, [at(10), at(20), at(30)].map(|time| Some(unix_seconds(time))));
    assert!(outbox.complete(&results).unwrap().is_empty());
    assert!(outbox.pending_recognitions(10).unwrap().is_empty());
    assert_eq!(waiting(&outbox), (0, 3));
}

#[test]
fn a_surface_whose_leader_is_gone_waits_on_its_own() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    let (a, b) = (surface_id(1, 1), surface_id(2, 1));
    outbox.append(&batch_of(1, 10, vec![deferred_surface(a, None)])).unwrap();
    outbox.append(&batch_of(2, 20, vec![deferred_surface(b, Some(a))])).unwrap();
    outbox.erase(range(10, 10)).unwrap();
    let tasks = outbox.pending_recognitions(10).unwrap();
    assert_eq!(tasks.iter().map(|task| task.surface_id).collect::<Vec<_>>(), [b]);
    // 删除时正在识别的那个面，结果不写回来。
    assert_eq!(outbox.complete(&[completion(a, "late"), completion(b, "kept")]).unwrap(), [b]);
    assert_eq!(due(&outbox).iter().filter(|record| record.kind == RecordKind::Recognition).count(), 1);

    // 领头的那一批并进了别的发件箱，之后停在半路。
    let (c, d) = (surface_id(3, 1), surface_id(4, 1));
    let outbox = open(&directory.path().join("moved"));
    outbox.append(&batch_of(3, 30, vec![deferred_surface(c, None)])).unwrap();
    outbox.append(&batch_of(4, 40, vec![deferred_surface(d, Some(c))])).unwrap();
    outbox.hand_over(&outbox.next_to_move().unwrap().unwrap()).unwrap();
    drop(outbox);
    let tasks = open(&directory.path().join("moved")).pending_recognitions(10).unwrap();
    assert_eq!(tasks.iter().map(|task| task.surface_id).collect::<Vec<_>>(), [d]);
}

#[test]
fn a_failed_recognition_waits_and_remembers_its_attempts() {
    let directory = tempfile::tempdir().unwrap();
    let clock = clock();
    let outbox = open_with(directory.path(), Limits::default(), &clock);
    let id = surface_id(1, 1);
    let mut surface = deferred_surface(id, None);
    let parts = vec![UnitRect::new(0.0, 0.0, 0.5, 1.0), UnitRect::new(0.5, 0.25, 0.5, 0.75)];
    surface.local.deferral.as_mut().unwrap().visible_parts.clone_from(&parts);
    outbox.append(&batch_of(1, 10, vec![surface])).unwrap();
    outbox.postpone_recognition(id, 1, clock.now() + Duration::from_secs(60)).unwrap();
    assert!(outbox.pending_recognitions(10).unwrap().is_empty());
    clock.advance(Duration::from_secs(60));
    let tasks = outbox.pending_recognitions(10).unwrap();
    assert_eq!((tasks[0].attempts, &tasks[0].visible_parts), (1, &parts));
    // 不知道哪些部分属于这个窗口时不能识别整块：别的窗口的内容会算到它头上。
    outbox.lock().connection.execute("UPDATE deferred SET visible_parts = 'x'", []).unwrap();
    assert!(outbox.pending_recognitions(10).unwrap().is_empty());
}

#[test]
fn a_completion_brings_its_picture_along() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    let id = surface_id(1, 1);
    outbox.append(&batch_of(1, 10, vec![deferred_surface(id, None)])).unwrap();
    let result = RecognitionCompletion { image: Some(image(3)), ..completion(id, "hello") };
    outbox.complete(&[result]).unwrap();
    let records = due(&outbox);
    let Body::Recognition(completed) = &records[1].body else { panic!("no completion") };
    assert_eq!(completed.text.blocks[0].text, "hello");
    assert_eq!(completed.image.sha256, records[1].images[0].sha256);
    assert_eq!(stored_images(directory.path()), 1);
    outbox.erase(range(10, 10)).unwrap();
    assert_eq!(stored_images(directory.path()), 0);
}

// MARK: 磁盘上的样子

#[cfg(unix)]
#[test]
fn everything_on_disk_is_private_to_the_user() {
    use std::os::unix::fs::PermissionsExt;
    let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("nested/outbox");
    let outbox = open(&path);
    outbox.append(&batch_with_image(1, 0, 1)).unwrap();
    assert_eq!((mode(&path), mode(&path.join("blobs"))), (0o700, 0o700));
    let blob = std::fs::read_dir(path.join("blobs")).unwrap().next().unwrap().unwrap().path();
    for file in [path.join("outbox.sqlite"), path.join("outbox.sqlite-wal"), path.join("outbox.sqlite-shm"), blob] {
        assert_eq!(mode(&file), 0o600, "{}", file.file_name().unwrap().to_string_lossy());
    }
}

/// 系统自带的 SQLite 缺省让检查点等驱动器写完，随应用编译的不等：少了它，断电可能毁掉整个数据库，连同全部积压。
#[test]
fn checkpoints_wait_for_the_drive() {
    let directory = tempfile::tempdir().unwrap();
    let outbox = open(directory.path());
    let setting = |name| outbox.lock().connection.pragma_query_value(None, name, |row| row.get::<_, i64>(0)).unwrap();
    assert_eq!((setting("checkpoint_fullfsync"), setting("synchronous")), (1, 2));
}

#[test]
fn an_unreadable_outbox_is_moved_aside_until_it_expires_or_something_is_erased() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("outbox");
    std::fs::create_dir(&path).unwrap();
    std::fs::write(path.join("outbox.sqlite"), "this is not a database, and long enough to look at").unwrap();
    let clock = clock();
    let now = clock.now().as_second();
    let (expired, recent) = (now - 40 * 86400, now - 20 * 86400);
    for stamp in [expired, recent] {
        std::fs::create_dir(root.path().join(format!("outbox.unreadable-{stamp}"))).unwrap();
    }
    let outbox = open_with(&path, Limits::default(), &clock);
    let aside = root.path().join(format!("outbox.unreadable-{now}"));
    assert!(aside.join("outbox.sqlite").exists());
    assert!(!root.path().join(format!("outbox.unreadable-{expired}")).exists());
    assert!(root.path().join(format!("outbox.unreadable-{recent}")).exists());
    outbox.append(&batch(1, 1)).unwrap();
    assert_eq!(seqs(&outbox), [1]);
    // 里面的记录无法按时间段处理：任何一次删除都整个删掉，不论范围。
    outbox.erase(range(100_000, 200_000)).unwrap();
    assert_eq!(std::fs::read_dir(root.path()).unwrap().count(), 1);
    assert_eq!(seqs(&outbox), [1]);
}

#[test]
fn an_outbox_that_is_only_temporarily_unusable_is_not_moved_aside() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("outbox");
    let first = open(&path);
    first.append(&batch(1, 1)).unwrap();
    drop(first);
    // 数据库的位置上是一个打不开的东西（这里是目录）：换一个新的发件箱会把原来的记录搁在一边。
    std::fs::rename(path.join("outbox.sqlite"), root.path().join("kept")).unwrap();
    std::fs::create_dir(path.join("outbox.sqlite")).unwrap();
    assert!(Outbox::open(&path, "macos", Limits::default(), clock()).is_err());
    std::fs::remove_dir(path.join("outbox.sqlite")).unwrap();
    std::fs::rename(root.path().join("kept"), path.join("outbox.sqlite")).unwrap();
    assert_eq!(seqs(&open(&path)), [1]);
}
