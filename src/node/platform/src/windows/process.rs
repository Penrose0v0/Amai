//! 别的进程的基本信息。

use std::path::PathBuf;
use std::sync::OnceLock;

use windows::Win32::Foundation::{CloseHandle, HANDLE};
use windows::Win32::Security::{
    GetSidSubAuthority, GetSidSubAuthorityCount, GetTokenInformation, TOKEN_MANDATORY_LABEL, TOKEN_QUERY,
    TokenIntegrityLevel,
};
use windows::Win32::System::Threading::OpenProcessToken;

use super::windows::Process;

/// 可执行文件的路径。打不开进程（别的用户的、受保护的）时没有。
pub(super) fn executable(pid: u32) -> Option<PathBuf> {
    Some(PathBuf::from(Process::open(pid)?.executable()?.to_os_string()))
}

/// 进程的权限比本进程高（以管理员身份运行的、系统的）。系统不让我们读它的界面，也不让我们向它发消息；
/// 控件树接口这时不报错，只给出一个空壳。判断不了的也算。
pub(super) fn is_more_privileged(pid: u32) -> bool {
    static OWN: OnceLock<Option<u32>> = OnceLock::new();
    let own = *OWN.get_or_init(|| integrity_level(std::process::id()));
    match (integrity_level(pid), own) {
        (Some(level), Some(own)) => level > own,
        _ => true,
    }
}

struct Token(HANDLE);

impl Drop for Token {
    fn drop(&mut self) {
        // SAFETY: 句柄由 `OpenProcessToken` 得到，只关一次。
        let _ = unsafe { CloseHandle(self.0) };
    }
}

/// 完整性级别，数值越大权限越高。权限更高的进程连这一项也不让查。
fn integrity_level(pid: u32) -> Option<u32> {
    let process = Process::open(pid)?;
    let mut token = HANDLE::default();
    // SAFETY: 进程句柄有查询权限，输出指针有效；得到的句柄由 `Token` 关闭。
    unsafe { OpenProcessToken(process.handle(), TOKEN_QUERY, &mut token) }.ok()?;
    let token = Token(token);
    // 标签后面跟着变长的 SID；按 8 字节对齐分配。
    let mut buffer = [0u64; 16];
    let mut length = 0;
    // SAFETY: 缓冲区的大小照实给出；成功时开头是 `TOKEN_MANDATORY_LABEL`，里面的 SID 也在缓冲区内。
    unsafe {
        GetTokenInformation(
            token.0,
            TokenIntegrityLevel,
            Some(buffer.as_mut_ptr().cast()),
            size_of_val(&buffer) as u32,
            &mut length,
        )
        .ok()?;
        let sid = (*buffer.as_ptr().cast::<TOKEN_MANDATORY_LABEL>()).Label.Sid;
        let count = *GetSidSubAuthorityCount(sid);
        Some(*GetSidSubAuthority(sid, u32::from(count).checked_sub(1)?))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn this_process_is_not_more_privileged_than_itself() {
        assert!(!is_more_privileged(std::process::id()));
        // 系统进程（编号 4）打不开。
        assert!(is_more_privileged(4));
        assert!(is_more_privileged(0));
    }

    #[test]
    fn the_executable_of_this_process_is_known() {
        assert_eq!(executable(std::process::id()), std::env::current_exe().ok());
        assert_eq!(executable(0), None);
    }
}
