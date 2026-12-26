//! 本进程的资源占用：看长时间运行有没有增长。

use std::mem::{MaybeUninit, size_of};
use std::time::Duration;

#[derive(Clone, Copy, Debug)]
pub struct Usage {
    /// 用户态与内核态之和。
    pub cpu: Duration,
    /// 物理内存占用（字节），与活动监视器的"内存"是同一个数。
    pub footprint: u64,
    pub threads: u32,
    pub mach_ports: u32,
    pub files: u32,
}

pub fn usage() -> Usage {
    Usage { cpu: cpu(), footprint: footprint(), threads: threads(), mach_ports: mach_ports(), files: files() }
}

pub fn cpu() -> Duration {
    // SAFETY: `usage` 可写；成功时已经填满。
    let usage = unsafe {
        let mut usage = MaybeUninit::<libc::rusage>::zeroed();
        assert_eq!(libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()), 0);
        usage.assume_init()
    };
    let part = |time: libc::timeval| Duration::new(time.tv_sec as u64, time.tv_usec as u32 * 1000);
    part(usage.ru_utime) + part(usage.ru_stime)
}

fn footprint() -> u64 {
    // SAFETY: 缓冲的大小与版本号相符；成功时已经填满。
    unsafe {
        let mut info = MaybeUninit::<libc::rusage_info_v4>::zeroed();
        assert_eq!(libc::proc_pid_rusage(libc::getpid(), libc::RUSAGE_INFO_V4, info.as_mut_ptr().cast()), 0);
        info.assume_init().ri_phys_footprint
    }
}

fn threads() -> u32 {
    let size = size_of::<libc::proc_taskinfo>() as i32;
    // SAFETY: 缓冲的大小如实给出；返回值等于它时已经填满。
    unsafe {
        let mut info = MaybeUninit::<libc::proc_taskinfo>::zeroed();
        assert_eq!(libc::proc_pidinfo(libc::getpid(), libc::PROC_PIDTASKINFO, 0, info.as_mut_ptr().cast(), size), size);
        info.assume_init().pti_threadnum as u32
    }
}

fn files() -> u32 {
    const SIZE: usize = size_of::<libc::proc_fdinfo>();
    let mut buffer = vec![0u8; SIZE * 4096];
    // SAFETY: 缓冲的大小如实给出，返回实际写入的字节数。
    let written = unsafe {
        libc::proc_pidinfo(libc::getpid(), libc::PROC_PIDLISTFDS, 0, buffer.as_mut_ptr().cast(), buffer.len() as i32)
    };
    (written as usize / SIZE) as u32
}

fn mach_ports() -> u32 {
    unsafe extern "C" {
        static mach_task_self_: libc::mach_port_t;
        fn mach_port_names(
            task: libc::mach_port_t,
            names: *mut *mut u32,
            names_count: *mut u32,
            types: *mut *mut u32,
            types_count: *mut u32,
        ) -> libc::kern_return_t;
    }
    let (mut names, mut names_count) = (std::ptr::null_mut(), 0);
    let (mut types, mut types_count) = (std::ptr::null_mut(), 0);
    // SAFETY: 四个输出都可写；系统在本任务里分配的两段内存由这里释放。
    unsafe {
        let task = mach_task_self_;
        assert_eq!(mach_port_names(task, &mut names, &mut names_count, &mut types, &mut types_count), 0);
        for (list, count) in [(names, names_count), (types, types_count)] {
            libc::vm_deallocate(task, list as libc::vm_address_t, count as usize * size_of::<u32>());
        }
    }
    names_count
}
