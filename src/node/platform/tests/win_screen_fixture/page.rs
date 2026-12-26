//! 合成的文字画面，由系统自己的文字渲染画出来。不需要桌面。

use amai_node_core::image::PixelImage;
use windows::Win32::Foundation::{COLORREF, RECT};
use windows::Win32::Graphics::Gdi::{
    BITMAPINFO, BITMAPINFOHEADER, CLEARTYPE_QUALITY, CLIP_DEFAULT_PRECIS, CreateCompatibleDC, CreateDIBSection,
    CreateFontW, CreateSolidBrush, DEFAULT_CHARSET, DIB_RGB_COLORS, DT_NOPREFIX, DT_SINGLELINE, DeleteDC, DeleteObject,
    DrawTextW, FW_NORMAL, FillRect, GdiFlush, OUT_DEFAULT_PRECIS, SelectObject, SetBkMode, SetTextColor, TRANSPARENT,
};
use windows::core::HSTRING;

/// 一行的字体与内容。
const LINES: [(&str, &str); 8] = [
    ("Segoe UI", "Quarterly review of the ambient capture pipeline"),
    ("Microsoft YaHei UI", "今天下午三点讨论季度预算与 Hub 的部署计划"),
    ("Yu Gothic UI", "来週の打ち合わせは会議室で行います"),
    ("Consolas", "let total = items.iter().map(|item| item.price).sum();"),
    ("Segoe UI", "Invoice 2026-12-27  Amount 1,250.75 USD"),
    ("Microsoft YaHei UI", "合计 3,480.00 元，已付 1,200.00 元"),
    ("Consolas", "$ cargo test -p amai-node-platform --lib"),
    ("Segoe UI", "Meeting notes: retention, backlog, release dates"),
];

/// 第 `index` 张：行的次序、字号与深浅随它变化，24 张各不相同。
pub fn render(index: usize, width: u32, height: u32) -> PixelImage {
    render_rows(index, width, height, usize::MAX)
}

/// 第 `index` 张，只写了最前面 `rows` 行。
pub fn render_rows(index: usize, width: u32, height: u32, rows: usize) -> PixelImage {
    let is_dark = index % 2 == 1;
    let (paper, ink) = if is_dark { (0x1e_1e1e, 0xd4_d4d4) } else { (0xff_ffff, 0x20_2020) };
    let (columns, lines) = (width as i32, height as i32);
    // SAFETY: 设备上下文、位图、画刷与字体都在这里创建，用完各释放一次；位图是自上而下、每像素 4 字节，
    // 画完（`GdiFlush`）之后读取的字节数等于它的大小。
    unsafe {
        let context = CreateCompatibleDC(None);
        let header = BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: columns,
            biHeight: -lines,
            biPlanes: 1,
            biBitCount: 32,
            ..Default::default()
        };
        let info = BITMAPINFO { bmiHeader: header, ..Default::default() };
        let mut bits = std::ptr::null_mut();
        let bitmap = CreateDIBSection(Some(context), &info, DIB_RGB_COLORS, &mut bits, None, 0).unwrap();
        let previous = SelectObject(context, bitmap.into());
        let brush = CreateSolidBrush(COLORREF(paper));
        FillRect(context, &RECT { left: 0, top: 0, right: columns, bottom: lines }, brush);
        let _ = DeleteObject(brush.into());
        SetBkMode(context, TRANSPARENT);
        SetTextColor(context, COLORREF(ink));
        let mut top = 12;
        for row in 0..rows {
            let size = [14, 16, 20][(index + row) % 3];
            if top + size * 2 > lines {
                break;
            }
            let (face, text) = LINES[(index + row) % LINES.len()];
            let font = CreateFontW(
                -size,
                0,
                0,
                0,
                FW_NORMAL.0 as i32,
                0,
                0,
                0,
                DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS,
                CLIP_DEFAULT_PRECIS,
                CLEARTYPE_QUALITY,
                0,
                &HSTRING::from(face),
            );
            let other = SelectObject(context, font.into());
            let mut text: Vec<u16> = text.encode_utf16().collect();
            let mut area = RECT { left: 16, top, right: columns, bottom: lines };
            DrawTextW(context, &mut text, &mut area, DT_SINGLELINE | DT_NOPREFIX);
            SelectObject(context, other);
            let _ = DeleteObject(font.into());
            top += size * 2;
        }
        let _ = GdiFlush();
        let pixels = std::slice::from_raw_parts(bits.cast::<u8>(), (width * height * 4) as usize).to_vec();
        SelectObject(context, previous);
        let _ = DeleteObject(bitmap.into());
        let _ = DeleteDC(context);
        PixelImage::from_bgra(width, height, width as usize * 4, pixels).unwrap()
    }
}
