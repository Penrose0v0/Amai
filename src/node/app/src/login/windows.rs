//! 登记在当前用户的 `Run` 键里，登录之后由资源管理器启动。

use amai_contract::node::OpenAtLogin;
use amai_node_core::instance::Instance;
use amai_node_core::node::shell::ShellError;
use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, WIN32_ERROR};
use windows::Win32::System::Registry::{
    HKEY_CURRENT_USER, REG_ROUTINE_FLAGS, REG_SZ, RRF_RT_REG_BINARY, RRF_RT_REG_SZ, RegDeleteKeyValueW, RegGetValueW,
    RegSetKeyValueW,
};
use windows::core::HSTRING;

const RUN: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
/// 用户在任务管理器或系统设置里关掉时，系统记在这里，`Run` 里的登记原样留着。
const APPROVED: &str = r"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";

pub(crate) struct LoginItem {
    name: HSTRING,
    run: HSTRING,
    approved: HSTRING,
}

impl LoginItem {
    pub fn new(instance: &Instance) -> Self {
        Self { name: instance.display_name().into(), run: RUN.into(), approved: APPROVED.into() }
    }

    pub fn status(&self) -> OpenAtLogin {
        // 登记的是另一份副本（换过安装位置）时，下次登录打开的不是这一个。
        let is_registered = command().is_some_and(|command| {
            read_text(&self.run, &self.name).is_some_and(|registered| registered.eq_ignore_ascii_case(&command))
        });
        if !is_registered {
            return OpenAtLogin::Off;
        }
        // 第一个字节是奇数表示用户关掉了。那是用户在系统里做的决定，这里不改，请用户到那里打开。
        let is_disabled = read(&self.approved, &self.name, RRF_RT_REG_BINARY)
            .is_some_and(|state| state.first().is_some_and(|flags| flags & 1 == 1));
        if is_disabled { OpenAtLogin::RequiresApproval } else { OpenAtLogin::On }
    }

    pub fn set(&self, enabled: bool) -> Result<OpenAtLogin, ShellError> {
        let result = if enabled {
            let command = command().ok_or_else(|| ShellError("the location of this program is unknown".into()))?;
            write_text(&self.run, &self.name, &command)
        } else {
            // SAFETY: 字符串在调用期间有效。
            unsafe { RegDeleteKeyValueW(HKEY_CURRENT_USER, &self.run, &self.name) }
        };
        if result.is_ok() || (!enabled && result == ERROR_FILE_NOT_FOUND) {
            Ok(self.status())
        } else {
            Err(ShellError(result.to_hresult().message()))
        }
    }
}

/// 设置里的"应用 > 启动"。
pub(crate) fn open_settings() -> Result<(), ShellError> {
    crate::external::open_url("ms-settings:startupapps")
}

/// 登录时执行的命令。路径里可能有空格，要加引号。
fn command() -> Option<String> {
    Some(format!("\"{}\" {}", std::env::current_exe().ok()?.to_str()?, crate::app::IN_BACKGROUND))
}

fn read_text(key: &HSTRING, name: &HSTRING) -> Option<String> {
    let bytes = read(key, name, RRF_RT_REG_SZ)?;
    let units: Vec<u16> = bytes.as_chunks().0.iter().map(|unit| u16::from_le_bytes(*unit)).collect();
    String::from_utf16(units.strip_suffix(&[0]).unwrap_or(&units)).ok()
}

fn read(key: &HSTRING, name: &HSTRING, kind: REG_ROUTINE_FLAGS) -> Option<Vec<u8>> {
    let mut length = 0u32;
    // SAFETY: 先问长度，再按这个长度读；`length` 与缓冲区都可写。
    unsafe {
        RegGetValueW(HKEY_CURRENT_USER, key, name, kind, None, None, Some(&mut length)).ok().ok()?;
        let mut bytes = vec![0u8; length as usize];
        let into = Some(bytes.as_mut_ptr().cast());
        RegGetValueW(HKEY_CURRENT_USER, key, name, kind, None, into, Some(&mut length)).ok().ok()?;
        bytes.truncate(length as usize);
        Some(bytes)
    }
}

fn write_text(key: &HSTRING, name: &HSTRING, text: &str) -> WIN32_ERROR {
    let units: Vec<u16> = text.encode_utf16().chain([0]).collect();
    let size = size_of_val(units.as_slice()) as u32;
    // SAFETY: 数据在调用期间有效，大小与它一致。
    unsafe { RegSetKeyValueW(HKEY_CURRENT_USER, key, name, REG_SZ.0, Some(units.as_ptr().cast()), size) }
}

#[cfg(test)]
mod tests {
    use windows::Win32::System::Registry::{REG_BINARY, RegDeleteTreeW};

    use super::*;

    /// 只碰测试自己的键，用完删掉。
    struct Scratch(HSTRING);

    impl Drop for Scratch {
        fn drop(&mut self) {
            // SAFETY: 删掉的是下面建立的键。
            let _ = unsafe { RegDeleteTreeW(HKEY_CURRENT_USER, &self.0) };
        }
    }

    #[test]
    fn the_registration_is_what_the_system_keeps() {
        let root = format!(r"Software\Amai Node Test {}", std::process::id());
        let _scratch = Scratch(root.as_str().into());
        let item = LoginItem {
            name: "Amai Test".into(),
            run: format!(r"{root}\Run").into(),
            approved: format!(r"{root}\Approved").into(),
        };
        assert_eq!(item.status(), OpenAtLogin::Off);
        assert_eq!(item.set(false).unwrap(), OpenAtLogin::Off);
        assert_eq!(item.set(true).unwrap(), OpenAtLogin::On);
        let registered = read_text(&item.run, &item.name).unwrap();
        assert!(registered.starts_with('"') && registered.ends_with("\" --background"), "{registered}");

        // 在任务管理器里关掉，再打开。
        let decide = |state: [u8; 12]| {
            let written = unsafe {
                RegSetKeyValueW(
                    HKEY_CURRENT_USER,
                    &item.approved,
                    &item.name,
                    REG_BINARY.0,
                    Some(state.as_ptr().cast()),
                    12,
                )
            };
            assert!(written.is_ok());
        };
        decide([3, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]);
        assert_eq!(item.status(), OpenAtLogin::RequiresApproval);
        assert_eq!(item.set(true).unwrap(), OpenAtLogin::RequiresApproval);
        decide([2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(item.status(), OpenAtLogin::On);

        // 登记的是别处的副本。
        assert!(write_text(&item.run, &item.name, "\"C:\\elsewhere\\amai.exe\" --background").is_ok());
        assert_eq!(item.status(), OpenAtLogin::Off);
        assert_eq!(item.set(true).unwrap(), OpenAtLogin::On);
        assert_eq!(item.set(false).unwrap(), OpenAtLogin::Off);
        assert_eq!(read_text(&item.run, &item.name), None);
    }
}
