//! 窗口清单：`CGWindowListCopyWindowInfo`。

use std::collections::HashMap;

use amai_node_core::geometry::{DisplayGeometry, Rect};
use amai_node_core::platform::{RawWindow, WindowListError, WindowListSnapshot, WindowListSource};
use objc2::rc::autoreleasepool;
use objc2_app_kit::NSRunningApplication;
use objc2_core_foundation::{CFArray, CFDictionary, CFNumber, CFRetained, CFString, CFType, CGRect};
use objc2_core_graphics::{
    CGDisplayBounds, CGError, CGGetActiveDisplayList, CGRectMakeWithDictionaryRepresentation,
    CGWindowListCopyWindowInfo, CGWindowListOption, kCGNullWindowID, kCGWindowAlpha, kCGWindowBounds, kCGWindowLayer,
    kCGWindowName, kCGWindowNumber, kCGWindowOwnerName, kCGWindowOwnerPID,
};

/// 系统的窗口列表与显示器布局。没有状态。
#[derive(Clone, Copy, Debug, Default)]
pub struct SystemWindowListSource;

impl WindowListSource for SystemWindowListSource {
    fn snapshot(&self) -> Result<WindowListSnapshot, WindowListError> {
        autoreleasepool(|_| {
            let displays = displays().ok_or(WindowListError::NoDisplay)?;
            Ok(WindowListSnapshot { windows: windows().ok_or(WindowListError::Unavailable)?, displays })
        })
    }
}

/// 一项窗口信息。系统文档：键都是字符串，值按键各有类型，读取时逐个检查。
type Entry = CFDictionary<CFString, CFType>;

/// 一个应用此刻的标识与名字。
struct Owner {
    app_id: Option<String>,
    name: Option<String>,
}

/// 屏幕上的窗口，从前到后。显示器睡着时也读得到，那时没有活动的屏幕，[`SystemWindowListSource`] 会说没有屏幕。
pub fn windows() -> Option<Vec<RawWindow>> {
    let options = CGWindowListOption::OptionOnScreenOnly | CGWindowListOption::ExcludeDesktopElements;
    let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID)?;
    // SAFETY: 系统文档：数组的每一项都是窗口信息字典。
    let list: &CFArray<Entry> = unsafe { list.cast_unchecked() };
    // 登录后的桌面上总有窗口（菜单栏、程序坞）：空列表是读不到，不是没有。
    if list.is_empty() {
        return None;
    }
    // 同一个应用常有很多窗口，一次快照里只解析一次。
    let mut owners: HashMap<i32, Option<Owner>> = HashMap::new();
    list.iter().map(|entry| window(&entry, |pid| owners.entry(pid).or_insert_with(|| owner(pid)).as_ref())).collect()
}

/// 一个窗口属于哪个进程。
pub(super) fn owner_of(window_id: u32) -> Option<u32> {
    let list = CGWindowListCopyWindowInfo(CGWindowListOption::OptionIncludingWindow, window_id)?;
    // SAFETY: 系统文档：数组的每一项都是窗口信息字典。
    let list: &CFArray<Entry> = unsafe { list.cast_unchecked() };
    // SAFETY: 系统的常量。
    number(&*list.iter().next()?, unsafe { kCGWindowOwnerPID })?.as_i32()?.try_into().ok()
}

/// 解析一项。少了判断排除所需的字段时返回 `None`，整个快照随之作废：那可能正是需要排除的窗口。
fn window<'a>(entry: &Entry, owner: impl FnOnce(i32) -> Option<&'a Owner>) -> Option<RawWindow> {
    // SAFETY: 都是系统的常量。
    let (number_key, pid_key, bounds_key, name_key, owner_name_key, layer_key, alpha_key) = unsafe {
        (
            kCGWindowNumber,
            kCGWindowOwnerPID,
            kCGWindowBounds,
            kCGWindowName,
            kCGWindowOwnerName,
            kCGWindowLayer,
            kCGWindowAlpha,
        )
    };
    let window_id = number(entry, number_key)?.as_i64()?.try_into().ok()?;
    let pid = number(entry, pid_key)?.as_i32()?;
    let frame = entry.get(bounds_key).and_then(|value| bounds(&value))?;
    let owner = owner(pid);
    Some(RawWindow {
        window_id,
        pid: pid.try_into().ok()?,
        is_owner_known: owner.is_some(),
        app_id: owner.and_then(|owner| owner.app_id.clone()),
        app_name: owner.and_then(|owner| owner.name.clone()).or_else(|| string(entry, owner_name_key)),
        title: string(entry, name_key),
        frame,
        layer: number(entry, layer_key).and_then(|value| value.as_i32()).unwrap_or(0),
        alpha: number(entry, alpha_key).and_then(|value| value.as_f64()).unwrap_or(1.0),
    })
}

fn number(entry: &Entry, key: &CFString) -> Option<CFRetained<CFNumber>> {
    entry.get(key)?.downcast().ok()
}

fn string(entry: &Entry, key: &CFString) -> Option<String> {
    Some(entry.get(key)?.downcast_ref::<CFString>()?.to_string())
}

fn bounds(value: &CFType) -> Option<Rect> {
    let mut frame = CGRect::ZERO;
    // SAFETY: 传入的是字典，缺少字段或类型不对时系统返回 `false`；`frame` 可写。
    let is_valid = unsafe { CGRectMakeWithDictionaryRepresentation(Some(value.downcast_ref()?), &mut frame) };
    is_valid.then(|| rect(frame))
}

fn owner(pid: i32) -> Option<Owner> {
    let app = NSRunningApplication::runningApplicationWithProcessIdentifier(pid)?;
    Some(Owner {
        app_id: app.bundleIdentifier().map(|id| id.to_string()),
        name: app.localizedName().map(|name| name.to_string()),
    })
}

fn displays() -> Option<Vec<DisplayGeometry>> {
    let mut count = 0;
    // SAFETY: 第一次只问数量；第二次的缓冲有 `count` 项。
    let ids = unsafe {
        if CGGetActiveDisplayList(0, std::ptr::null_mut(), &mut count) != CGError::Success {
            return None;
        }
        let mut ids = vec![0; count as usize];
        if CGGetActiveDisplayList(count, ids.as_mut_ptr(), &mut count) != CGError::Success {
            return None;
        }
        ids.truncate(count as usize);
        ids
    };
    let displays: Vec<_> =
        ids.into_iter().map(|id| DisplayGeometry { display_id: id, bounds: rect(CGDisplayBounds(id)) }).collect();
    (!displays.is_empty()).then_some(displays)
}

pub(super) fn rect(rect: CGRect) -> Rect {
    Rect::new(rect.origin.x, rect.origin.y, rect.size.width, rect.size.height)
}

#[cfg(test)]
mod tests {
    use objc2_core_foundation::{CFMutableDictionary, CGPoint, CGSize};
    use objc2_core_graphics::CGRectCreateDictionaryRepresentation;

    use super::*;

    /// 一项完整的窗口信息。`change` 可以拿掉或换掉字段。
    fn entry(
        change: impl FnOnce(&CFMutableDictionary<CFString, CFType>),
    ) -> CFRetained<CFMutableDictionary<CFString, CFType>> {
        let entry = CFMutableDictionary::<CFString, CFType>::empty();
        let frame = CGRect { origin: CGPoint { x: -1200.0, y: 25.0 }, size: CGSize { width: 640.0, height: 480.5 } };
        // SAFETY: 系统的常量。
        unsafe {
            entry.set(kCGWindowNumber, &CFNumber::new_i64(4242));
            entry.set(kCGWindowOwnerPID, &CFNumber::new_i32(77));
            entry.set(kCGWindowBounds, &CGRectCreateDictionaryRepresentation(frame));
            entry.set(kCGWindowName, &CFString::from_static_str("季度预算"));
            entry.set(kCGWindowOwnerName, &CFString::from_static_str("owner"));
            entry.set(kCGWindowLayer, &CFNumber::new_i32(3));
            entry.set(kCGWindowAlpha, &CFNumber::new_f64(0.5));
        }
        change(&entry);
        entry
    }

    #[test]
    fn reads_every_field() {
        let owner = Owner { app_id: Some("com.example.app".into()), name: Some("Example".into()) };
        let window = window(&entry(|_| {}), |pid| (pid == 77).then_some(&owner)).expect("complete entry");
        assert!(
            window
                == RawWindow {
                    window_id: 4242,
                    pid: 77,
                    is_owner_known: true,
                    app_id: Some("com.example.app".into()),
                    app_name: Some("Example".into()),
                    title: Some("季度预算".into()),
                    frame: Rect::new(-1200.0, 25.0, 640.0, 480.5),
                    layer: 3,
                    alpha: 0.5,
                }
        );
    }

    #[test]
    fn an_unresolved_owner_is_reported_as_unknown() {
        let window = window(&entry(|_| {}), |_| None).expect("complete entry");
        assert!(!window.is_owner_known);
        assert_eq!(window.app_id, None);
        assert_eq!(window.app_name.as_deref(), Some("owner"));
    }

    #[test]
    fn optional_fields_have_defaults() {
        // SAFETY: 系统的常量。
        let entry = entry(|entry| unsafe {
            entry.remove(kCGWindowName);
            entry.remove(kCGWindowOwnerName);
            entry.remove(kCGWindowLayer);
            entry.remove(kCGWindowAlpha);
        });
        let window = window(&entry, |_| None).expect("the required fields are present");
        assert_eq!((window.title, window.app_name, window.layer, window.alpha), (None, None, 0, 1.0));
    }

    #[test]
    fn an_entry_that_cannot_be_judged_is_rejected() {
        // SAFETY: 系统的常量。
        let broken: [fn(&CFMutableDictionary<CFString, CFType>); 6] = unsafe {
            [
                |entry| entry.remove(kCGWindowNumber),
                |entry| entry.remove(kCGWindowOwnerPID),
                |entry| entry.remove(kCGWindowBounds),
                |entry| entry.set(kCGWindowOwnerPID, &CFNumber::new_i32(-1)),
                |entry| entry.set(kCGWindowBounds, &CFNumber::new_i32(1)),
                |entry| entry.set(kCGWindowBounds, &CFDictionary::<CFString, CFType>::empty()),
            ]
        };
        for (index, change) in broken.into_iter().enumerate() {
            assert!(window(&entry(change), |_| None).is_none(), "case {index}");
        }
    }
}
