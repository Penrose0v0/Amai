//! 凭据管理器里的普通凭据。
//!
//! 以用户的登录密码加密，保存在这台设备上，不随账户漫游；用户在控制面板的"凭据管理器"里看得到，也删得掉。
//! 只防别的用户与拿走硬盘的人：同一用户的其他程序也读得到，Windows 的桌面应用之间没有这一层隔离，换成自己加密的
//! 文件也一样。经网络登录的会话（例如 SSH）里没有凭据管理器，读写都会失败。

use std::sync::{Mutex, PoisonError};

use amai_node_core::platform::{SecretStore, SecretStoreError};
use windows::Win32::Foundation::ERROR_NOT_FOUND;
use windows::Win32::Security::Credentials::{
    CRED_MAX_CREDENTIAL_BLOB_SIZE, CRED_PERSIST_LOCAL_MACHINE, CRED_TYPE_GENERIC, CREDENTIALW, CredDeleteW,
    CredEnumerateW, CredFree, CredReadW, CredWriteW,
};
use windows::core::{Error, GUID, HSTRING, PWSTR, Result as SystemResult};

/// 一条凭据最多放这么多字节。更长的值分成几段，各占一条，主条目只记着是哪几段。
const PART_SIZE: usize = CRED_MAX_CREDENTIAL_BLOB_SIZE as usize;

#[derive(Clone, Copy, Debug, Default)]
pub struct CredentialSecretStore;

impl SecretStore for CredentialSecretStore {
    fn get(&self, service: &str, account: &str) -> Result<Option<Vec<u8>>, SecretStoreError> {
        let name = Name::new(service, account);
        // 读各段的途中恰好换了新的值时，从头再读一次。
        for _ in 0..2 {
            let Some(item) = read(&name.main()).map_err(failure)? else { return Ok(None) };
            let Some(parts) = item.parts else { return Ok(Some(item.value)) };
            if let Some(value) = parts.read(&name).map_err(failure)? {
                return Ok(Some(value));
            }
        }
        Err(SecretStoreError("the stored value is incomplete".into()))
    }

    fn set(&self, service: &str, account: &str, value: &[u8]) -> Result<(), SecretStoreError> {
        let name = Name::new(service, account);
        let _writing = writing();
        let store = || {
            if value.len() <= PART_SIZE {
                write(&name.main(), account, value, None)?;
                return remove_parts(&name, None);
            }
            // 先写好各段，主条目最后才换过去：中途失败时原来的值还在，写了一半的下次清掉。
            let parts = Parts { id: format!("{:?}", GUID::new()?), count: value.len().div_ceil(PART_SIZE) };
            for (index, part) in value.chunks(PART_SIZE).enumerate() {
                write(&name.part(&parts.id, index), account, part, None)?;
            }
            write(&name.main(), account, &[], Some(&parts))?;
            remove_parts(&name, Some(&parts.id))
        };
        store().map_err(failure)
    }

    fn delete(&self, service: &str, account: &str) -> Result<(), SecretStoreError> {
        let name = Name::new(service, account);
        let _writing = writing();
        remove(&name.main()).and_then(|()| remove_parts(&name, None)).map_err(failure)
    }
}

/// 清理旧的分段时，不能把另一条线程刚写好、主条目还没有指过去的也清掉。
fn writing() -> std::sync::MutexGuard<'static, ()> {
    static WRITING: Mutex<()> = Mutex::new(());
    WRITING.lock().unwrap_or_else(PoisonError::into_inner)
}

/// 条目的名字，不分大小写。用作分隔的字符在两部分里都转义，不同的服务与账户不会得到同一个名字。
struct Name(String);

impl Name {
    fn new(service: &str, account: &str) -> Self {
        let escape = |text: &str| text.replace('%', "%25").replace(':', "%3A").replace('#', "%23");
        Self(format!("{}:{}", escape(service), escape(account)))
    }

    fn main(&self) -> HSTRING {
        HSTRING::from(&self.0)
    }

    fn part(&self, id: &str, index: usize) -> HSTRING {
        HSTRING::from(format!("{}#{id}#{index}", self.0))
    }
}

/// 一个长的值分成了哪几段。记在主条目的注释里。
#[derive(Debug, PartialEq)]
struct Parts {
    /// 每次保存用新的：不会把两次保存的内容拼到一起。
    id: String,
    count: usize,
}

impl Parts {
    fn from_comment(comment: &str) -> Option<Self> {
        let (count, id) = comment.strip_prefix("parts ")?.split_once(' ')?;
        Some(Self { id: id.to_owned(), count: count.parse().ok()? })
    }

    fn comment(&self) -> String {
        format!("parts {} {}", self.count, self.id)
    }

    /// 少了一段时没有。
    fn read(&self, name: &Name) -> SystemResult<Option<Vec<u8>>> {
        let mut value = Vec::new();
        for index in 0..self.count {
            let Some(part) = read(&name.part(&self.id, index))? else { return Ok(None) };
            value.extend(part.value);
        }
        Ok(Some(value))
    }
}

struct Item {
    value: Vec<u8>,
    parts: Option<Parts>,
}

fn read(name: &HSTRING) -> SystemResult<Option<Item>> {
    let mut found = std::ptr::null_mut();
    // SAFETY: 输出指针有效；成功时得到一条系统分配的凭据，各个指针都指向它里面，复制出来之后释放。
    unsafe {
        if let Err(error) = CredReadW(name, CRED_TYPE_GENERIC, None, &mut found) {
            return if is_missing(&error) { Ok(None) } else { Err(error) };
        }
        let CREDENTIALW { CredentialBlob: blob, CredentialBlobSize: size, Comment: comment, .. } = *found;
        // 空的值没有指针。
        let value = if size == 0 { Vec::new() } else { std::slice::from_raw_parts(blob, size as usize).to_vec() };
        let comment = if comment.is_null() { None } else { comment.to_string().ok() };
        CredFree(found.cast());
        Ok(Some(Item { value, parts: comment.as_deref().and_then(Parts::from_comment) }))
    }
}

fn write(name: &HSTRING, account: &str, value: &[u8], parts: Option<&Parts>) -> SystemResult<()> {
    let account = HSTRING::from(account);
    let comment = HSTRING::from(parts.map(Parts::comment).unwrap_or_default());
    let credential = CREDENTIALW {
        Type: CRED_TYPE_GENERIC,
        TargetName: PWSTR(name.as_ptr().cast_mut()),
        Comment: if comment.is_empty() { PWSTR::null() } else { PWSTR(comment.as_ptr().cast_mut()) },
        CredentialBlobSize: value.len() as u32,
        CredentialBlob: value.as_ptr().cast_mut(),
        Persist: CRED_PERSIST_LOCAL_MACHINE,
        UserName: PWSTR(account.as_ptr().cast_mut()),
        ..Default::default()
    };
    // SAFETY: 各个指针在调用期间有效，系统只读取它们。
    unsafe { CredWriteW(&credential, 0) }
}

/// 本来就没有也算成功。
fn remove(name: &HSTRING) -> SystemResult<()> {
    // SAFETY: 名字在调用期间有效。
    match unsafe { CredDeleteW(name, CRED_TYPE_GENERIC, None) } {
        Err(error) if !is_missing(&error) => Err(error),
        _ => Ok(()),
    }
}

/// 删掉这一项的各段，`keep` 那一次保存的除外。
fn remove_parts(name: &Name, keep: Option<&str>) -> SystemResult<()> {
    let (mut count, mut found) = (0, std::ptr::null_mut());
    let filter = HSTRING::from(format!("{}#*", name.0));
    // SAFETY: 输出指针有效；成功时得到 `count` 个指向凭据的指针，连同凭据都在一块系统分配的内存里，取完名字之后释放。
    let parts: Vec<HSTRING> = unsafe {
        if let Err(error) = CredEnumerateW(&filter, None, &mut count, &mut found) {
            return if is_missing(&error) { Ok(()) } else { Err(error) };
        }
        let credentials = std::slice::from_raw_parts(found, count as usize);
        let names = credentials.iter().map(|credential| HSTRING::from_wide((**credential).TargetName.as_wide()));
        let names = names.collect();
        CredFree(found.cast());
        names
    };
    let is_kept = |part: &HSTRING| {
        // 名字不分大小写，系统给回来的写法可能与写入时不同。
        let kept = |id| format!("{}#{id}#", name.0).to_lowercase();
        keep.is_some_and(|id| part.to_string_lossy().to_lowercase().starts_with(&kept(id)))
    };
    parts.iter().filter(|part| !is_kept(part)).try_for_each(remove)
}

fn is_missing(error: &Error) -> bool {
    error.code() == ERROR_NOT_FOUND.to_hresult()
}

/// 错误里只有系统的错误码：条目名说明了连着哪些 Hub，不写出来。
fn failure(error: Error) -> SecretStoreError {
    SecretStoreError(format!("credential manager error {:#010x}", error.code().0))
}

#[cfg(test)]
mod tests {
    use windows::Win32::Foundation::ERROR_NO_SUCH_LOGON_SESSION;

    use super::*;

    const SERVICE: &str = "com.amai.node-test.win-system";
    const STORE: CredentialSecretStore = CredentialSecretStore;

    /// 测试自己的一项，前后都清掉。这个会话里没有凭据管理器（SSH）时没有。
    struct Entry(&'static str);

    impl Entry {
        fn new(account: &'static str) -> Option<Self> {
            match STORE.delete(SERVICE, account) {
                Ok(()) => Some(Self(account)),
                Err(error) => {
                    let expected = failure(ERROR_NO_SUCH_LOGON_SESSION.into());
                    assert_eq!(error, expected);
                    assert_eq!(STORE.get(SERVICE, account), Err(expected.clone()));
                    assert_eq!(STORE.set(SERVICE, account, b"value"), Err(expected));
                    println!("skipped: this session has no credential manager");
                    None
                }
            }
        }

        fn get(&self) -> Option<Vec<u8>> {
            STORE.get(SERVICE, self.0).unwrap()
        }

        fn set(&self, value: &[u8]) {
            STORE.set(SERVICE, self.0, value).unwrap();
        }

        fn parts(&self) -> usize {
            let (mut count, mut found) = (0, std::ptr::null_mut());
            let filter = HSTRING::from(format!("{}#*", Name::new(SERVICE, self.0).0));
            // SAFETY: 只要个数，得到的内存随即释放。
            unsafe {
                if CredEnumerateW(&filter, None, &mut count, &mut found).is_ok() {
                    CredFree(found.cast());
                }
            }
            count as usize
        }
    }

    impl Drop for Entry {
        fn drop(&mut self) {
            let _ = STORE.delete(SERVICE, self.0);
        }
    }

    #[test]
    fn a_value_is_kept_replaced_and_deleted() {
        let Some(entry) = Entry::new("synthetic") else { return };
        assert_eq!(entry.get(), None);
        for value in [&b"first \x00\xff value"[..], b"second", b""] {
            entry.set(value);
            assert_eq!(entry.get().as_deref(), Some(value));
        }
        STORE.delete(SERVICE, entry.0).unwrap();
        assert_eq!(entry.get(), None);
        STORE.delete(SERVICE, entry.0).unwrap();
    }

    #[test]
    fn long_values_are_split_and_leave_nothing_behind() {
        let Some(entry) = Entry::new("Long") else { return };
        let value = |length: usize, seed: usize| (0..length).map(|i| (i * 7 + seed) as u8).collect::<Vec<_>>();
        for (length, parts) in [(PART_SIZE, 0), (PART_SIZE + 1, 2), (PART_SIZE * 3, 3), (10, 0), (9000, 4)] {
            let value = value(length, parts);
            entry.set(&value);
            assert!(entry.get() == Some(value), "{length} bytes");
            assert_eq!(entry.parts(), parts, "{length} bytes");
        }
        // 少了一段的值不当作完整的，也不当作没有。
        let name = Name::new(SERVICE, entry.0);
        let parts = read(&name.main()).unwrap().unwrap().parts.unwrap();
        remove(&name.part(&parts.id, 1)).unwrap();
        assert!(STORE.get(SERVICE, entry.0).is_err());
        STORE.delete(SERVICE, entry.0).unwrap();
        assert_eq!((entry.get(), entry.parts()), (None, 0));
    }

    #[test]
    fn similar_names_are_different_entries() {
        let accounts = ["a", "a#b", "a:b", "a%23b", r"\\.\pipe\amai-test", "日本"];
        let Some(entries) = accounts.into_iter().map(Entry::new).collect::<Option<Vec<_>>>() else { return };
        for (index, entry) in entries.iter().enumerate() {
            entry.set(&vec![index as u8; PART_SIZE * (index % 2) + 1]);
        }
        for (index, entry) in entries.iter().enumerate() {
            assert!(entry.get() == Some(vec![index as u8; PART_SIZE * (index % 2) + 1]), "{}", entry.0);
        }
        STORE.delete(SERVICE, "a").unwrap();
        assert!(entries[1].get().is_some());
    }

    #[test]
    fn service_and_account_cannot_run_together() {
        assert_ne!(Name::new("a:b", "c").0, Name::new("a", "b:c").0);
        assert_ne!(Name::new("a%3Ab", "c").0, Name::new("a:b", "c").0);
        assert_eq!(Name::new("com.example", r"\\.\pipe\x").0, r"com.example:\\.\pipe\x");
    }

    #[test]
    fn errors_have_no_names() {
        let error = STORE.set(SERVICE, &"account".repeat(200), b"value").unwrap_err();
        assert!(!error.to_string().contains("account") && !error.to_string().contains(SERVICE), "{error}");
    }
}
