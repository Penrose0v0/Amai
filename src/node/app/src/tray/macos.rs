//! 菜单栏图标：模板图像，颜色由系统按菜单栏的深浅决定；有新版本时染成蓝色。

use block2::RcBlock;
use objc2::rc::Retained;
use objc2::runtime::Bool;
use objc2::{AnyThread, MainThreadMarker};
use objc2_app_kit::{NSBitmapImageRep, NSColor, NSCompositingOperation, NSImage, NSRectFillUsingOperation};
use objc2_foundation::{NSData, NSRect, NSSize, NSString, ns_string};
use tauri::tray::TrayIcon;

use super::model::Icon;

/// 图标的边长（点）。
const SIDE: f64 = 18.0;

/// 图标的颜色由系统决定，没有要跟着变的。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Look;

impl Look {
    pub fn current() -> Self {
        Self
    }
}

/// 菜单开着的时候图标是选中的样子。此时换掉菜单，旧的一份释放时会把它关掉。
pub(super) fn is_menu_open(tray: &TrayIcon) -> bool {
    let is_open = tray.with_inner_tray_icon(|tray| {
        let main = MainThreadMarker::new().expect("the tray icon lives on the main thread");
        tray.ns_status_item().and_then(|item| item.button(main)).is_some_and(|button| button.isHighlighted())
    });
    is_open.unwrap_or_default()
}

pub(super) fn set_icon(tray: &TrayIcon, look: super::Look, description: String) -> tauri::Result<()> {
    tray.with_inner_tray_icon(move |tray| {
        let main = MainThreadMarker::new().expect("the tray icon lives on the main thread");
        let Some(button) = tray.ns_status_item().and_then(|item| item.button(main)) else { return };
        let Some(image) = image(look) else {
            tracing::error!("the menu bar icon could not be made");
            return;
        };
        image.setAccessibilityDescription(Some(&NSString::from_str(&description)));
        button.setImage(Some(&image));
    })
}

fn image(look: super::Look) -> Option<Retained<NSImage>> {
    let shape = shape(look.icon)?;
    if !look.has_update {
        shape.setTemplate(true);
        return Some(shape);
    }
    let draw = RcBlock::new(move |bounds: NSRect| {
        shape.drawInRect(bounds);
        NSColor::systemBlueColor().set();
        NSRectFillUsingOperation(bounds, NSCompositingOperation::SourceAtop);
        Bool::YES
    });
    Some(NSImage::imageWithSize_flipped_drawingHandler(NSSize::new(SIDE, SIDE), false, &draw))
}

fn shape(icon: Icon) -> Option<Retained<NSImage>> {
    let pixels: [&[u8]; 2] = match icon {
        Icon::Recording => {
            [include_bytes!("../../icons/tray/recording.png"), include_bytes!("../../icons/tray/recording@2x.png")]
        }
        Icon::Paused => {
            [include_bytes!("../../icons/tray/paused.png"), include_bytes!("../../icons/tray/paused@2x.png")]
        }
        // 系统的警告符号，跟随系统的样子。
        Icon::Warning => {
            return NSImage::imageWithSystemSymbolName_accessibilityDescription(
                ns_string!("exclamationmark.triangle"),
                None,
            );
        }
    };
    let size = NSSize::new(SIDE, SIDE);
    let image = NSImage::initWithSize(NSImage::alloc(), size);
    // 两种像素密度各有一张：普通显示器上不用从大图缩小，边缘才清楚。
    for png in pixels {
        let representation = NSBitmapImageRep::imageRepWithData(&NSData::with_bytes(png))?;
        representation.setSize(size);
        image.addRepresentation(&representation);
    }
    Some(image)
}
