//! Carbon 的 `RegisterEventHotKey`：不需要辅助功能权限就能登记系统级快捷键的办法。

use std::ffi::c_void;
use std::ptr;

use objc2::MainThreadMarker;

use super::{Combination, HotKeyError, Modifiers};

/// 登记到系统里的快捷键，至多一个。释放时取消登记。
pub struct HotKeys {
    registered: Option<EventHotKeyRef>,
    handler: EventHandlerRef,
    /// 系统的回调里用的就是它的地址，处理函数移除之前不能释放。
    _on_press: Box<OnPress>,
    /// 只能在主线程上使用与释放。
    _main: MainThreadMarker,
}

type OnPress = Box<dyn Fn()>;

impl HotKeys {
    /// `on_press` 在主线程的事件循环里调用。
    ///
    /// # Panics
    ///
    /// 不在主线程上调用时。
    pub fn new(on_press: impl Fn() + 'static) -> Result<Self, HotKeyError> {
        let main = MainThreadMarker::new().expect("hot keys belong to the main thread");
        let on_press: Box<OnPress> = Box::new(Box::new(on_press));
        let pressed = EventTypeSpec { class: EVENT_CLASS_KEYBOARD, kind: EVENT_HOT_KEY_PRESSED };
        let mut handler = ptr::null_mut();
        // SAFETY: 参数的布局与系统头文件一致；`on_press` 的地址在处理函数移除（释放 `HotKeys`）之前一直有效。
        let status = unsafe {
            InstallEventHandler(
                GetApplicationEventTarget(),
                hot_key_pressed,
                1,
                &pressed,
                ptr::from_ref(&*on_press).cast_mut().cast(),
                &mut handler,
            )
        };
        if status != NO_ERROR {
            return Err(HotKeyError::Refused(status));
        }
        Ok(Self { registered: None, handler, _on_press: on_press, _main: main })
    }

    /// 换成另一个组合；`None` 时只取消登记。失败之后一个都没有登记。
    ///
    /// 别的应用独占着这个组合时，普通的登记照样成功，却永远收不到按键：先按独占登记一次，才知道有没有被占用。之后仍按普通的
    /// 登记，不抢走别的应用没有独占的快捷键。
    pub fn set(&mut self, combination: Option<Combination>) -> Result<(), HotKeyError> {
        self.unregister();
        if let Some(combination) = combination {
            self.registered = Some(register(combination, HOT_KEY_EXCLUSIVE)?);
            self.unregister();
            self.registered = Some(register(combination, HOT_KEY_NO_OPTIONS)?);
        }
        Ok(())
    }

    /// 独占一个组合：别的应用再登记会失败。检查用它扮演占着快捷键的应用。
    #[cfg(feature = "demo")]
    pub fn hold(&mut self, combination: Combination) -> Result<(), HotKeyError> {
        self.unregister();
        self.registered = Some(register(combination, HOT_KEY_EXCLUSIVE)?);
        Ok(())
    }

    fn unregister(&mut self) {
        if let Some(registered) = self.registered.take() {
            // SAFETY: 由 `RegisterEventHotKey` 给出，只取消一次。
            unsafe { UnregisterEventHotKey(registered) };
        }
    }
}

impl Drop for HotKeys {
    fn drop(&mut self) {
        self.unregister();
        // SAFETY: 由 `InstallEventHandler` 给出，只移除一次；之后不会再有回调用到 `_on_press`。
        unsafe { RemoveEventHandler(self.handler) };
    }
}

fn register(combination: Combination, options: u32) -> Result<EventHotKeyRef, HotKeyError> {
    let mut registered = ptr::null_mut();
    // SAFETY: 参数的布局与系统头文件一致，`registered` 可写。
    let status = unsafe {
        RegisterEventHotKey(
            combination.key,
            carbon_modifiers(combination.modifiers),
            EventHotKeyId { signature: u32::from_be_bytes(*b"AMAI"), id: 1 },
            GetApplicationEventTarget(),
            options,
            &mut registered,
        )
    };
    match status {
        NO_ERROR => Ok(registered),
        HOT_KEY_EXISTS => Err(HotKeyError::Taken),
        status => Err(HotKeyError::Refused(status)),
    }
}

unsafe extern "C" fn hot_key_pressed(_: EventHandlerCallRef, _: EventRef, on_press: *mut c_void) -> OsStatus {
    // SAFETY: 登记时给出的地址，见 `HotKeys::new`。只登记了一种事件与一个快捷键，不必再看是哪一个。
    let on_press = unsafe { &*on_press.cast::<OnPress>() };
    on_press();
    NO_ERROR
}

fn carbon_modifiers(modifiers: Modifiers) -> u32 {
    [(modifiers.command, 1 << 8), (modifiers.shift, 1 << 9), (modifiers.option, 1 << 11), (modifiers.control, 1 << 12)]
        .into_iter()
        .filter(|(held, _)| *held)
        .fold(0, |bits, (_, bit)| bits | bit)
}

// MARK: HIToolbox

type OsStatus = i32;
type EventRef = *mut c_void;
type EventTargetRef = *mut c_void;
type EventHandlerRef = *mut c_void;
type EventHandlerCallRef = *mut c_void;
type EventHotKeyRef = *mut c_void;
type EventHandler = unsafe extern "C" fn(EventHandlerCallRef, EventRef, *mut c_void) -> OsStatus;

const NO_ERROR: OsStatus = 0;
/// `eventHotKeyExistsErr`
const HOT_KEY_EXISTS: OsStatus = -9878;
/// `kEventHotKeyNoOptions`：登记了同一个组合的应用都收到。
const HOT_KEY_NO_OPTIONS: u32 = 0;
/// `kEventHotKeyExclusive`：只有这个应用收到；已经有应用这样登记过时失败。
const HOT_KEY_EXCLUSIVE: u32 = 1;
/// `kEventClassKeyboard`
const EVENT_CLASS_KEYBOARD: u32 = u32::from_be_bytes(*b"keyb");
/// `kEventHotKeyPressed`
const EVENT_HOT_KEY_PRESSED: u32 = 5;

#[repr(C)]
struct EventTypeSpec {
    class: u32,
    kind: u32,
}

#[repr(C)]
struct EventHotKeyId {
    signature: u32,
    id: u32,
}

#[link(name = "Carbon", kind = "framework")]
unsafe extern "C" {
    fn GetApplicationEventTarget() -> EventTargetRef;
    fn InstallEventHandler(
        target: EventTargetRef,
        handler: EventHandler,
        type_count: usize,
        types: *const EventTypeSpec,
        user_data: *mut c_void,
        installed: *mut EventHandlerRef,
    ) -> OsStatus;
    fn RemoveEventHandler(handler: EventHandlerRef) -> OsStatus;
    fn RegisterEventHotKey(
        key_code: u32,
        modifiers: u32,
        id: EventHotKeyId,
        target: EventTargetRef,
        options: u32,
        registered: *mut EventHotKeyRef,
    ) -> OsStatus;
    fn UnregisterEventHotKey(registered: EventHotKeyRef) -> OsStatus;
}
