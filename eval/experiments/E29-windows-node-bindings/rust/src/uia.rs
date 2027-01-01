//! UI Automation：一次缓存请求取回整棵子树（跨进程只往返一次），带连接与事务时限。
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::*;
use windows::Win32::UI::Accessibility::*;
use windows::core::*;

pub struct Reader {
    automation: IUIAutomation2,
}

pub struct Tree {
    pub nodes: usize,
    pub text: String,
}

impl Reader {
    pub fn new(timeout_ms: u32) -> Result<Self> {
        unsafe {
            let automation: IUIAutomation2 = CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)?;
            automation.SetConnectionTimeout(timeout_ms)?;
            automation.SetTransactionTimeout(timeout_ms)?;
            Ok(Self { automation })
        }
    }

    pub fn read(&self, hwnd: HWND, budget: usize) -> Result<Tree> {
        unsafe {
            let request = self.automation.CreateCacheRequest()?;
            for property in [UIA_NamePropertyId, UIA_ControlTypePropertyId, UIA_BoundingRectanglePropertyId, UIA_IsPasswordPropertyId, UIA_ValueValuePropertyId] {
                request.AddProperty(property)?;
            }
            request.SetTreeScope(TreeScope_Subtree)?;
            let root = self.automation.ElementFromHandleBuildCache(hwnd, &request)?;
            let mut tree = Tree { nodes: 0, text: String::new() };
            let mut stack = vec![root];
            while let Some(element) = stack.pop() {
                tree.nodes += 1;
                if tree.nodes >= budget {
                    break;
                }
                if !element.CachedIsPassword()?.as_bool() {
                    let name = String::from_utf16_lossy(&element.CachedName()?);
                    let value = element.GetCachedPropertyValue(UIA_ValueValuePropertyId).and_then(|v| BSTR::try_from(&v)).map(|s| String::from_utf16_lossy(&s)).unwrap_or_default();
                    for s in [name, value] {
                        if !s.is_empty() {
                            tree.text += &s;
                            tree.text.push('\n');
                        }
                    }
                }
                let _ = (element.CachedControlType()?, element.CachedBoundingRectangle()?);
                if let Ok(children) = element.GetCachedChildren() {
                    for i in (0..children.Length()?).rev() {
                        stack.push(children.GetElement(i)?);
                    }
                }
            }
            Ok(tree)
        }
    }
}
