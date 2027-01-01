//! 大块内存的分配。

use std::alloc::{GlobalAlloc, Layout, System};
use std::ptr;

/// 从这个大小起直接向系统要。
const LARGE: usize = 1 << 20;

/// 匿名映射至少按这么多字节对齐（Intel 的页大小，Apple Silicon 的是它的 4 倍）。
const PAGE: usize = 4096;

/// 在 `footprint`、`vmmap` 里单独列成一类（`VM_MEMORY_APPLICATION_SPECIFIC_1`）。
const TAG: i32 = 240 << 24;

/// 大块内存直接向系统要，用完立刻还；其余的照常交给系统的 malloc。主程序把它设为全局分配器。
///
/// 系统的 malloc 会把释放掉的大块留着备用，仍算作这个进程占用的内存。解码、裁剪、缩小出来的画面每张几十 MB，
/// 大小又各不相同，留下的很少能再用上，采集时平均多占约 35 MB。代价是新的一块要重新清零，每 100 MB 约 5 毫秒。
#[derive(Clone, Copy, Debug, Default)]
pub struct LargeBlocks;

/// 只看大小与对齐，所以释放时走的一定是分配时的那条路。
const fn is_large(layout: &Layout) -> bool {
    layout.size() >= LARGE && layout.align() <= PAGE
}

// SAFETY: 小块原样交给系统的分配器。大块各是一段独立的匿名映射：长度不小于要求的大小，起点按页对齐，
// 到用同样的 `layout` 释放为止一直有效。没有会 panic 的地方。
unsafe impl GlobalAlloc for LargeBlocks {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if !is_large(&layout) {
            // SAFETY: 调用方的保证原样转交。
            return unsafe { System.alloc(layout) };
        }
        let (access, kind) = (libc::PROT_READ | libc::PROT_WRITE, libc::MAP_ANON | libc::MAP_PRIVATE);
        // SAFETY: 由系统挑选地址的新映射，不影响已有的内存。
        let block = unsafe { libc::mmap(ptr::null_mut(), layout.size(), access, kind, TAG, 0) };
        if block == libc::MAP_FAILED { ptr::null_mut() } else { block.cast() }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        if is_large(&layout) {
            // SAFETY: 同上。新的映射本来就全是零。
            unsafe { self.alloc(layout) }
        } else {
            // SAFETY: 调用方的保证原样转交。
            unsafe { System.alloc_zeroed(layout) }
        }
    }

    unsafe fn dealloc(&self, block: *mut u8, layout: Layout) {
        if is_large(&layout) {
            // SAFETY: `block` 是 `alloc` 用同一个 `layout` 映射的，调用方不再使用它。
            unsafe { libc::munmap(block.cast(), layout.size()) };
        } else {
            // SAFETY: 调用方的保证原样转交。
            unsafe { System.dealloc(block, layout) };
        }
    }

    unsafe fn realloc(&self, block: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        // SAFETY: 对齐来自一个有效的 `layout`，调用方保证新的大小没有溢出。
        let new = unsafe { Layout::from_size_align_unchecked(new_size, layout.align()) };
        if !is_large(&layout) && !is_large(&new) {
            // SAFETY: 调用方的保证原样转交。
            return unsafe { System.realloc(block, layout, new_size) };
        }
        // SAFETY: `new_size` 不为零（调用方的保证）。
        let moved = unsafe { self.alloc(new) };
        if !moved.is_null() {
            // SAFETY: 两块不重叠，各自至少有这么长；旧的一块由 `layout` 分配，之后不再使用。
            unsafe {
                ptr::copy_nonoverlapping(block, moved, layout.size().min(new_size));
                self.dealloc(block, layout);
            }
        }
        moved
    }
}
