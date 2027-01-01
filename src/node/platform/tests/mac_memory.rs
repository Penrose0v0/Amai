//! 大块内存用完立刻还给系统。单独一个程序，因为分配器是整个程序共用的。
#![cfg(target_os = "macos")]

use std::mem::MaybeUninit;

use amai_node_platform::macos::LargeBlocks;

#[global_allocator]
static ALLOCATOR: LargeBlocks = LargeBlocks;

const MB: usize = 1 << 20;

/// 这个进程占用的内存，与活动监视器里的是同一个数。
fn footprint() -> usize {
    let mut usage = MaybeUninit::<libc::rusage_info_v4>::zeroed();
    // SAFETY: 缓冲的类型与要求的版本一致；全零是有效的初值。
    let usage = unsafe {
        let status = libc::proc_pid_rusage(libc::getpid(), libc::RUSAGE_INFO_V4, usage.as_mut_ptr().cast());
        assert_eq!(status, 0);
        usage.assume_init()
    };
    usage.ri_phys_footprint as usize
}

#[test]
fn a_released_picture_no_longer_counts() {
    let before = footprint();
    let picture = vec![7_u8; 64 * MB];
    assert!(picture.iter().all(|byte| *byte == 7));
    assert!(footprint() > before + 48 * MB);
    drop(picture);
    assert!(footprint() < before + 16 * MB);
}

#[test]
fn contents_survive_growing_and_shrinking() {
    let expected = |length: usize| (0..length).map(|index| (index % 251) as u8);
    let mut bytes = Vec::new();
    // 从小块一路长成大块，再缩回小块。
    bytes.extend(expected(3 * MB + 5).by_ref());
    assert!(bytes.iter().copied().eq(expected(3 * MB + 5)));
    bytes.truncate(2 * MB);
    bytes.shrink_to_fit();
    assert!(bytes.iter().copied().eq(expected(2 * MB)));
    bytes.truncate(1000);
    bytes.shrink_to_fit();
    assert!(bytes.iter().copied().eq(expected(1000)));
    assert!(vec![0_u8; 3 * MB].iter().all(|byte| *byte == 0));
}
