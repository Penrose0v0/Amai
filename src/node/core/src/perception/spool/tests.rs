use std::fs::File;

use tempfile::TempDir;
use uuid::Uuid;

use super::fixtures::PlainCodec;
use super::*;
use crate::capture::TriggerKind;
use crate::clock::ManualClock;
use crate::perception::privacy::SkipReason;

const DAY: &str = "2025-10-09";
const SECOND: Duration = Duration::from_secs(1);

struct Fixture {
    root: TempDir,
    clock: Arc<ManualClock>,
    codec: Arc<PlainCodec>,
}

impl Fixture {
    fn new() -> Self {
        let clock = Arc::new(ManualClock::new("2025-10-09T08:53:20.123Z".parse().unwrap()));
        Self { root: TempDir::new().unwrap(), clock, codec: Arc::default() }
    }

    fn open(&self, settings: SpoolSettings) -> RawSpool {
        RawSpool::open(self.root.path().into(), settings, self.codec.clone(), self.clock.clone(), TimeZone::UTC)
            .unwrap()
    }

    /// 写一帧和它的索引行，再把时间拨快一秒。
    fn capture(&self, spool: &RawSpool, display_id: u32, image: &PixelImage) -> FrameRef {
        let now = self.clock.now();
        let mut writer = spool.writer();
        let frame = writer.append_frame(display_id, image, now).unwrap();
        writer.append_event(&event(now, frame.clone())).unwrap();
        self.clock.advance(SECOND);
        frame
    }

    fn path(&self, relative: &str) -> PathBuf {
        self.root.path().join(relative)
    }

    fn files(&self) -> Vec<String> {
        let mut files: Vec<String> = fs::read_dir(self.path(DAY))
            .map(|entries| entries.map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect())
            .unwrap_or_default();
        files.sort();
        files
    }

    fn index(&self) -> Vec<String> {
        let lines = fs::read_to_string(self.path(DAY).join(INDEX)).unwrap_or_default();
        lines.lines().map(str::to_owned).collect()
    }
}

fn event(wall_time: Timestamp, frame: FrameRef) -> SpoolEvent {
    let frame = FrameEvent {
        frame,
        display_id: 1,
        focus_display_id: None,
        app_name: Some("Editor".into()),
        app_id: Some("com.example.editor".into()),
        trigger: TriggerKind::Timer,
        layout_hash: 0xff00,
        change_distance: None,
        duplicate_of: None,
    };
    SpoolEvent {
        id: Uuid::nil(),
        wall_time,
        mono_time: 7,
        idle_seconds: Some(2.5),
        content: SpoolEventContent::Frame(frame),
    }
}

fn image(shade: u8, side: u32) -> PixelImage {
    PixelImage::filled(side, side, [shade, 0, 255 - shade])
}

fn shade(availability: FrameAvailability) -> Option<u8> {
    match availability {
        FrameAvailability::Available(image) => Some(image.row(0)[0]),
        FrameAvailability::Pending | FrameAvailability::Expired => None,
    }
}

fn set_modified(path: &Path, at: Timestamp) {
    File::options().write(true).open(path).unwrap().set_modified(at.into()).unwrap();
}

// MARK: 磁盘上的样子

#[cfg(unix)]
#[test]
fn only_the_user_can_enter_the_directory_even_if_it_was_left_open() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = Fixture::new();
    let root = fixture.root.path();
    fs::set_permissions(root, PermissionsExt::from_mode(0o755)).unwrap();
    fixture.open(SpoolSettings::default());
    assert_eq!(fs::metadata(root).unwrap().permissions().mode() & 0o777, 0o700);
}

// MARK: 分段

#[test]
fn frames_can_be_read_back_once_their_segment_is_finished() {
    let fixture = Fixture::new();
    let spool = fixture.open(SpoolSettings::default());
    let frames: Vec<FrameRef> = (0..3).map(|shade| fixture.capture(&spool, 1, &image(shade, 16))).collect();
    assert_eq!(frames[2].to_string(), "2025-10-09/20251009_085320123_d1.mp4#2");
    assert!(frames.iter().all(|frame| frame.segment == frames[0].segment));
    assert!(matches!(spool.frame(&frames[0]), FrameAvailability::Pending));

    let before = spool.total_bytes();
    spool.writer().finish_segments();
    assert!(spool.total_bytes() > before);
    let read: Vec<_> = frames.iter().map(|frame| shade(spool.frame(frame))).collect();
    assert_eq!(read, [Some(0), Some(1), Some(2)]);
    let beyond = FrameRef { index: 3, ..frames[0].clone() };
    assert!(matches!(spool.frame(&beyond), FrameAvailability::Expired));
}

#[test]
fn a_new_segment_starts_when_the_current_one_is_full_too_old_or_of_another_size() {
    let fixture = Fixture::new();
    let limits = SpoolSettings { max_segment_frames: 2, max_segment_duration: 60 * SECOND, ..Default::default() };
    let spool = fixture.open(limits);
    let mut positions = Vec::new();
    for side in [16, 16, 16, 8] {
        positions.push(fixture.capture(&spool, 1, &image(0, side)));
    }
    assert_eq!(positions[0].segment, positions[1].segment);
    assert_ne!(positions[2].segment, positions[1].segment);
    assert_ne!(positions[3].segment, positions[2].segment);
    fixture.clock.advance(58 * SECOND);
    assert_eq!(fixture.capture(&spool, 1, &image(0, 8)).segment, positions[3].segment);
    // 用户把系统时间拨回去了：仍按实际过去的时间换段。
    fixture.clock.set_now("2025-10-09T01:00:00Z".parse().unwrap());
    assert_ne!(fixture.capture(&spool, 1, &image(0, 8)).segment, positions[3].segment);
}

#[test]
fn displays_write_separate_segments() {
    let fixture = Fixture::new();
    let spool = fixture.open(SpoolSettings::default());
    let mut frames = Vec::new();
    for shade in 0..4 {
        frames
            .push((fixture.capture(&spool, 1, &image(shade, 16)), fixture.capture(&spool, 5, &image(100 + shade, 8))));
    }
    assert!(frames.iter().all(|(one, five)| one.segment == frames[0].0.segment && five.segment == frames[0].1.segment));
    assert_eq!(frames[3].1.index, 3);

    // 5 号显示器断开了。
    spool.writer().finish_other_segments(&HashSet::from([1]));
    assert_eq!(shade(spool.frame(&frames[2].1)), Some(102));
    assert!(matches!(spool.frame(&frames[2].0), FrameAvailability::Pending));
}

#[test]
fn segments_left_by_a_crash_are_recovered_or_marked_broken() {
    let fixture = Fixture::new();
    let spool = fixture.open(SpoolSettings::default());
    let frame = fixture.capture(&spool, 1, &image(9, 16));
    fixture.capture(&spool, 1, &image(10, 16));
    drop(spool);
    // 最后一帧只写了一半。
    let part = with_suffix(&fixture.path(&frame.segment), WRITING);
    let length = fs::metadata(&part).unwrap().len();
    File::options().write(true).open(&part).unwrap().set_len(length - 10).unwrap();
    fs::write(fixture.path(DAY).join("20251009_000000000_d1.mp4.part"), "garbage").unwrap();

    let spool = fixture.open(SpoolSettings::default());
    assert_eq!(shade(spool.frame(&frame)), Some(9));
    assert_eq!(fixture.files(), ["20251009_000000000_d1.mp4.broken", "20251009_085320123_d1.mp4", INDEX]);
    let on_disk: u64 =
        fixture.files().iter().map(|name| fs::metadata(fixture.path(DAY).join(name)).unwrap().len()).sum();
    assert_eq!(spool.total_bytes(), on_disk);
}

#[test]
fn an_encoder_failure_does_not_lose_the_frames_already_written() {
    let fixture = Fixture::new();
    let spool = fixture.open(SpoolSettings::default());
    let frame = fixture.capture(&spool, 1, &image(9, 16));
    fixture.codec.fails_to_append.store(true, Ordering::SeqCst);
    fixture.codec.fails_to_finish.store(true, Ordering::SeqCst);
    assert!(spool.writer().append_frame(1, &image(10, 16), fixture.clock.now()).is_err());
    assert_eq!(shade(spool.frame(&frame)), Some(9));
    // 新的分段一帧都没写成：不留下空文件。
    assert!(spool.writer().append_frame(1, &image(10, 16), fixture.clock.now()).is_err());
    assert_eq!(fixture.files().len(), 2, "{:?}", fixture.files());

    fixture.codec.fails_to_append.store(false, Ordering::SeqCst);
    assert_ne!(fixture.capture(&spool, 1, &image(11, 16)).segment, frame.segment);
}

// MARK: 索引

#[test]
fn index_lines_keep_the_format_already_on_disk() {
    let duplicate = Uuid::from_u128(0xA);
    let frame = FrameRef { segment: "2025-10-09/20251009_085320123_d1.mp4".into(), index: 3 };
    let mut event = event("2025-10-09T08:53:20.999Z".parse().unwrap(), frame);
    let SpoolEventContent::Frame(content) = &mut event.content else { unreachable!() };
    content.focus_display_id = Some(2);
    content.change_distance = Some(4);
    content.duplicate_of = Some(duplicate);
    let line = String::from_utf8(event.to_line()).unwrap();
    assert_eq!(
        line,
        concat!(
            r#"{"id":"00000000-0000-0000-0000-000000000000","kind":"screenFrame","metadata":{"app":"Editor","#,
            r#""bundleId":"com.example.editor","changeDistance":4,"displayId":1,"#,
            r#""duplicateOf":"00000000-0000-0000-0000-00000000000a","focusDisplayId":2,"frameIndex":3,"#,
            r#""idleSeconds":2.5,"imageHash":"ff00","trigger":"timer"},"monoTime":7,"#,
            r#""payloadRef":"2025-10-09/20251009_085320123_d1.mp4","sensitivity":"normal","source":"screen","#,
            r#""wallTime":"2025-10-09T08:53:20Z"}"#,
            "\n"
        )
    );
}

#[test]
fn a_skipped_capture_leaves_only_its_reason() {
    let content = SpoolEventContent::Skipped(SkipReason::ExcludedApp);
    let wall_time = "2025-10-09T08:53:20Z".parse().unwrap();
    let event = SpoolEvent { id: Uuid::nil(), wall_time, mono_time: 7, idle_seconds: Some(0.5), content };
    let line: serde_json::Value = serde_json::from_slice(&event.to_line()).unwrap();
    assert_eq!(line["metadata"], serde_json::json!({ "idleSeconds": 0.5, "skipReason": "excludedApp" }));
    assert_eq!(line["sensitivity"], "skipped");
    assert!(line.get("payloadRef").is_none());
}

#[test]
fn a_half_written_line_does_not_swallow_the_next_one() {
    let fixture = Fixture::new();
    let spool = fixture.open(SpoolSettings::default());
    fixture.capture(&spool, 1, &image(0, 16));
    let index = fixture.path(DAY).join(INDEX);
    let whole = fs::read_to_string(&index).unwrap();
    fs::write(&index, format!("{whole}{{\"id\":\"half")).unwrap();
    fixture.capture(&spool, 1, &image(1, 16));
    let lines = fixture.index();
    assert_eq!(lines.len(), 3);
    assert!(serde_json::from_str::<IndexEntry>(&lines[1]).is_err());
    assert!(serde_json::from_str::<IndexEntry>(&lines[2]).is_ok());
}

#[test]
fn references_cannot_point_outside_the_spool() {
    let frame: FrameRef = "2025-10-09/20251009_085320123_d1.mp4#12".parse().unwrap();
    assert_eq!((frame.segment.as_str(), frame.index), ("2025-10-09/20251009_085320123_d1.mp4", 12));
    let invalid = [
        "2025-10-09/a.mp4",
        "2025-10-09/a.mp4#x",
        "a.mp4#0",
        "../a.mp4#0",
        "2025-10-09/../../a.mp4#0",
        "2025-10-09/..#0",
        "2025-10-09/b/a.mp4#0",
        r"2025-10-09/..\a.mp4#0",
        "2025-10-09/C:a.mp4#0",
        "/etc/a.mp4#0",
        "2025-13-40/a.mp4#0",
        "2025-10-09/#0",
    ];
    for reference in invalid {
        assert!(reference.parse::<FrameRef>().is_err(), "{reference}");
    }
    let fixture = Fixture::new();
    let spool = fixture.open(SpoolSettings::default());
    let outside = FrameRef { segment: "../secret.mp4".into(), index: 0 };
    assert!(matches!(spool.frame(&outside), FrameAvailability::Expired));
}

// MARK: 清理

#[test]
fn whatever_is_older_than_the_limit_is_removed() {
    let fixture = Fixture::new();
    let limits = SpoolLimits { max_age: Duration::from_secs(3 * 3600), ..Default::default() };
    let spool = fixture.open(SpoolSettings { limits, max_segment_frames: 1, ..Default::default() });
    let now = fixture.clock.now();
    let frames: Vec<FrameRef> = (0..3).map(|shade| fixture.capture(&spool, 1, &image(shade, 16))).collect();
    spool.writer().finish_segments();
    set_modified(&fixture.path(&frames[0].segment), now - 4 * 3600 * SECOND);
    set_modified(&fixture.path(&frames[1].segment), now - 2 * 3600 * SECOND);
    let yesterday = fixture.path("2025-10-08");
    fs::create_dir(&yesterday).unwrap();
    fs::write(yesterday.join(INDEX), "{}\n").unwrap();
    // 不认识的目录不归缓冲管。
    fs::create_dir(fixture.path("notes")).unwrap();

    spool.writer().purge();
    assert!(!yesterday.exists());
    assert!(fixture.path("notes").exists());
    let left: Vec<_> = frames.iter().map(|frame| shade(spool.frame(frame))).collect();
    assert_eq!(left, [None, Some(1), Some(2)]);
}

#[test]
fn a_segment_still_being_written_survives_cleaning_up_yesterday() {
    let fixture = Fixture::new();
    fixture.clock.set_now("2025-10-09T23:59:59Z".parse().unwrap());
    let limits = SpoolLimits { max_age: 600 * SECOND, ..Default::default() };
    let spool = fixture.open(SpoolSettings { limits, ..Default::default() });
    let frame = fixture.capture(&spool, 1, &image(3, 16));
    fixture.clock.set_now("2025-10-10T00:10:01Z".parse().unwrap());
    spool.writer().purge();
    spool.writer().finish_segments();
    assert_eq!(shade(spool.frame(&frame)), Some(3));
}

#[test]
fn over_capacity_the_oldest_segments_go_first_and_the_index_stays() {
    let fixture = Fixture::new();
    let segment = 16 * 16 * 4 + 8;
    let limits = SpoolLimits { max_bytes: segment * 3 + 2_500, ..Default::default() };
    let spool = fixture.open(SpoolSettings { limits, max_segment_frames: 1, ..Default::default() });
    let frames: Vec<FrameRef> = (0..6).map(|shade| fixture.capture(&spool, 1, &image(shade, 16))).collect();
    spool.writer().finish_segments();
    assert!(spool.total_bytes() <= limits.max_bytes, "{}", spool.total_bytes());
    let left: Vec<_> = frames.iter().map(|frame| shade(spool.frame(frame))).collect();
    assert_eq!(left, [None, None, None, Some(3), Some(4), Some(5)]);
    assert_eq!(fixture.index().len(), 6);

    let bytes = spool.total_bytes();
    drop(spool);
    assert_eq!(fixture.open(SpoolSettings::default()).total_bytes(), bytes);
}

// MARK: 删除时间段

#[test]
fn erasing_removes_the_records_in_range_and_every_segment_they_touch() {
    let fixture = Fixture::new();
    let spool = fixture.open(SpoolSettings { max_segment_frames: 2, ..Default::default() });
    // 一秒一帧，两帧一段；第四段还在写。
    let start = fixture.clock.now();
    let frames: Vec<FrameRef> = (0..7).map(|shade| fixture.capture(&spool, 1, &image(shade, 16))).collect();
    let removed = spool.writer().erase(start + 3 * SECOND, start + 3 * SECOND).unwrap();
    assert_eq!(removed, 1);
    let left: Vec<_> = frames.iter().map(|frame| shade(spool.frame(frame))).collect();
    assert_eq!(left, [Some(0), Some(1), None, None, Some(4), Some(5), Some(6)]);
    // 同一段里另一帧的记录留着，它的画面已经没有了。
    assert_eq!(fixture.index().len(), 6);

    // 正在写的分段先收尾再删。
    let last = fixture.capture(&spool, 1, &image(7, 16));
    assert_eq!(spool.writer().erase(start + 6 * SECOND, Timestamp::MAX).unwrap(), 2);
    assert_eq!(shade(spool.frame(&last)), None);
    assert_eq!(fixture.index().len(), 5);
    assert_eq!(spool.writer().erase(Timestamp::MIN, Timestamp::MAX).unwrap(), 2);
    assert_eq!(fixture.files(), [INDEX]);
    assert_eq!(spool.total_bytes(), 0);
}

/// 记录的时刻只到整秒：08:53:20.9 的一帧记成 08:53:20，从 20.5 秒删起时不能漏掉它。
#[test]
fn erasing_counts_the_whole_second_of_a_record() {
    let fixture = Fixture::new();
    fixture.clock.set_now("2025-10-09T08:53:20.900Z".parse().unwrap());
    let spool = fixture.open(SpoolSettings::default());
    fixture.capture(&spool, 1, &image(0, 16));
    let from = "2025-10-09T08:53:20.500Z".parse().unwrap();
    assert_eq!(spool.writer().erase(from, Timestamp::MAX).unwrap(), 1);
}

#[test]
fn segments_unknown_to_the_index_are_erased_by_the_time_they_were_written() {
    let fixture = Fixture::new();
    let spool = fixture.open(SpoolSettings::default());
    let day = fixture.path(DAY);
    fs::create_dir(&day).unwrap();
    // 最后写入在 10:00：里面的画面在 9:50 到 10:00 之间。
    let written: Timestamp = "2025-10-09T10:00:00Z".parse().unwrap();
    for name in ["20251009_095000000_d1.mp4", "20251009_095000001_d1.mp4.broken"] {
        fs::write(day.join(name), "frames").unwrap();
        set_modified(&day.join(name), written);
    }
    fs::write(day.join(INDEX), "{\"id\":\"half\n").unwrap();
    let erase = |from: &str, to: &str| {
        let at = |time: &str| format!("2025-10-09T{time}Z").parse::<Timestamp>().unwrap();
        spool.writer().erase(at(from), at(to)).unwrap()
    };
    assert_eq!(erase("08:00:00", "09:49:59"), 0);
    assert_eq!(erase("10:00:01", "12:00:00"), 0);
    assert_eq!(erase("09:55:00", "09:56:00"), 2);
    // 读不出时刻的半行也不留。
    assert!(fixture.index().is_empty());
}
