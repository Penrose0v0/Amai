//! 进程的基本信息，以及它们属于谁。

use std::path::PathBuf;
use std::sync::OnceLock;

use windows::Win32::Foundation::{CloseHandle, E_ACCESSDENIED, HANDLE, HLOCAL, LocalFree};
use windows::Win32::Security::Authorization::{GetSecurityInfo, SE_KERNEL_OBJECT};
use windows::Win32::Security::{
    GetLengthSid, GetSidSubAuthority, GetSidSubAuthorityCount, GetTokenInformation, OWNER_SECURITY_INFORMATION,
    PSECURITY_DESCRIPTOR, PSID, TOKEN_INFORMATION_CLASS, TOKEN_MANDATORY_LABEL, TOKEN_QUERY, TOKEN_USER,
    TokenIntegrityLevel, TokenUser,
};
use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};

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

/// 完整性级别，数值越大权限越高。权限更高的进程连这一项也不让查。
fn integrity_level(pid: u32) -> Option<u32> {
    let process = Process::open(pid)?;
    let label = Token::of(process.handle()).ok()?.information(TokenIntegrityLevel).ok()?;
    // SAFETY: 开头是 `TOKEN_MANDATORY_LABEL`，里面的 SID 也在缓冲区内。
    unsafe {
        let sid = (*label.as_ptr().cast::<TOKEN_MANDATORY_LABEL>()).Label.Sid;
        let count = *GetSidSubAuthorityCount(sid);
        Some(*GetSidSubAuthority(sid, u32::from(count).checked_sub(1)?))
    }
}

/// 运行这个程序的用户（SID 的内容）。
pub(super) fn current_user() -> windows::core::Result<Vec<u8>> {
    // SAFETY: 得到的是代表本进程的常量，不需要关闭。
    let user = Token::of(unsafe { GetCurrentProcess() })?.information(TokenUser)?;
    // SAFETY: 开头是 `TOKEN_USER`，里面的 SID 也在缓冲区内。
    Ok(unsafe { sid_content((*user.as_ptr().cast::<TOKEN_USER>()).User.Sid) })
}

/// 管道一类的内核对象属于谁（SID 的内容）。
pub(super) fn owner(object: HANDLE) -> windows::core::Result<Vec<u8>> {
    let (mut owner, mut descriptor) = (PSID::default(), PSECURITY_DESCRIPTOR::default());
    // SAFETY: 输出指针有效；得到的描述符用完之后释放，`owner` 指向它里面。
    unsafe {
        GetSecurityInfo(
            object,
            SE_KERNEL_OBJECT,
            OWNER_SECURITY_INFORMATION,
            Some(&mut owner),
            None,
            None,
            None,
            Some(&mut descriptor),
        )
        .ok()?;
        let content = if owner.0.is_null() { Err(E_ACCESSDENIED.into()) } else { Ok(sid_content(owner)) };
        LocalFree(Some(HLOCAL(descriptor.0)));
        content
    }
}

/// # Safety
///
/// `sid` 要指向有效的 SID。
unsafe fn sid_content(sid: PSID) -> Vec<u8> {
    // SAFETY: 由调用方保证；长度是系统算出的整个 SID 的大小。
    unsafe { std::slice::from_raw_parts(sid.0.cast::<u8>(), GetLengthSid(sid) as usize) }.to_vec()
}

struct Token(HANDLE);

impl Token {
    fn of(process: HANDLE) -> windows::core::Result<Self> {
        let mut token = HANDLE::default();
        // SAFETY: 输出指针有效；得到的句柄由 `Token` 关闭。
        unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) }?;
        Ok(Self(token))
    }

    /// 一项带有 SID 的信息：开头是固定的部分，后面跟着变长的 SID，按 8 字节对齐。
    /// 开头的指针指向后面的 SID，所以内容放在堆上，交出去时不会挪动。
    fn information(&self, class: TOKEN_INFORMATION_CLASS) -> windows::core::Result<Box<[u64; 16]>> {
        let mut buffer = Box::new([0; 16]);
        let mut length = 0;
        // SAFETY: 缓冲区的大小照实给出。
        unsafe {
            let size = size_of_val(&*buffer) as u32;
            GetTokenInformation(self.0, class, Some(buffer.as_mut_ptr().cast()), size, &mut length)
        }?;
        Ok(buffer)
    }
}

impl Drop for Token {
    fn drop(&mut self) {
        // SAFETY: 句柄由 `OpenProcessToken` 得到，只关一次。
        let _ = unsafe { CloseHandle(self.0) };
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
