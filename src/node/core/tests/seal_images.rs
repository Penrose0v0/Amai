//! 图像的永久脱敏：凭据所在的行与密码框涂黑、与窗口对齐、做不成就不保存。

mod seal_fixtures;

use std::sync::Arc;

use amai_node_core::capture::{
    AccessibilityExtraction, AxNode, AxSnapshot, AxTruncation, CapturedImage, CapturedSurface, OcrLine, OcrResult,
    SurfaceScope, TextExtraction,
};
use amai_node_core::geometry::{Rect, UnitRect};
use amai_node_core::image::PixelImage;
use amai_node_core::platform::{EncodeError, ImageEncoder};
use amai_node_core::rules::PrivacyRules;
use amai_node_core::seal::{IMAGE_REDACTION_VERSION, ImageSource, Sealer};
use amai_node_core::sealed::{EncodedImage, ImageFormat, ImageRedactionState, ImageWithheldReason, SealedImage};
use bytes::Bytes;
use seal_fixtures::*;
use sha2::{Digest, Sha256};

const GRAY: [u8; 3] = [150, 150, 150];

fn gray(width: u32, height: u32) -> PixelImage {
    PixelImage::filled(width, height, GRAY)
}

/// 密钥在窗口高度的 0.40–0.45 处，其余是普通文字。
fn text_with_a_key() -> OcrResult {
    OcrResult { lines: vec![line("main.swift", 0.1), line(&format!("export KEY={SECRET}"), 0.4), line("完成", 0.7)] }
}

fn seal(surface: &CapturedSurface) -> SealedImage {
    sealer().seal_image(&ImageSource::of(surface).expect("an image to seal"))
}

fn encoded(surface: &CapturedSurface) -> EncodedImage {
    match seal(surface) {
        SealedImage::Encoded(image) => image,
        SealedImage::Withheld(reason) => panic!("withheld: {reason:?}"),
    }
}

/// 一个窗口，画面铺满它（一单位一像素）。
fn whole(text: OcrResult) -> CapturedSurface {
    pictured(window(TextExtraction::Fresh(text)), &gray(400, 300), FRAME)
}

fn with_fields(mut surface: CapturedSurface, fields: Vec<Rect>) -> CapturedSurface {
    surface.accessibility =
        AccessibilityExtraction::Fresh(AxSnapshot { secure_field_frames: fields, ..Default::default() });
    surface
}

fn is_black(pixel: [u8; 3]) -> bool {
    pixel == [0, 0, 0]
}

fn is_gray(pixel: [u8; 3]) -> bool {
    pixel.iter().all(|value| value.abs_diff(GRAY[0]) <= 2)
}

// MARK: 该涂黑的涂黑，其余不动

#[test]
fn credential_lines_and_password_fields_are_blacked_out() {
    // 密码框在窗口高度的 0.833–0.9 处。
    let field = Rect::new(100.0, 350.0, 200.0, 20.0);
    let image = encoded(&with_fields(whole(text_with_a_key()), vec![field]));
    let about = image.describe();
    assert_eq!((about.width, about.height), (400, 300));
    assert_eq!((about.redaction_state, about.redaction_regions), (ImageRedactionState::Masked, 2));
    assert_eq!(about.redaction_version, IMAGE_REDACTION_VERSION);
    assert_eq!(about.sha256, hex::encode(Sha256::digest(image.data())));
    assert_eq!(about.pixel_digest.len(), 32);

    // 整行涂黑，四角都算在内，还往外多遮一点。
    for (x, y) in [(40, 120), (359, 120), (40, 134), (359, 134), (38, 118), (361, 136), (0, 250), (199, 269)] {
        assert!(is_black(pixel(&image, x, y)), "({x}, {y})");
    }
    for (x, y) in [(200, 40), (200, 112), (200, 142), (30, 127), (370, 127), (200, 220), (206, 260), (100, 244)] {
        assert!(is_gray(pixel(&image, x, y)), "({x}, {y}) {:?}", pixel(&image, x, y));
    }
}

#[test]
fn an_image_with_nothing_to_hide_is_kept_as_it_is() {
    let surface = whole(OcrResult { lines: vec![line("普通的一行", 0.1), line("password: hunter2", 0.4)] });
    let image = encoded(&surface);
    let about = image.describe();
    // L4 的行不在这里涂黑：图像照常保存，由 Hub 在读取时按访问主体遮挡。
    assert_eq!((about.redaction_state, about.redaction_regions), (ImageRedactionState::NoneNeeded, 0));
    assert!((0..300).step_by(7).all(|y| is_gray(pixel(&image, 200, y))));
}

/// 折行的密钥连同下一行；前缀被读错、规则认不出的也遮。
#[test]
fn the_wider_image_rules_apply() {
    let wrapped = OcrResult {
        lines: vec![line("sk-ant-api03-AbCdEfGh1234567890abcd", 0.1), line("XyZ9876543210", 0.2), line("普通", 0.4)],
    };
    let image = encoded(&whole(wrapped));
    assert!(is_black(pixel(&image, 200, 37)) && is_black(pixel(&image, 200, 67)) && is_gray(pixel(&image, 200, 127)));
    let misread = OcrResult { lines: vec![line("token 5k-ant QwErTy12AsDf34ZxCv56UiOp78", 0.1)] };
    assert!(is_black(pixel(&encoded(&whole(misread)), 200, 37)));
    let connection = "mongodbtsrv://admin:11kDYNJyoy8Npfnwedb.example.internal:5432/app";
    let image = encoded(&whole(OcrResult { lines: vec![line(connection, 0.1), line("普通", 0.4)] }));
    assert!(is_black(pixel(&image, 200, 37)) && is_gray(pixel(&image, 200, 127)));
    // 只露出后半截的，凭控件树里完整的那一份认出来。
    let mut tail = whole(OcrResult { lines: vec![line("…34ZxCv56UiOp78", 0.1), line("普通", 0.4)] });
    assert!(is_gray(pixel(&encoded(&tail), 200, 37)));
    let field = node("AXTextField", Some("sk-ant-api03-QwErTy12AsDf34ZxCv56UiOp78"), 20.0);
    tail.accessibility = snapshot(vec![AxNode { frame: None, ..field }]);
    let image = encoded(&tail);
    assert!(is_black(pixel(&image, 200, 37)) && is_gray(pixel(&image, 200, 127)));
    // 这一次没有读到树，而以前在里面见过。
    tail.known_secrets = tail.accessibility.snapshot().unwrap().secrets();
    tail.accessibility = AccessibilityExtraction::Skipped("budget".into());
    assert!(is_black(pixel(&encoded(&tail), 200, 37)));
}

/// 涂黑在缩小之前：缩小会把相邻的像素混在一起，边缘不能留下一点原来的内容。
#[test]
fn nothing_of_the_hidden_pixels_survives_downscaling() {
    let (width, height) = (1600, 1200);
    let mut pixels = gray(width, height).bytes().to_vec();
    // 密钥那一行是纯红的。
    for y in 480..540 {
        for x in 160..1440 {
            let at = (y * width as usize + x) * 4;
            pixels[at..at + 3].copy_from_slice(&[0, 0, 255]);
        }
    }
    let picture = PixelImage::from_bgra(width, height, width as usize * 4, pixels).unwrap();
    let mut surface = pictured(window(TextExtraction::Fresh(text_with_a_key())), &picture, FRAME);
    surface.image.as_mut().unwrap().display_pixel_height = 2160;
    let image = encoded(&surface);
    // 整块显示器缩到 1080 高时的比例。
    assert_eq!((image.describe().width, image.describe().height), (800, 600));
    for y in 0..600 {
        for x in 0..800 {
            let [b, g, r] = pixel(&image, x, y);
            assert!(r.abs_diff(g) <= 6 && r.abs_diff(b) <= 6, "({x}, {y}) is {r}, {g}, {b}");
        }
    }
    assert!((0..80).all(|x| is_black(pixel(&image, x * 8 + 80, 255))));
}

// MARK: 与窗口对齐

/// 内容块的坐标相对窗口的完整范围，图像也必须是：Hub 读图时按这些坐标遮挡。
#[test]
fn a_partly_visible_window_is_placed_on_a_canvas_of_the_whole_window() {
    // 只有右下的四分之一露在屏幕上，一单位两像素。
    let shown = Rect::new(300.0, 250.0, 200.0, 150.0);
    let key = OcrLine { bounds: Some(UnitRect::new(0.6, 0.8, 0.3, 0.05)), ..line(SECRET, 0.0) };
    let surface = with_fields(
        pictured(window(TextExtraction::Fresh(OcrResult { lines: vec![key] })), &gray(400, 300), shown),
        // 没有露出来的那一半里的密码框：画面上没有它，不用遮，也不算不知道位置。
        vec![Rect::new(120.0, 120.0, 100.0, 20.0)],
    );
    let image = encoded(&surface);
    let about = image.describe();
    assert_eq!((about.width, about.height, about.redaction_regions), (800, 600, 1));
    // 露出来的部分在它该在的位置，其余是黑的。
    for (x, y) in [(405, 305), (790, 590), (600, 400), (440, 500), (740, 500)] {
        assert!(is_gray(pixel(&image, x, y)), "({x}, {y})");
    }
    for (x, y) in [(10, 10), (390, 590), (790, 290), (485, 485), (600, 500), (715, 505)] {
        assert!(is_black(pixel(&image, x, y)), "({x}, {y})");
    }
}

/// 截图上的范围取整到像素后可能比窗口大出一点：多出来的边缘是窗口外面的画面。
#[test]
fn pixels_outside_the_window_are_not_kept() {
    let mut pixels = gray(410, 310).bytes().to_vec();
    for y in 0..310 {
        for x in (0..410).filter(|x| !(5..405).contains(x) || !(5..305).contains(&y)) {
            let at = (y * 410 + x) * 4;
            pixels[at..at + 3].copy_from_slice(&[0, 0, 255]);
        }
    }
    let picture = PixelImage::from_bgra(410, 310, 410 * 4, pixels).unwrap();
    let surface = pictured(window(TextExtraction::Fresh(recognized("一行"))), &picture, FRAME.outset(5.0, 5.0));
    let image = encoded(&surface);
    assert_eq!((image.describe().width, image.describe().height), (400, 300));
    for (x, y) in [(1, 1), (398, 1), (1, 298), (398, 298)] {
        assert!(pixel(&image, x, y)[2].abs_diff(GRAY[2]) < 30, "({x}, {y}) {:?}", pixel(&image, x, y));
    }
}

/// 大部分在屏幕外的窗口：画布按完整范围铺开，但有上限。
#[test]
fn the_canvas_has_a_limit() {
    let mut surface = pictured(
        window(TextExtraction::Fresh(recognized("一行"))),
        &gray(400, 300),
        Rect::new(100.0, 100.0, 400.0, 300.0),
    );
    surface.window.as_mut().unwrap().frame = Rect::new(100.0, 100.0, 40_000.0, 300.0);
    let about = encoded(&surface).describe();
    assert_eq!(about.width, 8192);
    assert!(about.height > 0 && about.height < 100);
}

/// 识别没有读到那一行时，按控件树报告的位置遮住文字里含凭据的元素。
#[test]
fn an_element_that_holds_a_credential_is_blacked_out_even_when_it_was_not_recognized() {
    // 元素在画面上：横向 20–220，纵向 60–84。
    let with_tree = |frame: Option<Rect>, value: &str| {
        let mut surface = whole(recognized("普通的一行"));
        surface.accessibility = snapshot(vec![AxNode { frame, ..node("AXTextField", Some(value), 60.0) }]);
        surface
    };
    let field = node("AXTextField", None, 60.0).frame;
    let image = encoded(&with_tree(field, SECRET));
    assert_eq!(image.describe().redaction_regions, 1);
    assert!(is_black(pixel(&image, 21, 61)) && is_black(pixel(&image, 218, 82)));
    assert!(is_gray(pixel(&image, 120, 50)) && is_gray(pixel(&image, 230, 72)));
    // 普通的文字、整个编辑区、滚到窗口外面的、没有位置的，都不涂；图像照常保存。
    let editor = Some(Rect::new(100.0, 100.0, 400.0, 280.0));
    let scrolled_out = Some(Rect::new(120.0, 900.0, 200.0, 24.0));
    let unknown = Some(Rect::new(f64::NAN, 160.0, 200.0, 24.0));
    for (frame, value) in
        [(field, "普通的文字"), (editor, SECRET), (scrolled_out, SECRET), (unknown, SECRET), (None, SECRET)]
    {
        let image = encoded(&with_tree(frame, value));
        assert_eq!(image.describe().redaction_regions, 0, "{frame:?}");
        assert!(is_gray(pixel(&image, 120, 72)), "{frame:?}");
    }
}

// MARK: 做不成就不保存

fn withheld(surface: &CapturedSurface) -> Option<ImageWithheldReason> {
    match seal(surface) {
        SealedImage::Encoded(_) => None,
        SealedImage::Withheld(reason) => Some(reason),
    }
}

#[test]
fn a_secret_whose_place_is_unknown_withholds_the_image() {
    let mut unlocated_field = whole(recognized("一行"));
    unlocated_field.accessibility =
        AccessibilityExtraction::Fresh(AxSnapshot { has_unlocated_secure_field: true, ..Default::default() });
    assert_eq!(withheld(&unlocated_field), Some(ImageWithheldReason::UnlocatedSecret));

    for bounds in [
        None,
        Some(UnitRect::new(0.1, 0.4, 0.8, 0.0)),
        Some(UnitRect::new(f64::NAN, 0.4, 0.8, 0.05)),
        Some(UnitRect::new(0.1, 0.4, f64::INFINITY, 0.05)),
    ] {
        let text = OcrResult { lines: vec![OcrLine { bounds, ..line(SECRET, 0.0) }] };
        assert_eq!(withheld(&whole(text)), Some(ImageWithheldReason::UnlocatedSecret), "{bounds:?}");
    }
    // 普通的行没有坐标不要紧。
    let text = OcrResult { lines: vec![OcrLine { bounds: None, ..line("普通的一行", 0.0) }] };
    assert_eq!(withheld(&whole(text)), None);
}

/// 要遮的东西不在画面里，说明坐标对不上：什么都没遮的"已遮挡"图像比没有图像更危险。
#[test]
fn positions_that_do_not_fit_the_picture_withhold_the_image() {
    for bounds in [UnitRect::new(1.5, 0.2, 0.1, 0.1), UnitRect::new(0.2, -3.0, 0.1, 0.1)] {
        let text = OcrResult { lines: vec![OcrLine { bounds: Some(bounds), ..line(SECRET, 0.0) }] };
        assert_eq!(withheld(&whole(text)), Some(ImageWithheldReason::MaskingFailed), "{bounds:?}");
    }
    for field in [Rect::new(900.0, 900.0, 100.0, 20.0), Rect::new(f64::NAN, 120.0, 100.0, 20.0)] {
        let surface = with_fields(whole(recognized("一行")), vec![field]);
        assert_eq!(withheld(&surface), Some(ImageWithheldReason::UnlocatedSecret), "{field:?}");
    }
    let nowhere = pictured(window(TextExtraction::Fresh(recognized("一行"))), &gray(400, 300), Rect::default());
    assert_eq!(withheld(&nowhere), Some(ImageWithheldReason::MaskingFailed));
    let elsewhere = Rect::new(2000.0, 100.0, 400.0, 300.0);
    let moved = pictured(window(TextExtraction::Fresh(recognized("一行"))), &gray(400, 300), elsewhere);
    assert_eq!(withheld(&moved), Some(ImageWithheldReason::MaskingFailed));
}

#[test]
fn an_unreadable_picture_is_withheld() {
    let mut surface = whole(recognized("一行"));
    let complete = surface.image.clone().unwrap().jpeg;
    for jpeg in [Bytes::new(), Bytes::from_static(b"not a jpeg"), complete.slice(..complete.len() / 2)] {
        surface.image = Some(CapturedImage { jpeg, display_pixel_height: 800 });
        assert_eq!(withheld(&surface), Some(ImageWithheldReason::EncodingFailed));
    }
}

#[test]
fn a_failing_encoder_withholds_the_image() {
    struct Broken;
    impl ImageEncoder for Broken {
        fn format(&self) -> ImageFormat {
            ImageFormat::Heic
        }
        fn encode(&self, _: &PixelImage) -> Result<Bytes, EncodeError> {
            Err(EncodeError("no session".into()))
        }
    }
    let sealer = Sealer::new(PrivacyRules::default(), Arc::new(Broken), "");
    let source = ImageSource::of(&whole(recognized("一行"))).unwrap();
    assert_eq!(sealer.seal_image(&source), SealedImage::Withheld(ImageWithheldReason::EncodingFailed));
}

// MARK: 密码框的把握

/// 控件树没读完：已经找到的密码框照样遮。没有读到树时只按识别出的凭据行遮。
#[test]
fn password_fields_found_before_the_reading_stopped_are_still_hidden() {
    let field = Rect::new(100.0, 350.0, 200.0, 20.0);
    let mut surface = whole(recognized("一行"));
    surface.accessibility = AccessibilityExtraction::Fresh(AxSnapshot {
        secure_field_frames: vec![field],
        truncations: vec![AxTruncation::TimeLimit],
        ..Default::default()
    });
    assert!(is_black(pixel(&encoded(&surface), 100, 260)));

    let mut surface = whole(text_with_a_key());
    surface.accessibility = AccessibilityExtraction::Skipped("budget".into());
    let image = encoded(&surface);
    assert!(is_black(pixel(&image, 200, 127)) && is_gray(pixel(&image, 100, 260)));
}

// MARK: 哪些面有图像可存

/// 图像与文字必须出自同一张画面：沿用的、没识别的都没有依据判断画面是否干净。
#[test]
fn only_freshly_recognized_windows_with_a_picture_have_an_image_to_seal() {
    let surface = whole(recognized("一行"));
    assert_eq!(ImageSource::of(&surface).map(|source| source.surface_id()), Some(surface.id));
    let without = |change: fn(&mut CapturedSurface)| {
        let mut surface = surface.clone();
        change(&mut surface);
        ImageSource::of(&surface).is_none()
    };
    assert!(without(|surface| surface.text = TextExtraction::Reused(recognized("一行"))));
    assert!(without(|surface| surface.text = TextExtraction::Failed));
    assert!(without(|surface| surface.image = None));
    assert!(without(|surface| surface.window = None));
    assert!(without(|surface| surface.window.as_mut().unwrap().image_coverage = None));
    assert!(without(|surface| surface.scope = SurfaceScope::Display));
}

#[test]
fn an_image_waiting_to_be_sealed_does_not_print_its_content() {
    let source = ImageSource::of(&whole(recognized("机密"))).unwrap();
    assert!(!format!("{source:?}").contains("机密"));
    assert!(source.byte_len() > 0);
}

// MARK: 同屏去重

#[test]
fn the_digest_depends_only_on_the_sealed_pixels() {
    let digest = |surface: &CapturedSurface| encoded(surface).describe().pixel_digest;
    let first = digest(&whole(recognized("一行")));
    assert_eq!(first, digest(&whole(recognized("识别结果变了，画面没变"))));
    assert_ne!(first, digest(&whole(text_with_a_key())));
    // 一个像素不同就是另一幅画面；不同的地方涂黑之后又是同一幅。
    let mut other = gray(400, 300).bytes().to_vec();
    let at = (127 * 400 + 200) * 4;
    other[at..at + 3].copy_from_slice(&[0, 0, 0]);
    let other = PixelImage::from_bgra(400, 300, 1600, other).unwrap();
    let changed = |text| pictured(window(TextExtraction::Fresh(text)), &other, FRAME);
    assert_ne!(first, digest(&changed(recognized("一行"))));
    assert_eq!(digest(&whole(text_with_a_key())), digest(&changed(text_with_a_key())));
}
