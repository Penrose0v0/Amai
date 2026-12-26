//! 这台电脑的名字、语言、地区与地址。

use std::net::Ipv4Addr;

use amai_node_core::config::RegionalFormat;
use windows::System::UserProfile::GlobalizationPreferences;
use windows::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, ERROR_NO_DATA, ERROR_SUCCESS, WIN32_ERROR};
use windows::Win32::Globalization::{
    GetLocaleInfoEx, GetUserPreferredUILanguages, LOCALE_SISO3166CTRYNAME, LOCALE_SSHORTTIME, MUI_LANGUAGE_NAME,
};
use windows::Win32::NetworkManagement::IpHelper::{
    GAA_FLAG_INCLUDE_GATEWAYS, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER, GAA_FLAG_SKIP_FRIENDLY_NAME,
    GAA_FLAG_SKIP_MULTICAST, GetAdaptersAddresses, IP_ADAPTER_ADDRESSES_LH,
};
use windows::Win32::NetworkManagement::Ndis::IfOperStatusUp;
use windows::Win32::Networking::WinSock::{AF_INET, SOCKADDR_IN};
use windows::Win32::System::SystemInformation::{ComputerNamePhysicalDnsHostname, GetComputerNameExW};
use windows::core::{PCWSTR, PWSTR};

/// 系统设置里的设备名称。
pub fn device_name() -> String {
    host_name().unwrap_or_else(|| "Windows".into())
}

/// Windows 的显示语言在前，然后是设置里排的首选语言：显示语言不支持时，界面还有别的可选。
pub fn languages() -> Vec<String> {
    let mut languages = display_languages();
    super::apartment::join_multithreaded();
    let preferred = GlobalizationPreferences::Languages().map(|tags| tags.into_iter().collect::<Vec<_>>());
    for tag in preferred.unwrap_or_default() {
        let tag = tag.to_string_lossy();
        if !languages.contains(&tag) {
            languages.push(tag);
        }
    }
    languages
}

/// 设置里"区域格式"的地区，以及 12 还是 24 小时制。时制看短时间的格式：任务栏的时钟用的是它，界面上多数时刻也只写到分。
pub fn regional_format() -> RegionalFormat {
    RegionalFormat::new(&locale_info(LOCALE_SISO3166CTRYNAME), &locale_info(LOCALE_SSHORTTIME))
}

/// 用户的区域格式里的一项，包括用户自己改过的。读不出来时为空。
fn locale_info(item: u32) -> String {
    // 每一项至多 80 个字符。
    let mut text = [0; 80];
    // SAFETY: 名称为空表示用户现在的区域格式；缓冲区的长度照实给出。
    let length = unsafe { GetLocaleInfoEx(PCWSTR::null(), item, Some(&mut text)) };
    // 写回的长度包括结尾的 0，失败时是 0。
    let text = usize::try_from(length).ok().and_then(|length| text.get(..length.checked_sub(1)?));
    text.map(String::from_utf16_lossy).unwrap_or_default()
}

/// 已连接的网络接口的 IPv4 地址，最后是经 mDNS 解析的主机名（`….local`）。
///
/// 有默认网关的在前：那是连着的网络，其余多半是虚拟机与 VPN 的接口。
pub fn local_addresses() -> Vec<String> {
    let mut addresses = Vec::new();
    for (_, address) in interface_addresses() {
        // 没有连上网络时自动分配的地址，输入了也没有用。
        if !address.is_loopback() && !address.is_link_local() && !addresses.contains(&address) {
            addresses.push(address);
        }
    }
    let name = host_name().map(|name| format!("{name}.local"));
    addresses.iter().map(Ipv4Addr::to_string).chain(name).collect()
}

fn host_name() -> Option<String> {
    let mut length = 0;
    // SAFETY: 不给缓冲区，只写回需要的长度（总是报告"不够长"）。
    let _ = unsafe { GetComputerNameExW(ComputerNamePhysicalDnsHostname, None, &mut length) };
    let mut name = vec![0; length as usize];
    // SAFETY: 缓冲区的长度照实给出；成功时写回的长度不含结尾的 0。
    unsafe { GetComputerNameExW(ComputerNamePhysicalDnsHostname, Some(PWSTR(name.as_mut_ptr())), &mut length) }.ok()?;
    name.truncate(length as usize);
    Some(String::from_utf16_lossy(&name)).filter(|name| !name.trim().is_empty())
}

fn display_languages() -> Vec<String> {
    let (mut count, mut length) = (0, 0);
    // SAFETY: 不给缓冲区，只写回需要的长度。
    let asked = unsafe { GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &mut count, None, &mut length) };
    let mut tags = vec![0; length as usize];
    // SAFETY: 缓冲区的长度照实给出。
    let written = asked.and_then(|()| unsafe {
        GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &mut count, Some(PWSTR(tags.as_mut_ptr())), &mut length)
    });
    if written.is_err() {
        return Vec::new();
    }
    // 每一项以 0 结尾，最后还有一个空的。
    tags.split(|unit| *unit == 0).filter(|tag| !tag.is_empty()).map(String::from_utf16_lossy).collect()
}

/// 启用着的接口的 IPv4 地址，以及接口有没有默认网关。有网关的在前，其余按系统给出的次序。
fn interface_addresses() -> Vec<(bool, Ipv4Addr)> {
    let Some(adapters) = adapters() else { return Vec::new() };
    let mut addresses = Vec::new();
    let mut next = adapters.as_ptr().cast::<IP_ADAPTER_ADDRESSES_LH>();
    // SAFETY: 链表都在 `adapters` 里，按 8 字节对齐，以空指针结尾。
    while let Some(adapter) = unsafe { next.as_ref() } {
        next = adapter.Next;
        if adapter.OperStatus != IfOperStatusUp {
            continue;
        }
        let mut entry = adapter.FirstUnicastAddress;
        // SAFETY: 同上。
        while let Some(unicast) = unsafe { entry.as_ref() } {
            entry = unicast.Next;
            // SAFETY: 只要了 IPv4 的，地址都是 `SOCKADDR_IN`；按值读取，不要求对齐。
            let address = unsafe { unicast.Address.lpSockaddr.cast::<SOCKADDR_IN>().read_unaligned() };
            // SAFETY: 联合体的各种写法都是同样的 4 个字节。
            let address = u32::from_be(unsafe { address.sin_addr.S_un.S_addr });
            addresses.push((!adapter.FirstGatewayAddress.is_null(), Ipv4Addr::from(address)));
        }
    }
    addresses.sort_by_key(|(has_gateway, _)| !has_gateway);
    addresses
}

/// 系统写成的接口链表。没有网络接口或读不出来时为 `None`。
fn adapters() -> Option<Vec<u64>> {
    let flags = GAA_FLAG_INCLUDE_GATEWAYS
        | GAA_FLAG_SKIP_ANYCAST
        | GAA_FLAG_SKIP_MULTICAST
        | GAA_FLAG_SKIP_DNS_SERVER
        | GAA_FLAG_SKIP_FRIENDLY_NAME;
    // 微软建议的初始大小，多数时候一次就够。
    let mut length = 15 * 1024;
    let mut status = ERROR_SUCCESS;
    // 两次之间接口可能变多，所以不只试两次。
    for _ in 0..4 {
        let mut adapters = vec![0u64; (length as usize).div_ceil(size_of::<u64>())];
        // SAFETY: 缓冲区不小于给出的长度，按 8 字节对齐。
        status = WIN32_ERROR(unsafe {
            GetAdaptersAddresses(u32::from(AF_INET.0), flags, None, Some(adapters.as_mut_ptr().cast()), &mut length)
        });
        match status {
            ERROR_SUCCESS => return Some(adapters),
            ERROR_BUFFER_OVERFLOW => {}
            _ => break,
        }
    }
    if status != ERROR_NO_DATA {
        tracing::warn!(status = status.0, "could not list network interfaces");
    }
    None
}

#[cfg(test)]
mod tests {
    use amai_node_core::config::Language;

    use super::*;

    #[test]
    fn this_computer_describes_itself() {
        let name = device_name();
        assert!(!name.is_empty() && !name.contains('\0'), "{name:?}");
        assert!(name.eq_ignore_ascii_case(&std::env::var("COMPUTERNAME").unwrap()) || name.len() > 15, "{name:?}");

        let languages = languages();
        assert!(!languages.is_empty());
        for tag in &languages {
            assert!(tag.is_ascii() && !tag.contains('\0') && tag.len() >= 2, "{languages:?}");
        }

        let format = regional_format().tag(Language::En);
        assert!(format.starts_with("en-") && format.contains("-hc-h"), "both the region and the clock: {format}");
    }

    #[test]
    fn addresses_can_be_typed_on_another_device() {
        let addresses = local_addresses();
        let (name, numbers) = addresses.split_last().unwrap();
        assert_eq!(*name, format!("{}.local", device_name()));
        for address in numbers {
            let address: Ipv4Addr = address.parse().unwrap();
            assert!(!address.is_loopback() && !address.is_link_local() && !address.is_unspecified(), "{address}");
        }
        // 有网关的排在没有的前面。
        assert!(interface_addresses().is_sorted_by_key(|(has_gateway, _)| !has_gateway));
    }
}
