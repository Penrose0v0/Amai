//! 内存里的控件树，用真实的 CF 类型、按系统接口的约定回答查询，并记下每一次查询。

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::ffi::c_void;
use std::ptr::NonNull;

use objc2_application_services::{AXError, AXUIElement, AXValue, AXValueType};
use objc2_core_foundation::{
    CFArray, CFBoolean, CFEqual, CFNumber, CFRange, CFRetained, CFString, CFType, CGPoint, CGSize, Type,
};

use super::{AxFailure, AxResult, Element, Server, Value};

type Answer = Box<dyn Fn(&CFType) -> Option<Value>>;

#[derive(Default)]
struct Node {
    attributes: HashMap<String, Value>,
    parameterized: HashMap<String, Answer>,
    actions: Vec<&'static str>,
    is_unresponsive: bool,
    refuses_changes: bool,
}

/// 每个控件用一个不存在的进程号标识：同一个进程号的两个应用元素相等，正好充当控件的句柄。
#[derive(Default)]
pub struct FakeServer {
    nodes: RefCell<HashMap<i32, Node>>,
    queries: RefCell<Vec<(i32, String)>>,
    /// 改变应用状态的调用：设置的属性与执行的动作。
    effects: RefCell<Vec<(i32, String)>>,
    /// 再回答这么多次查询之后不再回应。
    answers_left: Cell<Option<usize>>,
}

/// 系统的进程号不会超过 99999。
const FIRST_ID: i32 = 1_000_000;

impl FakeServer {
    pub fn element(&self, attributes: &[(&str, Value)]) -> Element<'_> {
        let mut nodes = self.nodes.borrow_mut();
        let id = FIRST_ID + i32::try_from(nodes.len()).unwrap();
        let attributes = attributes.iter().map(|(name, value)| ((*name).to_owned(), value.clone())).collect();
        nodes.insert(id, Node { attributes, ..Node::default() });
        // SAFETY: 只当句柄用，不向它发送消息。
        Element { server: self, handle: unsafe { AXUIElement::new_application(id) } }
    }

    /// 有角色与子控件的控件；子控件的 `AXParent` 指回它。
    pub fn container(&self, role: &str, children: &[&Element]) -> Element<'_> {
        let container = self.element(&[("AXRole", text(role)), ("AXChildren", elements(children))]);
        for child in children {
            self.set(child, "AXParent", handle(&container));
        }
        container
    }

    pub fn set(&self, element: &Element, attribute: &str, value: Value) {
        self.node(element, |node| node.attributes.insert(attribute.to_owned(), value));
    }

    pub fn answer(&self, element: &Element, attribute: &str, answer: impl Fn(&CFType) -> Option<Value> + 'static) {
        self.node(element, |node| node.parameterized.insert(attribute.to_owned(), Box::new(answer)));
    }

    pub fn set_actions(&self, element: &Element, actions: &[&'static str]) {
        self.node(element, |node| node.actions = actions.to_vec());
    }

    pub fn stop_responding(&self, element: &Element) {
        self.node(element, |node| node.is_unresponsive = true);
    }

    /// 不认识要设置的属性。
    pub fn refuse_changes(&self, element: &Element) {
        self.node(element, |node| node.refuses_changes = true);
    }

    pub fn stop_responding_after(&self, queries: usize) {
        self.answers_left.set(Some(queries));
    }

    /// 向这个控件问过的属性，按先后。
    pub fn queries(&self, element: &Element) -> Vec<String> {
        select(&self.queries.borrow(), element)
    }

    pub fn query_count(&self) -> usize {
        self.queries.borrow().len()
    }

    pub fn effects(&self, element: &Element) -> Vec<String> {
        select(&self.effects.borrow(), element)
    }

    pub fn has_effects(&self) -> bool {
        !self.effects.borrow().is_empty()
    }

    fn node<R>(&self, element: &Element, change: impl FnOnce(&mut Node) -> R) -> R {
        change(self.nodes.borrow_mut().get_mut(&id(&element.handle)).expect("a node of this server"))
    }

    fn ask<R>(&self, element: &AXUIElement, what: &str, answer: impl FnOnce(&Node) -> Option<R>) -> AxResult<R> {
        self.queries.borrow_mut().push((id(element), what.to_owned()));
        if let Some(left) = self.answers_left.get() {
            let left = left.checked_sub(1).ok_or(AxFailure::Unresponsive)?;
            self.answers_left.set(Some(left));
        }
        let nodes = self.nodes.borrow();
        let node = nodes.get(&id(element)).ok_or(AxFailure::Unavailable)?;
        if node.is_unresponsive {
            return Err(AxFailure::Unresponsive);
        }
        answer(node).ok_or(AxFailure::Unavailable)
    }
}

impl Server for FakeServer {
    fn value(&self, element: &AXUIElement, attribute: &CFString) -> AxResult<Value> {
        let attribute = attribute.to_string();
        self.ask(element, &attribute, |node| node.attributes.get(&attribute).cloned())
    }

    fn value_for(&self, element: &AXUIElement, attribute: &CFString, parameter: &CFType) -> AxResult<Value> {
        let attribute = attribute.to_string();
        self.ask(element, &attribute, |node| node.parameterized.get(&attribute)?(parameter))
    }

    fn values(&self, element: &AXUIElement, attributes: &CFArray<CFString>) -> AxResult<CFRetained<CFArray>> {
        let names: Vec<_> = attributes.iter().map(|name| name.to_string()).collect();
        self.ask(element, &names.join(","), |node| {
            Some(array(names.iter().map(|name| node.attributes.get(name).cloned().unwrap_or_else(placeholder))))
        })
    }

    fn attribute_names(&self, element: &AXUIElement) -> AxResult<CFRetained<CFArray>> {
        self.ask(element, "(attributes)", |node| Some(array(node.attributes.keys().map(|name| text(name)))))
    }

    fn action_names(&self, element: &AXUIElement) -> AxResult<CFRetained<CFArray>> {
        self.ask(element, "(actions)", |node| Some(array(node.actions.iter().map(|name| text(name)))))
    }

    fn set(&self, element: &AXUIElement, attribute: &CFString, value: &CFType) -> AxResult<()> {
        assert!(CFEqual(Some(value), Some(CFBoolean::new(true))), "only switches are turned on");
        self.effects.borrow_mut().push((id(element), attribute.to_string()));
        self.ask(element, "(set)", |node| (!node.refuses_changes).then_some(()))
    }

    fn perform(&self, element: &AXUIElement, action: &CFString) -> AxResult<()> {
        self.effects.borrow_mut().push((id(element), action.to_string()));
        self.ask(element, "(perform)", |node| node.actions.contains(&&*action.to_string()).then_some(()))
    }
}

fn id(element: &AXUIElement) -> i32 {
    let mut pid = 0;
    // SAFETY: `pid` 是有效的输出位置；只读取句柄里的进程号，不发送消息。
    assert_eq!(unsafe { element.pid(NonNull::from(&mut pid)) }, AXError::Success);
    pid
}

/// 应用元素用它冒充的进程号查找。
pub fn pid(element: &Element) -> u32 {
    u32::try_from(id(&element.handle)).unwrap()
}

fn select(entries: &[(i32, String)], element: &Element) -> Vec<String> {
    let id = id(&element.handle);
    entries.iter().filter(|(other, _)| *other == id).map(|(_, what)| what.clone()).collect()
}

// MARK: 值

pub fn text(text: &str) -> Value {
    CFString::from_str(text).into()
}

pub fn flag(flag: bool) -> Value {
    CFBoolean::new(flag).retain().into()
}

pub fn number(number: i64) -> Value {
    CFNumber::new_i64(number).into()
}

pub fn range(location: isize, length: isize) -> Value {
    pack(AXValueType::CFRange, CFRange { location, length })
}

pub fn point(x: f64, y: f64) -> Value {
    pack(AXValueType::CGPoint, CGPoint::new(x, y))
}

pub fn size(width: f64, height: f64) -> Value {
    pack(AXValueType::CGSize, CGSize::new(width, height))
}

pub fn handle(element: &Element) -> Value {
    element.handle.clone().into()
}

pub fn elements(elements: &[&Element]) -> Value {
    array(elements.iter().map(|element| handle(element))).into()
}

/// 系统在取不到某个属性时放进数组里的占位。
fn placeholder() -> Value {
    pack(AXValueType::AXError, AXError::AttributeUnsupported)
}

fn array(values: impl Iterator<Item = Value>) -> CFRetained<CFArray> {
    let values: Vec<_> = values.collect();
    CFArray::from_retained_objects(&values).as_opaque().retain()
}

fn pack<T>(kind: AXValueType, value: T) -> Value {
    // SAFETY: 每个调用处的 `T` 都是 `kind` 对应的 C 类型；内容会被复制。
    let packed = unsafe { AXValue::new(kind, NonNull::from(&value).cast::<c_void>()) };
    packed.expect("a value of a known type").into()
}
