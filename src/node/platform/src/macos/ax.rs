//! 辅助功能（AX）接口的薄封装：带时限的查询与取值。
//!
//! 每次查询都是一次跨进程往返，在目标应用的主线程上执行，会阻塞到它回应或超时。**不能用来查询本进程**：
//! 那时没有往返，系统直接在调用线程上执行 AppKit 的代码，而它只能在主线程上用。

#[cfg(test)]
pub(super) mod fake;

use std::ffi::c_void;
use std::mem::MaybeUninit;
use std::ptr::NonNull;
use std::time::{Duration, Instant};

use amai_node_core::geometry::Rect;
use objc2_application_services::{AXCopyMultipleAttributeOptions, AXError, AXUIElement, AXValue, AXValueType};
use objc2_core_foundation::{
    CFArray, CFBoolean, CFNull, CFNumber, CFRange, CFRetained, CFString, CFType, CGPoint, CGSize, Type,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum AxFailure {
    /// 目标应用没有在时限内回应。
    Unresponsive,
    /// 没有这个属性、没有值、元素已经失效，或者没有授权。
    Unavailable,
    /// 元素还在，应用答不出来。
    Broken,
}

pub(super) type AxResult<T> = Result<T, AxFailure>;
pub(super) type Value = CFRetained<CFType>;

/// 回答查询的一方。实际是系统的辅助功能接口（[`System`]）；测试用内存里的控件树：读别的应用要用户授权，测试进程没有。
pub(super) trait Server {
    fn value(&self, element: &AXUIElement, attribute: &CFString) -> AxResult<Value>;
    fn value_for(&self, element: &AXUIElement, attribute: &CFString, parameter: &CFType) -> AxResult<Value>;
    /// 每个属性一项，取不到的那几项由占位代替，见 [`is_placeholder`]。
    fn values(&self, element: &AXUIElement, attributes: &CFArray<CFString>) -> AxResult<CFRetained<CFArray>>;
    fn attribute_names(&self, element: &AXUIElement) -> AxResult<CFRetained<CFArray>>;
    fn action_names(&self, element: &AXUIElement) -> AxResult<CFRetained<CFArray>>;
    /// **有副作用**，只用于用户主动发起的读取。
    fn set(&self, element: &AXUIElement, attribute: &CFString, value: &CFType) -> AxResult<()>;
    /// **有副作用**，见 [`Self::set`]。
    fn perform(&self, element: &AXUIElement, action: &CFString) -> AxResult<()>;
}

/// 系统的辅助功能接口。
#[derive(Clone, Copy, Debug)]
pub(super) struct System {
    /// 单条消息的时限。系统的缺省约 6 秒，目标应用卡住时会一直拖着我们；它只影响本进程等多久，不影响目标应用。
    timeout: Duration,
    /// 过了这一刻，剩下的查询一律当作没有回应。
    deadline: Option<Instant>,
}

impl System {
    pub(super) fn new(timeout: Duration) -> Self {
        Self { timeout, deadline: None }
    }

    /// 给之后的全部查询加一个总的期限：应用可以每条都回应、却每条都很慢。
    pub(super) fn with_deadline(self, deadline: Instant) -> Self {
        Self { deadline: Some(deadline), ..self }
    }

    /// 时限只对设置它的那个句柄有效，取回的每个子元素都是新的句柄，所以每次查询之前都设。
    fn begin(&self, element: &AXUIElement) -> AxResult<()> {
        let mut timeout = self.timeout;
        if let Some(deadline) = self.deadline {
            timeout = timeout.min(deadline.saturating_duration_since(Instant::now()));
        }
        // 0 的意思是"用缺省时限"。
        if timeout.is_zero() {
            return Err(AxFailure::Unresponsive);
        }
        // SAFETY: 时限是正数。失败时沿用缺省时限，不影响结果。
        unsafe { element.set_messaging_timeout(timeout.as_secs_f32()) };
        Ok(())
    }

    fn query<T: Type>(
        &self,
        element: &AXUIElement,
        call: impl FnOnce(NonNull<*const T>) -> AXError,
    ) -> AxResult<CFRetained<T>> {
        self.begin(element)?;
        let mut value = std::ptr::null();
        check(call(NonNull::from(&mut value)))?;
        let value = NonNull::new(value.cast_mut()).ok_or(AxFailure::Unavailable)?;
        // SAFETY: 这些接口按"复制"的约定返回，对象由我们释放。
        Ok(unsafe { CFRetained::from_raw(value) })
    }
}

impl Server for System {
    fn value(&self, element: &AXUIElement, attribute: &CFString) -> AxResult<Value> {
        // SAFETY: `value` 是有效的输出位置，成功时得到一个由调用方释放的对象。
        self.query(element, |value| unsafe { element.copy_attribute_value(attribute, value) })
    }

    fn value_for(&self, element: &AXUIElement, attribute: &CFString, parameter: &CFType) -> AxResult<Value> {
        // SAFETY: 同上；参数的类型不符时目标应用返回错误。
        self.query(element, |value| unsafe { element.copy_parameterized_attribute_value(attribute, parameter, value) })
    }

    fn values(&self, element: &AXUIElement, attributes: &CFArray<CFString>) -> AxResult<CFRetained<CFArray>> {
        let options = AXCopyMultipleAttributeOptions::empty();
        // SAFETY: 属性名都是字符串；输出位置同上。
        self.query(element, |values| unsafe {
            element.copy_multiple_attribute_values(attributes.as_opaque(), options, values)
        })
    }

    fn attribute_names(&self, element: &AXUIElement) -> AxResult<CFRetained<CFArray>> {
        // SAFETY: 输出位置同上。
        self.query(element, |names| unsafe { element.copy_attribute_names(names) })
    }

    fn action_names(&self, element: &AXUIElement) -> AxResult<CFRetained<CFArray>> {
        // SAFETY: 输出位置同上。
        self.query(element, |names| unsafe { element.copy_action_names(names) })
    }

    fn set(&self, element: &AXUIElement, attribute: &CFString, value: &CFType) -> AxResult<()> {
        self.begin(element)?;
        // SAFETY: 不支持的属性、不接受的类型都返回错误。
        check(unsafe { element.set_attribute_value(attribute, value) })
    }

    fn perform(&self, element: &AXUIElement, action: &CFString) -> AxResult<()> {
        self.begin(element)?;
        // SAFETY: 不支持的动作返回错误。
        check(unsafe { element.perform_action(action) })
    }
}

fn check(error: AXError) -> AxResult<()> {
    match error {
        AXError::Success => Ok(()),
        AXError::CannotComplete => Err(AxFailure::Unresponsive),
        AXError::Failure | AXError::IllegalArgument => Err(AxFailure::Broken),
        _ => Err(AxFailure::Unavailable),
    }
}

/// 另一个应用里的一个控件。只是一个句柄：控件消失之后的查询返回 [`AxFailure::Unavailable`]。
#[derive(Clone)]
pub(super) struct Element<'a> {
    server: &'a dyn Server,
    handle: CFRetained<AXUIElement>,
}

/// 同一个控件的不同句柄相等。
impl PartialEq for Element<'_> {
    fn eq(&self, other: &Self) -> bool {
        self.handle == other.handle
    }
}

/// 一次往返里取回的若干属性。
pub(super) struct Attributes<const N: usize>(CFRetained<CFArray<CFString>>);

impl<const N: usize> Attributes<N> {
    pub(super) fn new(names: [&'static str; N]) -> Self {
        Self(CFArray::from_retained_objects(&names.map(CFString::from_static_str)))
    }
}

impl<'a> Element<'a> {
    pub(super) fn application(server: &'a dyn Server, pid: u32) -> Self {
        // 超出范围的进程号不存在，之后的查询自然失败。
        let pid = libc::pid_t::try_from(pid).unwrap_or(-1);
        // SAFETY: 任何进程号都可以；进程不存在时查询返回错误。
        Self { server, handle: unsafe { AXUIElement::new_application(pid) } }
    }

    /// 同一个控件，换一种方式（时限）查询。
    pub(super) fn served_by<'b>(&self, server: &'b dyn Server) -> Element<'b> {
        Element { server, handle: self.handle.clone() }
    }

    pub(super) fn get(&self, attribute: &'static str) -> AxResult<Value> {
        self.server.value(&self.handle, &CFString::from_static_str(attribute))
    }

    pub(super) fn get_for(&self, attribute: &'static str, parameter: &CFType) -> AxResult<Value> {
        self.server.value_for(&self.handle, &CFString::from_static_str(attribute), parameter)
    }

    /// 一次往返取回若干属性，取不到的那几个是 `None`。整树读取的开销主要是往返的次数。
    pub(super) fn get_all<const N: usize>(&self, attributes: &Attributes<N>) -> AxResult<[Option<Value>; N]> {
        let values = objects(&*self.server.values(&self.handle, &attributes.0)?);
        let values: Vec<_> = values.into_iter().map(|value| (!is_placeholder(&value)).then_some(value)).collect();
        values.try_into().map_err(|_| AxFailure::Unavailable)
    }

    /// 元素声明自己支持的属性。
    pub(super) fn attribute_names(&self) -> AxResult<Vec<String>> {
        Ok(strings(&*self.server.attribute_names(&self.handle)?))
    }

    pub(super) fn action_names(&self) -> AxResult<Vec<String>> {
        Ok(strings(&*self.server.action_names(&self.handle)?))
    }

    /// **有副作用**，见 [`Server::set`]。
    pub(super) fn turn_on(&self, attribute: &'static str) -> AxResult<()> {
        self.server.set(&self.handle, &CFString::from_static_str(attribute), CFBoolean::new(true))
    }

    /// **有副作用**，见 [`Server::set`]。
    pub(super) fn perform(&self, action: &'static str) -> AxResult<()> {
        self.server.perform(&self.handle, &CFString::from_static_str(action))
    }

    /// 取回的值是控件时，得到它的句柄。
    pub(super) fn wrap(&self, value: Value) -> Option<Self> {
        Some(Self { server: self.server, handle: value.downcast::<AXUIElement>().ok()? })
    }

    /// 取回的值是一组控件时，得到它们的句柄。数组里不是控件的项跳过。
    pub(super) fn wrap_all(&self, value: &CFType) -> Option<Vec<Self>> {
        let array = value.downcast_ref::<CFArray>()?;
        Some(objects(array).into_iter().filter_map(|item| self.wrap(item)).collect())
    }

    // 下面几个按类型取一个属性。没有这个属性、类型不符时为 `None`（或空），只有没有回应才是错误。

    pub(super) fn text(&self, attribute: &'static str) -> AxResult<Option<String>> {
        Ok(optional(self.get(attribute))?.and_then(|value| text(&value)))
    }

    pub(super) fn element(&self, attribute: &'static str) -> AxResult<Option<Self>> {
        Ok(optional(self.get(attribute))?.and_then(|value| self.wrap(value)))
    }

    pub(super) fn elements(&self, attribute: &'static str) -> AxResult<Vec<Self>> {
        Ok(optional(self.get(attribute))?.and_then(|value| self.wrap_all(&value)).unwrap_or_default())
    }
}

/// 没有这个值不算失败，没有回应才算。
pub(super) fn optional<T>(result: AxResult<T>) -> AxResult<Option<T>> {
    match result {
        Ok(value) => Ok(Some(value)),
        Err(AxFailure::Unavailable | AxFailure::Broken) => Ok(None),
        Err(AxFailure::Unresponsive) => Err(AxFailure::Unresponsive),
    }
}

/// 一次取多个属性时，取不到的那一项由空值或"错误"类型的占位代替。
fn is_placeholder(value: &CFType) -> bool {
    // SAFETY: `value` 是有效的 AXValue。
    let is_error = |value: &AXValue| unsafe { value.r#type() } == AXValueType::AXError;
    value.downcast_ref::<CFNull>().is_some() || value.downcast_ref::<AXValue>().is_some_and(is_error)
}

// MARK: 取值。目标应用可以返回任何类型，类型不符时一律当作没有。

pub(super) fn text(value: &CFType) -> Option<String> {
    value.downcast_ref::<CFString>().map(ToString::to_string)
}

pub(super) fn flag(value: &CFType) -> Option<bool> {
    value.downcast_ref::<CFBoolean>().map(CFBoolean::as_bool)
}

pub(super) fn integer(value: &CFType) -> Option<i64> {
    value.downcast_ref::<CFNumber>()?.as_i64()
}

pub(super) fn range(value: &CFType) -> Option<CFRange> {
    // SAFETY: 类型与种类相符。
    unsafe { unpack(value, AXValueType::CFRange) }
}

pub(super) fn frame(position: &CFType, size: &CFType) -> Option<Rect> {
    // SAFETY: 类型与种类相符。
    let origin = unsafe { unpack::<CGPoint>(position, AXValueType::CGPoint) }?;
    // SAFETY: 同上。
    let size = unsafe { unpack::<CGSize>(size, AXValueType::CGSize) }?;
    Some(Rect::new(origin.x, origin.y, size.width, size.height))
}

fn strings(array: &CFArray) -> Vec<String> {
    objects(array).iter().filter_map(|item| text(item)).collect()
}

fn objects(array: &CFArray) -> Vec<Value> {
    // SAFETY: 辅助功能接口返回的数组只含 CF 对象。
    let array = unsafe { array.cast_unchecked::<CFType>() };
    array.iter().collect()
}

/// # Safety
///
/// `T` 必须是 `kind` 对应的 C 类型。
unsafe fn unpack<T: Copy>(value: &CFType, kind: AXValueType) -> Option<T> {
    let value = value.downcast_ref::<AXValue>()?;
    let mut unpacked = MaybeUninit::<T>::uninit();
    let target = NonNull::from(&mut unpacked).cast::<c_void>();
    // SAFETY: `target` 指向大小足够的 `T`；只有种类相符、写入了值时才返回真。
    unsafe { value.value(kind, target).then(|| unpacked.assume_init()) }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::fake::{self, FakeServer};
    use super::*;

    #[test]
    fn values_of_an_unexpected_type_are_treated_as_missing() {
        assert_eq!(text(&fake::text("标题")).as_deref(), Some("标题"));
        assert_eq!(text(&fake::number(3)), None);
        assert_eq!(flag(&fake::flag(true)), Some(true));
        assert_eq!(flag(&fake::number(1)), None);
        assert_eq!(integer(&fake::number(42)), Some(42));
        assert_eq!(range(&fake::range(4, 2)), Some(CFRange { location: 4, length: 2 }));
        assert_eq!(range(&fake::point(4.0, 2.0)), None);
        assert_eq!(frame(&fake::point(1.0, 2.0), &fake::size(3.0, 4.0)), Some(Rect::new(1.0, 2.0, 3.0, 4.0)));
        assert_eq!(frame(&fake::size(1.0, 2.0), &fake::point(3.0, 4.0)), None);
    }

    #[test]
    fn missing_attributes_of_a_batch_are_none() {
        let server = FakeServer::default();
        let element = server.element(&[("AXRole", fake::text("AXButton")), ("AXEnabled", fake::flag(false))]);
        let [role, title, enabled] = element.get_all(&Attributes::new(["AXRole", "AXTitle", "AXEnabled"])).unwrap();
        assert_eq!(role.and_then(|role| text(&role)).as_deref(), Some("AXButton"));
        assert!(title.is_none());
        assert_eq!(enabled.and_then(|enabled| flag(&enabled)), Some(false));
    }

    /// 应用可以每条都回应、却每条都很慢：过了总的期限，剩下的查询不再发出去。
    #[test]
    fn nothing_is_sent_after_the_deadline() {
        let sent = Cell::new(0);
        let ask = |server: System| {
            // SAFETY: 不向它发送任何消息。
            let element = unsafe { AXUIElement::new_application(-1) };
            server
                .query::<CFType>(&element, |_| {
                    sent.set(sent.get() + 1);
                    AXError::NoValue
                })
                .unwrap_err()
        };
        let server = System::new(Duration::from_millis(250));
        assert_eq!(ask(server), AxFailure::Unavailable);
        assert_eq!(ask(server.with_deadline(Instant::now() + Duration::from_secs(60))), AxFailure::Unavailable);
        assert_eq!(sent.get(), 2);
        assert_eq!(ask(server.with_deadline(Instant::now())), AxFailure::Unresponsive);
        assert_eq!(sent.get(), 2);
    }
}
