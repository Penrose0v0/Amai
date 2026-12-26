//! 画面分段的写入、读取与恢复，用合成画面。不需要任何权限。

#![cfg(target_os = "macos")]

mod mac_screen_support;

use std::path::{Path, PathBuf};
use std::time::Duration;

use amai_node_core::image::PixelImage;
use amai_node_core::platform::{FrameCodec, SegmentSettings, SegmentWriter};
use amai_node_platform::macos::HevcFrameCodec;
use mac_screen_support::{images, page};

/// 与核心使用的参数一致。
const SETTINGS: SegmentSettings =
    SegmentSettings { quality: 0.55, key_frame_interval: 30, fallback_bit_rate: 2_000_000 };
/// 分片很短，几帧就能看到分片写入与恢复。
const SHORT: SegmentSettings = SegmentSettings { key_frame_interval: 2, ..SETTINGS };

struct Files(tempfile::TempDir);

impl Files {
    fn new() -> Self {
        Self(tempfile::tempdir().expect("temporary directory"))
    }

    fn path(&self, name: &str) -> PathBuf {
        self.0.path().join(name)
    }
}

/// 一眼认得出第几帧的画面：整幅的底色随帧号变化，左上角一块固定的红色。
fn numbered(index: u32, width: u32, height: u32) -> PixelImage {
    let mut image = PixelImage::filled(width, height, shade(index));
    let stride = image.stride();
    let pixels = image.make_mut();
    for y in 0..height as usize / 4 {
        for pixel in pixels[y * stride..][..width as usize / 4 * 4].as_chunks_mut::<4>().0 {
            *pixel = [40, 40, 220, 255];
        }
    }
    image
}

/// B、G、R。
fn shade(index: u32) -> [u8; 3] {
    [(30 + index * 53 % 200) as u8, (30 + index * 31 % 200) as u8, (30 + index * 17 % 200) as u8]
}

fn assert_is_frame(image: &PixelImage, index: u32) {
    let [b, g, r] = shade(index);
    let (x, y) = (f64::from(image.width()) * 0.75, f64::from(image.height()) * 0.75);
    let found = images::pixel(image, x, y);
    assert!(images::is_close(found, [r, g, b], 4), "frame {index}: expected {:?}, found {found:?}", [r, g, b]);
    let corner = images::pixel(image, 2.0, 2.0);
    assert!(images::is_close(corner, [220, 40, 40], 8), "frame {index}: corner {corner:?}");
}

fn start(path: &Path, first: &PixelImage, settings: &SegmentSettings) -> Box<dyn SegmentWriter> {
    HevcFrameCodec.create(path, first.width(), first.height(), settings).expect("create segment")
}

fn write(path: &Path, frames: u32, settings: &SegmentSettings) {
    let mut writer = start(path, &numbered(0, 256, 256), settings);
    for index in 0..frames {
        writer.append(&numbered(index, 256, 256)).expect("append");
    }
    writer.finish().expect("finish");
}

#[test]
fn every_frame_comes_back_by_its_index() {
    let files = Files::new();
    let path = files.path("segment.mp4");
    assert_eq!(HevcFrameCodec.extension(), "mp4");
    // 跨过两个关键帧间隔。
    write(&path, 70, &SETTINGS);
    for index in [0, 1, 29, 30, 31, 45, 60, 69] {
        let image = HevcFrameCodec.read(&path, index).expect("read");
        assert_eq!((image.width(), image.height()), (256, 256));
        assert_is_frame(&image, index);
    }
    // 不存在的帧要报错，不能给出相邻的一帧。
    for index in [70, 71, 1000, u32::MAX] {
        assert!(HevcFrameCodec.read(&path, index).is_err(), "frame {index}");
    }
    assert_eq!(HevcFrameCodec.recover(&path).expect("complete segment"), 70);
}

/// 换成这个实现之后，原始缓冲里还有 Swift Node 写下的分段，要在到期清理之前接着能读。
#[test]
fn segments_written_by_the_swift_node_are_readable() {
    // 由 `FrameStore` 写成：1280×720，左半边的颜色逐帧不同，右半边是浅灰。
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/mac_screen_fixtures/swift-segment.mp4");
    let left = [[220, 40, 40], [30, 160, 70], [50, 90, 200], [235, 180, 40], [120, 60, 170]];
    for (index, color) in left.into_iter().enumerate() {
        let image = HevcFrameCodec.read(&path, index as u32).expect("read");
        assert_eq!((image.width(), image.height()), (1280, 720));
        for (x, expected) in [(20.0, color), (600.0, color), (680.0, [240; 3]), (1260.0, [240; 3])] {
            let found = images::pixel(&image, x, 360.0);
            assert!(images::is_close(found, expected, 5), "frame {index}: expected {expected:?}, found {found:?}");
        }
    }
    assert!(HevcFrameCodec.read(&path, 5).is_err());
    assert_eq!(HevcFrameCodec.recover(&path).expect("complete segment"), 5);
}

#[test]
fn small_text_survives() {
    let files = Files::new();
    let path = files.path("segment.mp4");
    let frames: Vec<PixelImage> = (0..3).map(|index| page::render(index, 2.0)).collect();
    let mut writer = start(&path, &frames[0], &SETTINGS);
    for frame in &frames {
        writer.append(frame).expect("append");
    }
    writer.finish().expect("finish");
    for (index, frame) in frames.iter().enumerate() {
        let decoded = HevcFrameCodec.read(&path, index as u32).expect("read");
        let difference = images::mean_difference(frame, &decoded);
        assert!(difference.iter().all(|channel| *channel < 4.0), "{difference:?}");
        for ([x, y, width, height], color) in page::BLOCKS {
            let found = images::pixel(&decoded, (x + width / 2.0) * 2.0, (y + height / 2.0) * 2.0);
            assert!(images::is_close(found, color, 4), "expected {color:?}, found {found:?}");
        }
    }
}

#[test]
fn the_unused_alpha_byte_and_row_padding_do_not_matter() {
    let files = Files::new();
    let path = files.path("segment.mp4");
    let plain = numbered(3, 256, 256);
    let mut padded = Vec::new();
    for y in 0..256 {
        for [b, g, r, _] in plain.row(y).as_chunks::<4>().0 {
            padded.extend_from_slice(&[*b, *g, *r, 0]);
        }
        padded.extend_from_slice(&[0xA5; 52]);
    }
    let padded = PixelImage::from_bgra(256, 256, 256 * 4 + 52, padded).expect("padded");
    let mut writer = start(&path, &plain, &SETTINGS);
    writer.append(&padded).expect("append");
    writer.finish().expect("finish");
    assert_is_frame(&HevcFrameCodec.read(&path, 0).expect("read"), 3);
}

/// 进程被杀时留下的文件：没有收尾，也可能停在任何一个字节上。
#[test]
fn an_interrupted_segment_keeps_its_complete_fragments() {
    let files = Files::new();
    let part = files.path("segment.mp4.part");
    let mut writer = start(&part, &numbered(0, 256, 256), &SHORT);
    for index in 0..9 {
        writer.append(&numbered(index, 256, 256)).expect("append");
    }
    std::thread::sleep(Duration::from_millis(500));
    let bytes = std::fs::read(&part).expect("partial file");

    let recovered = files.path("copy.mp4.part");
    std::fs::write(&recovered, &bytes).expect("copy");
    let frames = HevcFrameCodec.recover(&recovered).expect("recoverable");
    println!("{frames} of 9 frames survive, {} bytes", bytes.len());
    // 最多丢掉最后一个分片，与还没写下的一帧。
    assert!((6..=9).contains(&frames), "{frames}");
    // 恢复之后照常按序号读，核心改名之后也一样。
    let renamed = files.path("copy.mp4");
    std::fs::rename(&recovered, &renamed).expect("rename");
    for index in 0..frames {
        assert_is_frame(&HevcFrameCodec.read(&renamed, index).expect("read"), index);
    }
    assert!(HevcFrameCodec.read(&renamed, frames).is_err());

    // 在任意位置截断：要么报错，要么恢复出来的每一帧都读得出、是对的那一帧。
    let mut best = 0;
    for step in 1..=24 {
        let truncated = files.path("truncated.mp4.part");
        std::fs::write(&truncated, &bytes[..bytes.len() * step / 24]).expect("truncate");
        if let Ok(frames) = HevcFrameCodec.recover(&truncated) {
            assert!(frames >= best, "a longer file never has fewer frames");
            best = frames;
            for index in 0..frames {
                assert_is_frame(&HevcFrameCodec.read(&truncated, index).expect("read"), index);
            }
        }
    }
    assert_eq!(best, frames);

    // 原来的分段还能接着写完。
    writer.append(&numbered(9, 256, 256)).expect("append");
    writer.finish().expect("finish");
    assert_eq!(HevcFrameCodec.recover(&part).expect("finished"), 10);
}

#[test]
fn unreadable_files_are_errors() {
    let files = Files::new();
    let garbage = files.path("garbage.mp4.part");
    std::fs::write(&garbage, b"garbage").expect("write");
    let empty = files.path("empty.mp4");
    std::fs::write(&empty, b"").expect("write");
    for path in [garbage, empty, files.path("missing.mp4")] {
        for error in [HevcFrameCodec.read(&path, 0).err(), HevcFrameCodec.recover(&path).err()] {
            let error = error.expect("must not be readable").to_string();
            // 错误里没有路径。
            assert!(!error.contains("garbage") && !error.contains("missing") && !error.contains('/'), "{error}");
        }
    }
}

#[test]
fn a_dropped_writer_leaves_what_was_written() {
    let files = Files::new();
    let path = files.path("segment.mp4.part");
    let mut writer = start(&path, &numbered(0, 256, 256), &SHORT);
    for index in 0..9 {
        writer.append(&numbered(index, 256, 256)).expect("append");
    }
    std::thread::sleep(Duration::from_millis(500));
    drop(writer);
    let frames = HevcFrameCodec.recover(&path).expect("recoverable");
    println!("{frames} of 9 frames survive a dropped writer");
    assert!(frames >= 6);
}

#[test]
fn misuse_is_reported_not_fatal() {
    let files = Files::new();
    let frame = numbered(0, 256, 256);

    // 不覆盖已有的文件。
    let existing = files.path("existing.mp4");
    std::fs::write(&existing, b"keep").expect("write");
    assert!(HevcFrameCodec.create(&existing, 256, 256, &SETTINGS).is_err());
    assert_eq!(std::fs::read(&existing).expect("kept"), b"keep");
    // 目录不存在。
    assert!(HevcFrameCodec.create(&files.path("missing/segment.mp4"), 256, 256, &SETTINGS).is_err());

    // 尺寸不同的帧被拒绝，分段照常可用。
    let path = files.path("size.mp4");
    let mut writer = start(&path, &frame, &SETTINGS);
    assert!(writer.append(&numbered(0, 128, 128)).is_err());
    writer.append(&frame).expect("append");
    writer.finish().expect("finish");
    assert_eq!(HevcFrameCodec.recover(&path).expect("readable"), 1);

    // 一帧都没有就收尾：不能当成一个完整的分段。
    let writer = start(&files.path("empty.mp4"), &frame, &SETTINGS);
    assert!(writer.finish().is_err());
}

/// 截图的宽高总是偶数，但不能因为一个没想到的尺寸中止进程。
#[test]
fn unusual_sizes_do_not_crash() {
    let files = Files::new();
    for (width, height) in [(2, 2), (16, 16), (64, 2), (130, 66), (255, 255), (3840, 2160), (8192, 4320), (20_000, 20)]
    {
        let path = files.path(&format!("{width}x{height}.mp4"));
        let image = numbered(1, width, height);
        let result = HevcFrameCodec.create(&path, width, height, &SETTINGS).and_then(|mut writer| {
            writer.append(&image)?;
            writer.finish()?;
            HevcFrameCodec.read(&path, 0)
        });
        match result {
            Ok(read) => println!("{width}x{height}: {}x{}", read.width(), read.height()),
            Err(error) => println!("{width}x{height}: {error}"),
        }
    }
}

/// 磁盘写满时写入器在后台失败：要报错，不能因为系统抛异常而中止进程。
#[test]
#[ignore = "mounts a small disk image"]
fn a_full_disk_is_reported_not_fatal() {
    let volume = SmallVolume::mount();
    let path = volume.mount_point.join("segment.mp4.part");
    let mut writer = start(&path, &noise(0), &SHORT);
    let mut failed_at = None;
    for index in 0..400 {
        if let Err(error) = writer.append(&noise(index)) {
            println!("append {index}: {error}");
            failed_at = Some(index);
            break;
        }
    }
    println!("failed at {failed_at:?}");
    // 失败之后再追加、再收尾，仍然只是报错。
    assert!(writer.append(&noise(0)).is_err());
    let error = writer.finish().expect_err("the disk is full");
    println!("finish: {error}");
    println!("recover: {:?}", HevcFrameCodec.recover(&path));
}

/// 压不动的画面，很快写满磁盘。
fn noise(seed: u32) -> PixelImage {
    let mut state = 0x9E37_79B9_7F4A_7C15u64 ^ u64::from(seed);
    let pixels = (0..512 * 512)
        .flat_map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state.to_le_bytes()[..4].to_vec()
        })
        .collect();
    PixelImage::from_bgra(512, 512, 512 * 4, pixels).expect("matching size")
}

struct SmallVolume {
    mount_point: PathBuf,
    _directory: tempfile::TempDir,
}

impl SmallVolume {
    fn mount() -> Self {
        let directory = tempfile::tempdir().expect("temporary directory");
        let (image, mount_point) = (directory.path().join("small.dmg"), directory.path().join("volume"));
        std::fs::create_dir(&mount_point).expect("mount point");
        let hdiutil = |arguments: &[&std::ffi::OsStr]| {
            let output = std::process::Command::new("hdiutil").args(arguments).output().expect("hdiutil");
            assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        };
        hdiutil(&[
            "create".as_ref(),
            "-size".as_ref(),
            "4m".as_ref(),
            "-fs".as_ref(),
            "HFS+".as_ref(),
            "-volname".as_ref(),
            "AmaiNodeTest".as_ref(),
            image.as_ref(),
        ]);
        hdiutil(&[
            "attach".as_ref(),
            "-nobrowse".as_ref(),
            "-mountpoint".as_ref(),
            mount_point.as_ref(),
            image.as_ref(),
        ]);
        Self { mount_point, _directory: directory }
    }
}

impl Drop for SmallVolume {
    fn drop(&mut self) {
        let _ = std::process::Command::new("hdiutil").args(["detach", "-force"]).arg(&self.mount_point).output();
    }
}
