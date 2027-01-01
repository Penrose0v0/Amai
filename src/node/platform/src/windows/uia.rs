//! UI Automation 的客户端，以及使用它的专用线程。
//!
//! 取一次属性、取一次孩子，都是发给目标应用界面线程的一次同步往返。所以：
//!
//! - 只在专用线程上调用，每次往返与整件事都有时限；目标应用卡住时丢下那条线程，下次换一条新的；
//! - 一次往返尽量多带：孩子连同它们的属性一起取，见 [`children`]；
//! - 不注册任何 UIA 事件处理程序：只要有一个监听者，桌面上所有的应用都会开始为它产生事件。

use std::sync::atomic::{AtomicU8, AtomicUsize, Ordering};
use std::sync::mpsc::{RecvTimeoutError, Sender, channel, sync_channel};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use amai_node_core::geometry::Point;
use windows::Win32::Foundation::{E_NOINTERFACE, E_NOTIMPL, HWND, POINT, RPC_E_DISCONNECTED};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::{
    AutomationElementMode_Full, CUIAutomation8, IUIAutomation2, IUIAutomationCacheRequest, IUIAutomationCondition,
    IUIAutomationElement, IUIAutomationTextPattern, IUIAutomationTreeWalker, TextPatternRangeEndpoint_End, TreeScope,
    TreeScope_Children, TreeScope_Descendants, TreeScope_Element, UIA_E_ELEMENTNOTAVAILABLE, UIA_E_INVALIDOPERATION,
    UIA_E_NOTSUPPORTED, UIA_E_TIMEOUT, UIA_IsPasswordPropertyId, UIA_IsReadOnlyAttributeId, UIA_PROPERTY_ID,
    UIA_TextPatternId,
};
use windows::core::BSTR;

use super::windows::PhysicalPixels;

/// 单次往返的时限。正常的应用在几毫秒内回应；超过它说明目标应用的界面线程没有在处理消息。
pub(super) const MESSAGE_TIMEOUT: Duration = Duration::from_millis(200);

pub(super) type Element = IUIAutomationElement;
pub(super) type Request = IUIAutomationCacheRequest;
pub(super) type Fetched<T> = Result<T, Failure>;

/// 一次往返没有得到结果的原因。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Failure {
    /// 目标应用没有在时限内回应。
    Unresponsive,
    /// 元素已经不在了，或者它不支持所问的。
    Gone,
    /// 元素还在，应用答不出来。
    Broken,
}

impl From<windows::core::Error> for Failure {
    fn from(error: windows::core::Error) -> Self {
        let code = error.code();
        match code.0 as u32 {
            UIA_E_TIMEOUT => Self::Unresponsive,
            UIA_E_ELEMENTNOTAVAILABLE | UIA_E_NOTSUPPORTED | UIA_E_INVALIDOPERATION => Self::Gone,
            // 成功却没有给出对象：没有这样东西。
            _ if code.is_ok() => Self::Gone,
            _ if [E_NOTIMPL, E_NOINTERFACE, RPC_E_DISCONNECTED].contains(&code) => Self::Gone,
            _ => Self::Broken,
        }
    }
}

/// 控件树的两种看法。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum View {
    /// 去掉纯粹用来布局的元素。
    Control,
    /// 应用给出的全部元素。
    Raw,
}

/// 只在创建它的线程上使用。
pub(super) struct Client {
    automation: IUIAutomation2,
    control: IUIAutomationCondition,
    raw: IUIAutomationCondition,
}

impl Client {
    fn new() -> windows::core::Result<Self> {
        /// 几条线程同时第一次创建时，系统的初始化会互相打断，多数以 `E_FAIL` 告终。
        static CREATING: Mutex<()> = Mutex::new(());
        let _creating = CREATING.lock().unwrap_or_else(PoisonError::into_inner);
        let timeout = MESSAGE_TIMEOUT.as_millis() as u32;
        // SAFETY: 调用线程在多线程套间里（见 `ClientThread::spawn`）；之后的调用都在同一线程。
        unsafe {
            let automation: IUIAutomation2 = CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)?;
            automation.SetConnectionTimeout(timeout)?;
            automation.SetTransactionTimeout(timeout)?;
            // 只读：默认的行为是对某些操作先把焦点移过去。
            automation.SetAutoSetFocus(false)?;
            Ok(Self { control: automation.ControlViewCondition()?, raw: automation.RawViewCondition()?, automation })
        }
    }

    fn condition(&self, view: View) -> &IUIAutomationCondition {
        match view {
            View::Control => &self.control,
            View::Raw => &self.raw,
        }
    }

    /// 取元素自己的这些属性。
    pub fn element_request(&self, view: View, properties: &[UIA_PROPERTY_ID]) -> Fetched<Request> {
        self.request(TreeScope_Element, view, properties)
    }

    /// 取孩子，连同每个孩子的这些属性。
    pub fn children_request(&self, view: View, properties: &[UIA_PROPERTY_ID]) -> Fetched<Request> {
        self.request(TreeScope_Children, view, properties)
    }

    fn request(&self, scope: TreeScope, view: View, properties: &[UIA_PROPERTY_ID]) -> Fetched<Request> {
        // SAFETY: 只在本地组装请求，对象在当前线程上创建与使用。
        unsafe {
            let request = self.automation.CreateCacheRequest()?;
            for property in properties {
                request.AddProperty(*property)?;
            }
            request.SetTreeScope(scope)?;
            request.SetTreeFilter(self.condition(view))?;
            // 之后还要向这些元素要孩子与文字，不能只要一份属性的拷贝。
            request.SetAutomationElementMode(AutomationElementMode_Full)?;
            Ok(request)
        }
    }

    /// 窗口对应的元素。
    pub fn window(&self, window: HWND, request: &Request) -> Fetched<Element> {
        // SAFETY: 句柄可以无效，返回错误。
        Ok(unsafe { self.automation.ElementFromHandleBuildCache(window, request) }?)
    }

    /// 有键盘焦点的元素。
    pub fn focused(&self, request: &Request) -> Fetched<Element> {
        // SAFETY: 没有前提。
        Ok(unsafe { self.automation.GetFocusedElementBuildCache(request) }?)
    }

    /// 屏幕上这一点（物理像素）最前面的元素。
    pub fn at(&self, point: Point, request: &Request) -> Fetched<Element> {
        let point = POINT { x: point.x.round() as i32, y: point.y.round() as i32 };
        // SAFETY: 没有前提。
        Ok(unsafe { self.automation.ElementFromPointBuildCache(point, request) }?)
    }

    /// `element` 里面有没有密码框。要在应用那边走遍它下面的整棵树，几千个元素要几十毫秒：只在没有别的办法时用。
    pub fn has_password_field(&self, element: &Element) -> Fetched<bool> {
        // SAFETY: 各对象都在当前线程上。
        let found = unsafe {
            let condition = self.automation.CreatePropertyCondition(UIA_IsPasswordPropertyId, &VARIANT::from(true))?;
            element.FindFirst(TreeScope_Descendants, &condition)
        };
        match found {
            Ok(_) => Ok(true),
            // 没有找到不是失败，只是没有给出元素。
            Err(error) if error.code().is_ok() => Ok(false),
            Err(error) => Err(error.into()),
        }
    }

    pub fn walker(&self, view: View) -> Fetched<IUIAutomationTreeWalker> {
        // SAFETY: 没有前提。
        Ok(unsafe { self.automation.CreateTreeWalker(self.condition(view)) }?)
    }

    /// 是不是同一个元素。
    pub fn is_same(&self, a: &Element, b: &Element) -> bool {
        // SAFETY: 两个元素都在当前线程上。
        unsafe { self.automation.CompareElements(a, b) }.is_ok_and(|same| same.as_bool())
    }
}

/// 元素的孩子，属性已经按 `request`（[`Client::children_request`]）取好。一次往返。
///
/// 比 `FindAll` 快一倍左右：它要在目标应用那边逐个元素再问一次条件。
pub(super) fn children(element: &Element, request: &Request) -> Fetched<Vec<Element>> {
    // SAFETY: 元素与请求都在当前线程上；取缓存里的孩子不再有往返。
    unsafe {
        let updated = element.BuildUpdatedCache(request)?;
        // 没有孩子时是空指针，也算错误。
        let Ok(children) = updated.GetCachedChildren() else { return Ok(Vec::new()) };
        Ok((0..children.Length()?).filter_map(|index| children.GetElement(index).ok()).collect())
    }
}

/// 同一个元素，属性重新取过。一次往返。
pub(super) fn refreshed(element: &Element, request: &Request) -> Fetched<Element> {
    // SAFETY: 元素与请求都在当前线程上。
    Ok(unsafe { element.BuildUpdatedCache(request) }?)
}

/// 随元素一起取回的文字属性，换行统一成 `\n`。没有请求过、为空的没有。
pub(super) fn cached_text(element: &Element, property: UIA_PROPERTY_ID) -> Option<String> {
    cached_units(element, property).map(|value| text(&value))
}

/// 随元素一起取回的文字属性，原样的 UTF-16。位置按应用自己的数法算时才用它。
pub(super) fn cached_units(element: &Element, property: UIA_PROPERTY_ID) -> Option<BSTR> {
    // SAFETY: 读取本地的缓存。
    let value = unsafe { element.GetCachedPropertyValue(property) }.ok()?;
    BSTR::try_from(&value).ok().filter(|value| !value.is_empty())
}

/// 随元素一起取回的是非属性。没有请求过、不支持的为假。
pub(super) fn cached_flag(element: &Element, property: UIA_PROPERTY_ID) -> bool {
    // SAFETY: 读取本地的缓存。
    let value = unsafe { element.GetCachedPropertyValue(property) };
    value.is_ok_and(|value| bool::try_from(&value).unwrap_or(false))
}

/// 元素的文字模式：长文字的一部分、选中的文字、能不能改写。
///
/// **不能用于 Chromium 的控件树**：哪怕只问有没有，也会让它进入完整的辅助模式，见 [`super::engine`]。
pub(super) struct TextView(IUIAutomationTextPattern);

impl TextView {
    /// 不支持文字模式的没有。
    pub fn of(element: &Element) -> Fetched<Option<Self>> {
        // SAFETY: 元素在当前线程上。
        optional(unsafe { element.GetCurrentPatternAs(UIA_TextPatternId) }).map(|pattern| pattern.map(Self))
    }

    /// 看得见的那一段，最多 `max` 个 UTF-16 码元，换行统一成 `\n`。为空或者说不出可见范围的没有。
    pub fn visible(&self, max: i32) -> Fetched<Option<String>> {
        let units = || {
            // SAFETY: 各对象都在当前线程上；下标在长度以内。
            unsafe {
                let ranges = self.0.GetVisibleRanges()?;
                let visible = ranges.GetElement(0)?;
                let count = ranges.Length()?;
                if count > 1 {
                    // 有的一行给一段。逐段取要很多次往返，并成从第一段到最后一段。
                    let last = ranges.GetElement(count - 1)?;
                    visible.MoveEndpointByRange(TextPatternRangeEndpoint_End, &last, TextPatternRangeEndpoint_End)?;
                }
                visible.GetText(max)
            }
        };
        let visible = optional(units())?.map(|units| text(&units));
        Ok(visible.filter(|text| !text.trim().is_empty()))
    }

    /// 选中的文字，换行统一成 `\n`，每一段最多取 `max` 个 UTF-16 码元。没有选中什么、只有光标、不支持选择的没有。
    pub fn selected(&self, max: i32) -> Fetched<Option<String>> {
        /// 按列选择时，有的编辑器一行给一段。
        const MOST_RANGES: i32 = 200;
        // SAFETY: 各对象都在当前线程上。
        let Some(ranges) = optional(unsafe { self.0.GetSelection() })? else { return Ok(None) };
        // SAFETY: 同上。
        let count = optional(unsafe { ranges.Length() })?.unwrap_or(0).min(MOST_RANGES);
        let mut parts = Vec::new();
        for index in 0..count {
            // SAFETY: 同上；下标在长度以内。
            let part = unsafe { ranges.GetElement(index).and_then(|range| range.GetText(max)) };
            parts.extend(optional(part)?.filter(|units| !units.is_empty()).map(|units| text(&units)));
        }
        Ok((!parts.is_empty()).then(|| parts.join("\n")))
    }

    /// 整篇文字是不是只读。说不出来，或者各处不一样的没有。
    pub fn is_read_only(&self) -> Fetched<Option<bool>> {
        // SAFETY: 各对象都在当前线程上。
        let value = optional(unsafe {
            self.0.DocumentRange().and_then(|range| range.GetAttributeValue(UIA_IsReadOnlyAttributeId))
        })?;
        Ok(value.and_then(|value| bool::try_from(&value).ok()))
    }
}

/// 问的东西没有不算失败；目标应用没有回应仍然是失败。
fn optional<T>(result: windows::core::Result<T>) -> Fetched<Option<T>> {
    match result.map_err(Failure::from) {
        Ok(value) => Ok(Some(value)),
        Err(Failure::Unresponsive) => Err(Failure::Unresponsive),
        Err(Failure::Gone | Failure::Broken) => Ok(None),
    }
}

/// 应用给出的文字。换行有 `\r\n`、单独的 `\r`（RichEdit、Word）与 `\n` 几种，统一成 `\n`：
/// 之后按行判断凭据的规则都以它为准。
pub(super) fn text(units: &[u16]) -> String {
    let text = String::from_utf16_lossy(units);
    if text.contains('\r') { text.replace("\r\n", "\n").replace('\r', "\n") } else { text }
}

type Job = Box<dyn FnOnce(&Client) + Send>;

/// 一条持有 [`Client`] 的线程，第一次使用时启动。
pub(super) struct ClientThread {
    name: &'static str,
    /// 锁在整次调用期间持有：同一时刻只有一件事在做。
    jobs: Mutex<Option<Sender<Job>>>,
    /// 丢下了还没有回来的调用。
    abandoned: Arc<AtomicUsize>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum CallError {
    /// 没有在时限内做完，或者丢下的太多，不再尝试。
    TimedOut,
    /// 用不了 UI Automation。
    Unavailable,
}

impl ClientThread {
    /// 卡住的线程没有办法收回，只能等它自己回来，所以不能无限地换新的。
    const MAX_ABANDONED: usize = 2;

    pub const fn new(name: &'static str, abandoned: Arc<AtomicUsize>) -> Self {
        Self { name, jobs: Mutex::new(None), abandoned }
    }

    /// 在专用线程上做一件事，最多等 `limit`。超时之后它可能还在进行，结果会被丢掉。
    pub fn call<T: Send + 'static>(
        &self,
        limit: Duration,
        work: impl FnOnce(&Client) -> T + Send + 'static,
    ) -> Result<T, CallError> {
        let mut jobs = self.jobs.lock().unwrap_or_else(PoisonError::into_inner);
        if self.abandoned.load(Ordering::Acquire) >= Self::MAX_ABANDONED {
            return Err(CallError::TimedOut);
        }
        let ticket = Arc::new(Ticket { state: AtomicU8::new(Ticket::PENDING), abandoned: self.abandoned.clone() });
        let (reply, result) = sync_channel(1);
        let running = Running(ticket.clone());
        let mut job: Job = Box::new(move |client| {
            let _running = running;
            let _ = reply.send(work(client));
        });
        // 上一件事让线程退出了（panic）时，队列还在但没有人接。
        if let Some(queue) = &*jobs {
            match queue.send(job) {
                Ok(()) => return Self::wait(&mut jobs, &ticket, &result, limit),
                Err(returned) => job = returned.0,
            }
        }
        let queue = self.spawn()?;
        queue.send(job).map_err(|_| CallError::Unavailable)?;
        *jobs = Some(queue);
        Self::wait(&mut jobs, &ticket, &result, limit)
    }

    fn wait<T>(
        jobs: &mut Option<Sender<Job>>,
        ticket: &Ticket,
        result: &std::sync::mpsc::Receiver<T>,
        limit: Duration,
    ) -> Result<T, CallError> {
        match result.recv_timeout(limit) {
            Ok(value) => Ok(value),
            Err(RecvTimeoutError::Disconnected) => {
                *jobs = None;
                Err(CallError::Unavailable)
            }
            Err(RecvTimeoutError::Timeout) => {
                ticket.abandon();
                *jobs = None;
                // 恰好在这时做完了。
                result.try_recv().map_err(|_| CallError::TimedOut)
            }
        }
    }

    fn spawn(&self) -> Result<Sender<Job>, CallError> {
        let (jobs, queue) = channel::<Job>();
        std::thread::Builder::new()
            .name(self.name.to_owned())
            .spawn(move || {
                super::apartment::join_multithreaded();
                let _pixels = PhysicalPixels::enter();
                match Client::new() {
                    Ok(client) => queue.into_iter().for_each(|job| job(&client)),
                    Err(error) => tracing::error!(code = error.code().0, "UI Automation is not available"),
                }
            })
            .map_err(|_| CallError::Unavailable)?;
        Ok(jobs)
    }
}

/// 一次调用的去向。丢下之后线程才做完的，由线程自己把名额还回来。
struct Ticket {
    state: AtomicU8,
    abandoned: Arc<AtomicUsize>,
}

impl Ticket {
    const PENDING: u8 = 0;
    const FINISHED: u8 = 1;
    const ABANDONED: u8 = 2;

    fn abandon(&self) {
        // 先占名额再改状态：反过来，线程可能在两步之间就来还了。
        self.abandoned.fetch_add(1, Ordering::AcqRel);
        if self.state.swap(Self::ABANDONED, Ordering::AcqRel) == Self::FINISHED {
            self.abandoned.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

struct Running(Arc<Ticket>);

impl Drop for Running {
    fn drop(&mut self) {
        if self.0.state.swap(Ticket::FINISHED, Ordering::AcqRel) == Ticket::ABANDONED {
            self.0.abandoned.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_kind_of_line_break_becomes_a_line_feed() {
        let read = |original: &str| text(&original.encode_utf16().collect::<Vec<_>>());
        assert_eq!(read("一\r\n二\r三\n四\r\r\n五"), "一\n二\n三\n四\n\n五");
        // 跨行的密钥块：规则按 `\n` 找它的开头与结尾。
        assert_eq!(
            read("-----BEGIN PRIVATE KEY-----\r\nAAAA\r-----END PRIVATE KEY-----\r"),
            "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n"
        );
        assert_eq!(read("没有换行"), "没有换行");
    }

    #[test]
    fn several_threads_can_start_at_the_same_time() {
        let started: Vec<_> = (0..4)
            .map(|_| {
                std::thread::spawn(|| {
                    let thread = ClientThread::new("test", Arc::new(AtomicUsize::new(0)));
                    thread.call(Duration::from_secs(10), |_| 7)
                })
            })
            .collect();
        for thread in started {
            assert_eq!(thread.join().unwrap(), Ok(7));
        }
    }

    #[test]
    fn a_stuck_call_is_abandoned_and_the_next_one_gets_a_new_thread() {
        let abandoned = Arc::new(AtomicUsize::new(0));
        let thread = ClientThread::new("test", abandoned.clone());
        let (release, blocked) = channel::<()>();
        let soon = Duration::from_millis(50);
        assert_eq!(thread.call(soon, move |_| blocked.recv().is_ok()), Err(CallError::TimedOut));
        assert_eq!(abandoned.load(Ordering::Acquire), 1);
        let patient = Duration::from_secs(10);
        assert_eq!(thread.call(patient, |_| 7), Ok(7));
        // 卡住的那条回来之后，名额也还回来。
        release.send(()).unwrap();
        while abandoned.load(Ordering::Acquire) != 0 {
            std::thread::sleep(Duration::from_millis(5));
        }
        // 出错退出的线程也会换掉。
        assert_eq!(thread.call(patient, |_| -> u32 { panic!("expected") }), Err(CallError::Unavailable));
        assert_eq!(thread.call(patient, |_| 8), Ok(8));
        assert_eq!(abandoned.load(Ordering::Acquire), 0);
    }

    #[test]
    fn too_many_stuck_calls_stop_further_attempts() {
        let abandoned = Arc::new(AtomicUsize::new(0));
        let thread = ClientThread::new("test", abandoned.clone());
        let gates: Vec<_> = (0..ClientThread::MAX_ABANDONED)
            .map(|_| {
                let (release, blocked) = channel::<()>();
                let call = thread.call(Duration::from_millis(50), move |_| blocked.recv().is_ok());
                assert_eq!(call, Err(CallError::TimedOut));
                release
            })
            .collect();
        let started = std::time::Instant::now();
        assert_eq!(thread.call(Duration::from_secs(10), |_| 7), Err(CallError::TimedOut));
        assert!(started.elapsed() < Duration::from_secs(1));
        drop(gates);
        while abandoned.load(Ordering::Acquire) != 0 {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(thread.call(Duration::from_secs(10), |_| 7), Ok(7));
    }
}
