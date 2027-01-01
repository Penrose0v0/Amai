//! 这台 Mac 的名字与地址：配对时显示给用户，或让别的设备连过来；以及系统的语言与地区。

use std::net::Ipv4Addr;

use amai_node_core::config::RegionalFormat;
use amai_node_core::preferences::{Preference, PreferenceStore};
use objc2::rc::{Retained, autoreleasepool};
use objc2_core_foundation::kCFPreferencesAnyApplication;
use objc2_foundation::{NSDateFormatter, NSLocale, NSString, ns_string};
use objc2_system_configuration::SCDynamicStore;

use super::DefaultsPreferences;

/// 系统设置里的电脑名称。没有设置时为 `Mac`。
pub fn device_name() -> String {
    // SAFETY: 不需要返回名称的编码。
    unsafe { SCDynamicStore::computer_name(None, std::ptr::null_mut()) }
        .map(|name| name.to_string())
        .filter(|name| !name.trim().is_empty())
        .unwrap_or_else(|| "Mac".into())
}

/// 系统的首选语言，从最想要的开始。
///
/// 从全局域读：`NSLocale` 给出的列表先看应用自己的选择。用户在应用里选过语言的话就不知道系统用的是什么了，改回
/// "跟随系统"要到下次启动才生效。
pub fn languages() -> Vec<String> {
    // SAFETY: 读取系统提供的常量。
    let everyone = DefaultsPreferences::new(unsafe { kCFPreferencesAnyApplication }.to_string());
    match everyone.get("AppleLanguages") {
        Some(Preference::List(languages)) if !languages.is_empty() => languages,
        _ => autoreleasepool(|_| NSLocale::preferredLanguages().iter().map(|tag| tag.to_string()).collect()),
    }
}

/// 系统设置里的地区，以及 12 还是 24 小时制。
pub fn regional_format() -> RegionalFormat {
    autoreleasepool(|_| {
        let locale = NSLocale::currentLocale();
        // "j" 换成这个地区写小时的习惯，用户在系统设置里改过时制时按改过的。
        let hours = NSDateFormatter::dateFormatFromTemplate_options_locale(ns_string!("j"), 0, Some(&locale));
        let text = |value: Option<Retained<NSString>>| value.map(|value| value.to_string()).unwrap_or_default();
        RegionalFormat::new(&text(locale.regionCode()), &text(hours))
    })
}

/// 已连接的网络接口的 IPv4 地址，最后是 Bonjour 名称（`….local`）。
///
/// 名称直接读系统配置：`NSProcessInfo.hostName`、`NSHost` 一类的接口会反查每个地址的 DNS，查不到时要等半分钟以上。
pub fn local_addresses() -> Vec<String> {
    let mut addresses = Vec::new();
    for address in interface_addresses() {
        // 没有连上网络时自动分配的地址，输入了也没有用。
        if !address.is_link_local() && !addresses.contains(&address) {
            addresses.push(address);
        }
    }
    let name = SCDynamicStore::local_host_name(None).map(|name| name.to_string()).filter(|name| !name.is_empty());
    addresses.iter().map(Ipv4Addr::to_string).chain(name.map(|name| format!("{name}.local"))).collect()
}

/// 启用着的、非回环接口的 IPv4 地址，按系统给出的次序。
fn interface_addresses() -> Vec<Ipv4Addr> {
    let mut first = std::ptr::null_mut();
    // SAFETY: `first` 是有效的输出位置；成功时由下面的 `freeifaddrs` 释放。
    if unsafe { libc::getifaddrs(&raw mut first) } != 0 {
        tracing::warn!(error = %std::io::Error::last_os_error(), "could not list network interfaces");
        return Vec::new();
    }
    let mut addresses = Vec::new();
    let mut next = first;
    // SAFETY: 链表在 `freeifaddrs` 之前有效，以空指针结尾。
    while let Some(entry) = unsafe { next.as_ref() } {
        next = entry.ifa_next;
        let is_up = entry.ifa_flags & libc::IFF_UP as u32 != 0;
        let is_loopback = entry.ifa_flags & libc::IFF_LOOPBACK as u32 != 0;
        // SAFETY: 地址为空，或指向至少有公共头部的 `sockaddr`。
        let family = unsafe { entry.ifa_addr.as_ref() }.map(|address| i32::from(address.sa_family));
        if is_up && !is_loopback && family == Some(libc::AF_INET) {
            // SAFETY: 地址族是 `AF_INET` 时它就是 `sockaddr_in`；按值读取，不要求对齐。
            let address = unsafe { entry.ifa_addr.cast::<libc::sockaddr_in>().read_unaligned() };
            addresses.push(Ipv4Addr::from(u32::from_be(address.sin_addr.s_addr)));
        }
    }
    // SAFETY: `first` 来自 `getifaddrs`，只释放一次，之后不再使用。
    unsafe { libc::freeifaddrs(first) };
    addresses
}
