//! 纯像素运算（BGRA）：涂黑、裁剪、指纹、JPEG。与平台无关。
#[derive(Clone)]
pub struct Frame {
    pub width: usize,
    pub height: usize,
    pub pixels: Vec<u8>,
}

fn clamp(f: &Frame, r: [i32; 4]) -> [usize; 4] {
    let c = |v: i32, max: usize| (v.max(0) as usize).min(max);
    [c(r[0], f.width), c(r[1], f.height), c(r[2], f.width), c(r[3], f.height)]
}

pub fn blackout(f: &mut Frame, r: [i32; 4]) {
    let [x0, y0, x1, y1] = clamp(f, [r[0] - 1, r[1] - 1, r[2] + 1, r[3] + 1]);
    for y in y0..y1 {
        for p in f.pixels[(y * f.width + x0) * 4..(y * f.width + x1) * 4].as_chunks_mut::<4>().0 {
            *p = [0, 0, 0, 255];
        }
    }
}

pub fn crop(f: &Frame, r: [i32; 4]) -> Frame {
    let [x0, y0, x1, y1] = clamp(f, r);
    let mut pixels = Vec::with_capacity((x1 - x0) * (y1 - y0) * 4);
    for y in y0..y1 {
        pixels.extend_from_slice(&f.pixels[(y * f.width + x0) * 4..(y * f.width + x1) * 4]);
    }
    Frame { width: x1 - x0, height: y1 - y0, pixels }
}

/// 128×128 灰度网格（区域平均），对应 ScreenFingerprint.detail。
pub fn fingerprint(f: &Frame) -> Vec<u8> {
    const N: usize = 128;
    let (mut sum, mut count) = (vec![0u64; N * N], vec![0u32; N * N]);
    for y in 0..f.height {
        let gy = y * N / f.height;
        for (x, p) in f.pixels[y * f.width * 4..(y + 1) * f.width * 4].as_chunks::<4>().0.iter().enumerate() {
            let cell = gy * N + x * N / f.width;
            sum[cell] += (p[2] as u64 * 77 + p[1] as u64 * 150 + p[0] as u64 * 29) >> 8;
            count[cell] += 1;
        }
    }
    sum.iter().zip(&count).map(|(s, c)| (s / (*c).max(1) as u64) as u8).collect()
}

pub fn count_color(f: &Frame, rgb: [u8; 3], tolerance: i32) -> usize {
    let near = |a: u8, b: u8| (a as i32 - b as i32).abs() <= tolerance;
    f.pixels.as_chunks::<4>().0.iter().filter(|p| near(p[2], rgb[0]) && near(p[1], rgb[1]) && near(p[0], rgb[2])).count()
}

pub fn jpeg(f: &Frame, quality: u8) -> Vec<u8> {
    let mut out = vec![];
    jpeg_encoder::Encoder::new(&mut out, quality).encode(&f.pixels, f.width as u16, f.height as u16, jpeg_encoder::ColorType::Bgra).unwrap();
    out
}
