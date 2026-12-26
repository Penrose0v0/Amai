//! 登录钥匙串里的通用密码项。
//!
//! 每一项由服务名与账户确定，只在这台设备、开机后解锁过才可读，不随 iCloud 钥匙串同步。
//! 钥匙串按应用的签名控制读取：签名不同的程序来读别人建的项，系统会弹窗问用户。

use std::ptr::NonNull;

use amai_node_core::platform::{SecretStore, SecretStoreError};
use objc2::rc::autoreleasepool;
use objc2_core_foundation::{CFBoolean, CFData, CFDictionary, CFRetained, CFString, CFType};
use objc2_security::{
    SecItemAdd, SecItemCopyMatching, SecItemDelete, SecItemUpdate, errSecDuplicateItem, errSecItemNotFound,
    errSecSuccess, kSecAttrAccessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, kSecAttrAccount,
    kSecAttrService, kSecClass, kSecClassGenericPassword, kSecMatchLimit, kSecMatchLimitOne, kSecReturnData,
    kSecValueData,
};

type Attributes = CFDictionary<CFString, CFType>;

#[derive(Clone, Copy, Debug, Default)]
pub struct KeychainSecretStore;

impl SecretStore for KeychainSecretStore {
    fn get(&self, service: &str, account: &str) -> Result<Option<Vec<u8>>, SecretStoreError> {
        // SAFETY: 读取系统提供的常量。
        let (return_data, limit, one) = unsafe { (kSecReturnData, kSecMatchLimit, kSecMatchLimitOne) };
        let query = attributes(service, account, &[(return_data, CFBoolean::new(true)), (limit, one)]);
        let mut found = std::ptr::null();
        // SAFETY: 查询的键与值类型正确；`found` 是有效的输出位置。
        let status = autoreleasepool(|_| unsafe { SecItemCopyMatching(query.as_opaque(), &raw mut found) });
        if status == errSecItemNotFound {
            return Ok(None);
        }
        check(status)?;
        let found = NonNull::new(found.cast_mut()).ok_or_else(|| SecretStoreError("no data returned".into()))?;
        // SAFETY: 查询成功时返回一个由调用方释放的对象。
        let found = unsafe { CFRetained::from_raw(found) };
        let data = found.downcast::<CFData>().map_err(|_| SecretStoreError("unexpected item type".into()))?;
        Ok(Some(data.to_vec()))
    }

    fn set(&self, service: &str, account: &str, value: &[u8]) -> Result<(), SecretStoreError> {
        let status = match update(service, account, value) {
            status if status == errSecItemNotFound => add(service, account, value),
            status => status,
        };
        // 两步之间别处（另一条线程，或升级时的另一个版本）刚建了同一项。
        let status = if status == errSecDuplicateItem { update(service, account, value) } else { status };
        check(status)
    }

    fn delete(&self, service: &str, account: &str) -> Result<(), SecretStoreError> {
        // SAFETY: 查询的键与值类型正确。
        let status = autoreleasepool(|_| unsafe { SecItemDelete(attributes(service, account, &[]).as_opaque()) });
        if status == errSecItemNotFound { Ok(()) } else { check(status) }
    }
}

fn update(service: &str, account: &str, value: &[u8]) -> i32 {
    let value = CFData::from_bytes(value);
    // SAFETY: 读取系统提供的常量。
    let changes = CFDictionary::from_slices(&[unsafe { kSecValueData }], &[&*value]);
    // SAFETY: 两个字典的键与值类型正确。
    autoreleasepool(|_| unsafe { SecItemUpdate(attributes(service, account, &[]).as_opaque(), changes.as_opaque()) })
}

fn add(service: &str, account: &str, value: &[u8]) -> i32 {
    let value = CFData::from_bytes(value);
    // SAFETY: 读取系统提供的常量。
    let (data, accessible, this_device_only) =
        unsafe { (kSecValueData, kSecAttrAccessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) };
    let item = attributes(service, account, &[(data, &*value), (accessible, this_device_only)]);
    // SAFETY: 字典的键与值类型正确；不需要返回新建的项。
    autoreleasepool(|_| unsafe { SecItemAdd(item.as_opaque(), std::ptr::null_mut()) })
}

/// 一个条目的标识，加上 `extra`。
fn attributes(service: &str, account: &str, extra: &[(&CFString, &CFType)]) -> CFRetained<Attributes> {
    // SAFETY: 读取系统提供的常量。
    let (class, password, service_key, account_key) =
        unsafe { (kSecClass, kSecClassGenericPassword, kSecAttrService, kSecAttrAccount) };
    let (service, account) = (CFString::from_str(service), CFString::from_str(account));
    let mut keys = vec![class, service_key, account_key];
    let mut values: Vec<&CFType> = vec![password, &service, &account];
    for (key, value) in extra {
        keys.push(key);
        values.push(value);
    }
    CFDictionary::from_slices(&keys, &values)
}

/// 错误里只有系统的错误码：条目名说明了连着哪些 Hub，也不写出来。
fn check(status: i32) -> Result<(), SecretStoreError> {
    if status == errSecSuccess { Ok(()) } else { Err(SecretStoreError(format!("keychain status {status}"))) }
}
