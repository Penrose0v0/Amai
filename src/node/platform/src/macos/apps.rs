//! 这台 Mac 上安装的应用：显示名与图标。只查本机，不联网。
//!
//! 显示名用哪种语言由系统按**宿主应用包**声明的语言（`CFBundleLocalizations`）与用户的语言偏好决定；
//! 没有声明时（命令行程序）总是英文。

use std::collections::VecDeque;
use std::sync::{Mutex, PoisonError};

use amai_node_core::platform::{AppCatalog, AppInfo};
use bytes::Bytes;
use objc2::rc::autoreleasepool;
use objc2_app_kit::{NSImage, NSWorkspace};
use objc2_core_foundation::{CFMutableData, CFRetained, CFString, CGPoint, CGRect, CGSize};
use objc2_core_graphics::{
    CGBitmapContextCreate, CGBitmapContextCreateImage, CGColorSpace, CGContext, CGImage, CGImageAlphaInfo,
    CGInterpolationQuality, kCGColorSpaceSRGB,
};
use objc2_foundation::{NSFileManager, NSString};
use objc2_image_io::CGImageDestination;

/// 图标的边长上限（像素）。界面用不到更大的，记住的图标也不会因此占用太多内存。
const MAX_ICON_SIZE: u32 = 256;
/// 记住的应用个数。图标每个几 KB，画一次要几毫秒；时间线上常见的应用远少于这个数。
const CACHE_CAPACITY: usize = 256;

#[derive(Debug, Default)]
pub struct SystemAppCatalog {
    /// 最近用过的在后面。
    cache: Mutex<VecDeque<Entry>>,
}

#[derive(Debug)]
struct Entry {
    app_id: String,
    icon_size: u32,
    info: AppInfo,
}

impl AppCatalog for SystemAppCatalog {
    /// 没有安装的不记：查一次很快，之后装上了就能找到。
    fn info(&self, app_id: &str, icon_size: u32) -> Option<AppInfo> {
        let icon_size = icon_size.min(MAX_ICON_SIZE);
        if let Some(info) = self.cached(app_id, icon_size) {
            return Some(info);
        }
        let info = autoreleasepool(|_| look_up(app_id, icon_size))?;
        let mut cache = self.cache.lock().unwrap_or_else(PoisonError::into_inner);
        if cache.len() >= CACHE_CAPACITY {
            cache.pop_front();
        }
        cache.push_back(Entry { app_id: app_id.to_owned(), icon_size, info: info.clone() });
        Some(info)
    }
}

impl SystemAppCatalog {
    fn cached(&self, app_id: &str, icon_size: u32) -> Option<AppInfo> {
        let mut cache = self.cache.lock().unwrap_or_else(PoisonError::into_inner);
        let index = cache.iter().position(|entry| entry.icon_size == icon_size && entry.app_id == app_id)?;
        let entry = cache.remove(index)?;
        let info = entry.info.clone();
        cache.push_back(entry);
        Some(info)
    }
}

fn look_up(app_id: &str, icon_size: u32) -> Option<AppInfo> {
    let workspace = NSWorkspace::sharedWorkspace();
    let path = workspace.URLForApplicationWithBundleIdentifier(&NSString::from_str(app_id))?.path()?;
    // 用户在访达里打开了"显示所有文件扩展名"时，显示名带着 `.app`。
    let name = NSFileManager::defaultManager().displayNameAtPath(&path).to_string();
    let name = name.strip_suffix(".app").unwrap_or(&name).to_owned();
    if icon_size == 0 {
        return Some(AppInfo { name, icon: None });
    }
    let icon = icon_png(&workspace.iconForFile(&path), icon_size);
    if icon.is_none() {
        tracing::warn!("an application icon could not be rendered");
    }
    Some(AppInfo { name, icon })
}

fn icon_png(icon: &NSImage, size: u32) -> Option<Bytes> {
    let side = f64::from(size);
    let mut bounds = CGRect::new(CGPoint::new(0.0, 0.0), CGSize::new(side, side));
    // SAFETY: `bounds` 在调用期间有效；没有传绘图环境与提示。
    let image = unsafe { icon.CGImageForProposedRect_context_hints(&raw mut bounds, None, None) }?;
    png(&*scaled(&image, size)?)
}

/// 画成边长恰好为 `size` 的方图。系统给出的是最接近的一档，尺寸不一定相同。
fn scaled(image: &CGImage, size: u32) -> Option<CFRetained<CGImage>> {
    // SAFETY: 读取系统提供的常量。
    let space = CGColorSpace::with_name(Some(unsafe { kCGColorSpaceSRGB }))?;
    // SAFETY: 数据指针为空，内存由系统分配；每像素 4 字节的预乘 RGBA 是支持的格式。
    let context = unsafe {
        CGBitmapContextCreate(
            std::ptr::null_mut(),
            size as usize,
            size as usize,
            8,
            size as usize * 4,
            Some(&space),
            CGImageAlphaInfo::PremultipliedLast.0,
        )
    }?;
    CGContext::set_interpolation_quality(Some(&context), CGInterpolationQuality::High);
    let bounds = CGRect::new(CGPoint::new(0.0, 0.0), CGSize::new(f64::from(size), f64::from(size)));
    CGContext::draw_image(Some(&context), bounds, Some(image));
    CGBitmapContextCreateImage(Some(&context))
}

fn png(image: &CGImage) -> Option<Bytes> {
    let data = CFMutableData::new(None, 0)?;
    let kind = CFString::from_static_str("public.png");
    // SAFETY: `data` 可写，比 `destination` 活得久；图像与选项的类型正确。
    let is_written = unsafe {
        let destination = CGImageDestination::with_data(&data, &kind, 1, None)?;
        destination.add_image(image, None);
        destination.finalize()
    };
    is_written.then(|| Bytes::from(data.to_vec()))
}
