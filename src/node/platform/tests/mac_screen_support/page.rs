//! 合成画面：已知的文字与色块。窗口（`examples/mac_screen_stage.rs`）与离屏位图用同一段绘制代码。

use objc2::rc::autoreleasepool;
use objc2::runtime::AnyObject;
use objc2_app_kit::{
    NSColor, NSFont, NSFontAttributeName, NSForegroundColorAttributeName, NSGraphicsContext, NSRectFill,
    NSStringDrawing,
};
use objc2_core_foundation::{CGPoint, CGRect, CGSize};
use objc2_core_graphics::{
    CGBitmapContextCreate, CGColorSpace, CGContext, CGImageAlphaInfo, CGImageByteOrderInfo, kCGColorSpaceSRGB,
};
use objc2_foundation::{NSDictionary, NSString};

use amai_node_core::image::PixelImage;

/// 页面的尺寸（点）。
pub const WIDTH: f64 = 760.0;
pub const HEIGHT: f64 = 560.0;

/// 页面底部一排色块：位置与 sRGB 颜色。
pub const BLOCKS: [([f64; 4], [u8; 3]); 4] = [
    ([20.0, 480.0, 120.0, 60.0], [220, 40, 40]),
    ([160.0, 480.0, 120.0, 60.0], [30, 160, 70]),
    ([300.0, 480.0, 120.0, 60.0], [40, 80, 210]),
    ([440.0, 480.0, 120.0, 60.0], [245, 200, 40]),
];

pub struct Line {
    pub text: String,
    pub x: f64,
    pub y: f64,
    pub size: f64,
}

/// 第 `index` 页的文字：中文、英文、日文、数字与两栏的一行。`index` 不同则内容不同。
pub fn lines(index: usize) -> Vec<Line> {
    const TOPICS: [&str; 5] = ["季度预算", "实验记录", "旅行计划", "课程笔记", "发布清单"];
    let topic = TOPICS[index % TOPICS.len()];
    let line = |row: usize, text: String| Line { text, x: 24.0, y: 24.0 + row as f64 * 34.0, size: 15.0 };
    let mut lines = vec![
        Line { text: format!("{topic}（第 {} 版）", index + 1), x: 24.0, y: 16.0, size: 22.0 },
        line(1, "本周完成了接口评审，剩余三项待确认。".into()),
        line(2, "会議は木曜日の午後三時に変更されました。".into()),
        line(3, "The migration finished without data loss.".into()),
        line(4, format!("Invoice total: 1,{:03}.75 USD", 250 + index % 700)),
        line(5, "请在周五之前把修改后的文档发给王老师。".into()),
        line(6, "カメラとキーボードを注文する予定です。".into()),
        line(7, format!("Build {} passed in 42 seconds", 1000 + index)),
        line(8, "混合 mixed 混在 テキスト line".into()),
    ];
    lines.push(Line { text: "左栏：待办事项".into(), x: 24.0, y: 360.0, size: 15.0 });
    lines.push(Line { text: "Right column: done".into(), x: 400.0, y: 360.0, size: 15.0 });
    lines.push(Line {
        text: "小字：窗口标题与菜单栏的字号约为十二磅。".into(), x: 24.0, y: 400.0, size: 12.0
    });
    lines
}

/// 画到当前的 `NSGraphicsContext`（y 向下）。
pub fn draw(index: usize) {
    fill([0.0, 0.0, WIDTH, HEIGHT], [255, 255, 255]);
    for (rect, color) in BLOCKS {
        fill(rect, color);
    }
    for line in lines(index) {
        let font = NSFont::systemFontOfSize(line.size);
        let color = NSColor::colorWithSRGBRed_green_blue_alpha(0.08, 0.08, 0.08, 1.0);
        // SAFETY: 系统的常量；两个键对应的值类型正确。
        let attributes = unsafe {
            NSDictionary::from_slices::<NSString>(
                &[NSFontAttributeName, NSForegroundColorAttributeName],
                &[&*font as &AnyObject, &*color as &AnyObject],
            )
        };
        // SAFETY: 属性字典的键值类型同上。
        unsafe {
            NSString::from_str(&line.text)
                .drawAtPoint_withAttributes(CGPoint { x: line.x, y: line.y }, Some(&attributes));
        }
    }
}

pub fn fill([x, y, width, height]: [f64; 4], [r, g, b]: [u8; 3]) {
    let part = |value: u8| f64::from(value) / 255.0;
    NSColor::colorWithSRGBRed_green_blue_alpha(part(r), part(g), part(b), 1.0).setFill();
    NSRectFill(CGRect { origin: CGPoint { x, y }, size: CGSize { width, height } });
}

/// 不经屏幕，直接画成图像。`scale` 是每点的像素数。
pub fn render(index: usize, scale: f64) -> PixelImage {
    render_with(WIDTH, HEIGHT, scale, || draw(index))
}

/// 白底画布上的任意内容（坐标是点，y 向下）。
pub fn render_with(width: f64, height: f64, scale: f64, content: impl FnOnce()) -> PixelImage {
    let (pixel_width, pixel_height) = ((width * scale) as usize, (height * scale) as usize);
    let stride = pixel_width * 4;
    let mut pixels = vec![255u8; stride * pixel_height];
    autoreleasepool(|_| {
        // SAFETY: 系统的常量。
        let space = CGColorSpace::with_name(Some(unsafe { kCGColorSpaceSRGB })).expect("sRGB");
        // SAFETY: `pixels` 比上下文活得长，尺寸与行宽相符。
        let context = unsafe {
            CGBitmapContextCreate(
                pixels.as_mut_ptr().cast(),
                pixel_width,
                pixel_height,
                8,
                stride,
                Some(&space),
                CGImageAlphaInfo::NoneSkipFirst.0 | CGImageByteOrderInfo::Order32Little.0,
            )
        }
        .expect("bitmap context");
        // 原点移到左上、y 向下，与窗口里翻转过的视图一致。
        CGContext::translate_ctm(Some(&context), 0.0, pixel_height as f64);
        CGContext::scale_ctm(Some(&context), scale, -scale);
        let graphics = NSGraphicsContext::graphicsContextWithCGContext_flipped(&context, true);
        NSGraphicsContext::saveGraphicsState_class();
        NSGraphicsContext::setCurrentContext(Some(&graphics));
        fill([0.0, 0.0, width, height], [255, 255, 255]);
        content();
        graphics.flushGraphics();
        NSGraphicsContext::restoreGraphicsState_class();
    });
    PixelImage::from_bgra(pixel_width as u32, pixel_height as u32, stride, pixels).expect("matching size")
}
