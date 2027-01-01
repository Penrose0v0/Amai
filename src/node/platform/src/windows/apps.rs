//! 这台电脑上的应用：显示名与图标。只查本机，不联网。
//!
//! 打包应用在系统的"应用"文件夹里按 AUMID 直接找得到。其余的只知道可执行文件名，没有一处完整地记着它们装在哪里，
//! 依次看：这次运行里见过的，安装程序登记过的，开始菜单里的快捷方式，系统自带的。

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::path::Path;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use amai_node_core::platform::{AppCatalog, AppInfo};
use bytes::Bytes;
use windows::Graphics::Imaging::{BitmapAlphaMode, BitmapEncoder, BitmapPixelFormat};
use windows::Storage::Streams::{DataReader, InMemoryRandomAccessStream};
use windows::Win32::Foundation::{ERROR_SUCCESS, PROPERTYKEY, SIZE};
use windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAP, BITMAPINFO, BITMAPINFOHEADER, CreateCompatibleDC, DIB_RGB_COLORS, DeleteDC, GetDIBits, GetObjectW,
    HBITMAP,
};
use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::System::Registry::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ, RegGetValueW};
use windows::Win32::System::SystemInformation::{GetSystemDirectoryW, GetSystemWindowsDirectoryW};
use windows::Win32::UI::Shell::{
    BHID_EnumItems, FOLDERID_AppsFolder, IEnumShellItems, IShellItem, IShellItem2, IShellItemImageFactory,
    KF_FLAG_DEFAULT, SHCreateItemFromParsingName, SHGetKnownFolderItem, SIIGBF_ICONONLY,
};
use windows::core::{Error, GUID, HSTRING, Interface, Owned, Result as SystemResult};

use super::windows::{package_display_name, program_name};

/// 图标的边长上限（像素）。界面用不到更大的，记住的图标也不会因此占用太多内存。
const MAX_ICON_SIZE: u32 = 256;
/// 记住的应用个数。图标每个几 KB，取一次要几毫秒到几十毫秒；时间线上常见的应用远少于这个数。
const CACHE_CAPACITY: usize = 256;

#[derive(Default)]
pub struct SystemAppCatalog {
    /// 最近用过的在后面。
    cache: Mutex<VecDeque<Entry>>,
    start_menu: Mutex<Option<StartMenu>>,
}

struct Entry {
    app_id: String,
    icon_size: u32,
    info: AppInfo,
}

impl AppCatalog for SystemAppCatalog {
    /// 没有安装的不记：之后装上了就能找到。
    fn info(&self, app_id: &str, icon_size: u32) -> Option<AppInfo> {
        // 应用标识不分大小写。
        let app_id = app_id.to_lowercase();
        let icon_size = icon_size.min(MAX_ICON_SIZE);
        if let Some(info) = self.cached(&app_id, icon_size) {
            return Some(info);
        }
        let info = self.look_up(&app_id, icon_size)?;
        let mut cache = lock(&self.cache);
        if cache.len() >= CACHE_CAPACITY {
            cache.pop_front();
        }
        cache.push_back(Entry { app_id, icon_size, info: info.clone() });
        Some(info)
    }
}

impl SystemAppCatalog {
    fn cached(&self, app_id: &str, icon_size: u32) -> Option<AppInfo> {
        let mut cache = lock(&self.cache);
        let index = cache.iter().position(|entry| entry.icon_size == icon_size && entry.app_id == app_id)?;
        let entry = cache.remove(index)?;
        let info = entry.info.clone();
        cache.push_back(entry);
        Some(info)
    }

    fn look_up(&self, app_id: &str, icon_size: u32) -> Option<AppInfo> {
        super::apartment::join_multithreaded();
        // AUMID 里有且只有一个叹号；文件名里也可以有，但那样会带着扩展名。
        let (name, item) = if app_id.contains('!') && !app_id.ends_with(".exe") {
            (package_display_name(app_id)?, HSTRING::from(format!("shell:AppsFolder\\{app_id}")))
        } else {
            let path = self.executable(app_id)?;
            (program_name(&path)?, path)
        };
        if icon_size == 0 {
            return Some(AppInfo { name, icon: None });
        }
        let icon = icon(&item, icon_size).and_then(|icon| icon.png());
        let icon = icon.inspect_err(|error| tracing::warn!(code = error.code().0, "an application icon is missing"));
        Some(AppInfo { name, icon: icon.ok() })
    }

    /// 可执行文件在哪里。`file` 是小写的文件名。
    fn executable(&self, file: &str) -> Option<HSTRING> {
        // 标识来自时间线与配置：只当作文件名，不让它指到别的目录去。
        if file.is_empty() || file.contains(['\\', '/', ':', '*', '?']) {
            return None;
        }
        let exists = |path: &HSTRING| Path::new(&path.to_os_string()).is_file();
        let seen = lock(&SEEN).get(file).cloned();
        seen.filter(exists)
            .or_else(|| registered(file).filter(exists))
            .or_else(|| self.in_start_menu(file).filter(exists))
            .or_else(|| system_folders().map(|folder| HSTRING::from(format!("{folder}\\{file}"))).find(exists))
    }

    fn in_start_menu(&self, file: &str) -> Option<HSTRING> {
        /// 没有找到时，过这么久才再读一遍：它可能是刚装上的，但不能每遇到一个没有安装的都去读。
        const REFRESH: Duration = Duration::from_secs(60);
        let mut menu = lock(&self.start_menu);
        if let Some(StartMenu { programs, read_at }) = &*menu
            && (programs.contains_key(file) || read_at.elapsed() < REFRESH)
        {
            return programs.get(file).cloned();
        }
        menu.insert(StartMenu::read()).programs.get(file).cloned()
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

// MARK: 程序装在哪里

/// 这次运行里见过的程序：小写的文件名与完整路径。
static SEEN: Mutex<BTreeMap<String, HSTRING>> = Mutex::new(BTreeMap::new());

/// 记住一个正在运行的程序装在哪里。
pub(super) fn remember(file: &str, path: &HSTRING) {
    /// 到了上限就从头再来：还在运行的很快会再见到。
    const CAPACITY: usize = 512;
    let mut seen = lock(&SEEN);
    if seen.len() >= CAPACITY {
        seen.clear();
    }
    seen.insert(file.to_lowercase(), path.clone());
}

/// 安装程序登记的路径（"应用路径"）。
fn registered(file: &str) -> Option<HSTRING> {
    let key = HSTRING::from(format!(r"Software\Microsoft\Windows\CurrentVersion\App Paths\{file}"));
    [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE].into_iter().find_map(|root| {
        let mut buffer = vec![0u16; 1024];
        let mut size = size_of_val(buffer.as_slice()) as u32;
        // SAFETY: 缓冲区的大小照实给出；没有给值的名字，读的是缺省值。系统保证写回的字符串以 0 结尾。
        let status = unsafe {
            RegGetValueW(root, &key, None, RRF_RT_REG_SZ, None, Some(buffer.as_mut_ptr().cast()), Some(&mut size))
        };
        let length = buffer.iter().position(|unit| *unit == 0)?;
        let path = String::from_utf16_lossy(&buffer[..length]);
        // 有的安装程序写的路径带着引号。
        let path = path.trim_matches('"');
        (status == ERROR_SUCCESS && !path.is_empty()).then(|| HSTRING::from(path))
    })
}

/// 开始菜单里的快捷方式指向的程序。
struct StartMenu {
    programs: HashMap<String, HSTRING>,
    read_at: Instant,
}

impl StartMenu {
    /// 几百个应用要一两百毫秒。
    fn read() -> Self {
        let mut programs = HashMap::new();
        if let Err(error) = Self::collect(&mut programs) {
            tracing::warn!(code = error.code().0, "could not list the installed applications");
        }
        Self { programs, read_at: Instant::now() }
    }

    fn collect(programs: &mut HashMap<String, HSTRING>) -> SystemResult<()> {
        for_each_in_start_menu(|item| {
            let Some(path) = target(item) else { return };
            let text = path.to_string_lossy();
            if let Some(file) = text.rsplit('\\').next().filter(|file| !file.is_empty()) {
                programs.entry(file.to_lowercase()).or_insert(path);
            }
        })
    }
}

/// 系统的"应用"文件夹里的每一项：开始菜单里的全部，打包应用与快捷方式都在。
pub(super) fn for_each_in_start_menu(mut visit: impl FnMut(&IShellItem)) -> SystemResult<()> {
    // SAFETY: 各个对象由引用计数管理；`batch` 的长度由切片给出。
    unsafe {
        let folder: IShellItem = SHGetKnownFolderItem(&FOLDERID_AppsFolder, KF_FLAG_DEFAULT, None)?;
        let items: IEnumShellItems = folder.BindToHandler(None, &BHID_EnumItems)?;
        loop {
            let mut batch = [const { None }; 16];
            let mut count = 0;
            items.Next(&mut batch, Some(&mut count))?;
            if count == 0 {
                return Ok(());
            }
            batch.iter().flatten().for_each(&mut visit);
        }
    }
}

/// 快捷方式指向的文件。打包应用没有。
pub(super) fn target(item: &IShellItem) -> Option<HSTRING> {
    /// `PKEY_Link_TargetParsingPath`
    const TARGET: PROPERTYKEY = PROPERTYKEY { fmtid: GUID::from_u128(0xb9b4b3fc_2b51_4a42_b5d8_324146afcf25), pid: 2 };
    let item: IShellItem2 = item.cast().ok()?;
    // SAFETY: 返回的字符串由调用者释放，复制之后立即释放。
    unsafe {
        let path = item.GetString(&TARGET).ok()?;
        let copied = HSTRING::from_wide(path.as_wide());
        CoTaskMemFree(Some(path.0.cast()));
        (!copied.is_empty()).then_some(copied)
    }
}

/// `System32` 与 `Windows`。
pub(super) fn system_folders() -> impl Iterator<Item = String> {
    let read = |folder: unsafe fn(Option<&mut [u16]>) -> u32| {
        let mut buffer = [0u16; 260];
        // SAFETY: 缓冲区的长度由切片给出；返回的长度不含结尾的 0，放不下时大于缓冲区。
        let length = unsafe { folder(Some(&mut buffer)) } as usize;
        buffer.get(..length).filter(|path| !path.is_empty()).map(String::from_utf16_lossy)
    };
    [read(GetSystemDirectoryW), read(GetSystemWindowsDirectoryW)].into_iter().flatten()
}

// MARK: 图标

struct Icon {
    width: u32,
    height: u32,
    /// 从上到下，每像素 4 字节：蓝、绿、红、不透明度。颜色没有乘上不透明度。
    pixels: Vec<u8>,
}

/// `item` 是文件的路径，或 `shell:` 开头的位置。大小是最接近 `size` 的。
fn icon(item: &HSTRING, size: u32) -> SystemResult<Icon> {
    // SAFETY: 得到的位图归调用者所有，由 `Owned` 释放。
    let bitmap = unsafe {
        let factory: IShellItemImageFactory = SHCreateItemFromParsingName(item, None)?;
        // 只要图标：对有些文件，系统缺省给的是内容的缩略图。
        Owned::new(factory.GetImage(SIZE { cx: size as i32, cy: size as i32 }, SIIGBF_ICONONLY)?)
    };
    let mut icon = read_bitmap(&bitmap).ok_or_else(Error::from_thread)?;
    for pixel in icon.pixels.as_chunks_mut::<4>().0 {
        *pixel = without_premultiplied_alpha(*pixel);
    }
    // 没有透明信息的旧图标，这一字节全是 0。
    if icon.pixels.as_chunks::<4>().0.iter().all(|pixel| pixel[3] == 0) {
        icon.pixels.as_chunks_mut::<4>().0.iter_mut().for_each(|pixel| pixel[3] = 255);
    }
    Ok(icon)
}

fn read_bitmap(bitmap: &HBITMAP) -> Option<Icon> {
    let mut shape = BITMAP::default();
    // SAFETY: 结构的大小照实给出。
    let known = unsafe { GetObjectW((*bitmap).into(), size_of::<BITMAP>() as i32, Some((&raw mut shape).cast())) };
    let (width, height) = (u32::try_from(shape.bmWidth).ok()?, u32::try_from(shape.bmHeight).ok()?);
    if known == 0 || width == 0 || height == 0 || width.max(height) > MAX_ICON_SIZE * 2 {
        return None;
    }
    let mut pixels = vec![0u8; width as usize * height as usize * 4];
    let mut layout = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: shape.bmWidth,
            // 负数表示从上到下。
            biHeight: -shape.bmHeight,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    // SAFETY: 缓冲区恰好放得下 `layout` 说明的内容；绘图环境用完即释放。
    let lines = unsafe {
        let context = CreateCompatibleDC(None);
        let into = Some(pixels.as_mut_ptr().cast());
        let lines = GetDIBits(context, *bitmap, 0, height, into, &mut layout, DIB_RGB_COLORS);
        let _ = DeleteDC(context);
        lines
    };
    (lines == shape.bmHeight).then_some(Icon { width, height, pixels })
}

/// 系统给的图标，颜色已经乘过不透明度；PNG 里存的是没有乘过的。
fn without_premultiplied_alpha(pixel: [u8; 4]) -> [u8; 4] {
    let alpha = u32::from(pixel[3]);
    if alpha == 0 {
        return pixel;
    }
    let restore = |channel: u8| ((u32::from(channel) * 255 + alpha / 2) / alpha).min(255) as u8;
    [restore(pixel[0]), restore(pixel[1]), restore(pixel[2]), pixel[3]]
}

impl Icon {
    fn png(&self) -> SystemResult<Bytes> {
        const DPI: f64 = 96.0;
        let stream = InMemoryRandomAccessStream::new()?;
        let encoder = BitmapEncoder::CreateAsync(BitmapEncoder::PngEncoderId()?, &stream)?.join()?;
        let (format, alpha) = (BitmapPixelFormat::Bgra8, BitmapAlphaMode::Straight);
        encoder.SetPixelData(format, alpha, self.width, self.height, DPI, DPI, &self.pixels)?;
        encoder.FlushAsync()?.join()?;
        let size = u32::try_from(stream.Size()?).map_err(|_| Error::empty())?;
        let reader = DataReader::CreateDataReader(&stream.GetInputStreamAt(0)?)?;
        reader.LoadAsync(size)?.join()?;
        let mut png = vec![0; size as usize];
        reader.ReadBytes(&mut png)?;
        Ok(png.into())
    }
}

#[cfg(test)]
mod tests {
    use windows::Graphics::Imaging::BitmapDecoder;
    use windows::Storage::Streams::DataWriter;

    use super::*;

    /// 解码得到宽、高与没有乘过不透明度的像素（蓝、绿、红、不透明度）。
    fn decode(png: &[u8]) -> (u32, u32, Vec<u8>) {
        assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));
        let stream = InMemoryRandomAccessStream::new().unwrap();
        let writer = DataWriter::CreateDataWriter(&stream).unwrap();
        writer.WriteBytes(png).unwrap();
        writer.StoreAsync().unwrap().join().unwrap();
        writer.DetachStream().unwrap();
        let decoder = BitmapDecoder::CreateAsync(&stream).unwrap().join().unwrap();
        let bitmap = decoder.GetPixelDataAsync().unwrap().join().unwrap();
        let format = (decoder.BitmapPixelFormat().unwrap(), decoder.BitmapAlphaMode().unwrap());
        assert_eq!(format, (BitmapPixelFormat::Bgra8, BitmapAlphaMode::Straight));
        let pixels = bitmap.DetachPixelData().unwrap().to_vec();
        (decoder.PixelWidth().unwrap(), decoder.PixelHeight().unwrap(), pixels)
    }

    #[test]
    fn png_files_keep_colours_and_transparency() {
        super::super::apartment::join_multithreaded();
        let pixels = [[255, 0, 0, 255], [0, 128, 255, 255], [10, 20, 30, 128], [200, 100, 50, 1], [0, 0, 0, 0], [9; 4]];
        let icon = Icon { width: 3, height: 2, pixels: pixels.concat() };
        assert_eq!(decode(&icon.png().unwrap()), (3, 2, icon.pixels));
    }

    #[test]
    fn premultiplied_colours_are_restored() {
        assert_eq!(without_premultiplied_alpha([10, 20, 30, 255]), [10, 20, 30, 255]);
        assert_eq!(without_premultiplied_alpha([0, 64, 128, 128]), [0, 128, 255, 128]);
        assert_eq!(without_premultiplied_alpha([0, 0, 0, 0]), [0, 0, 0, 0]);
        // 颜色比不透明度还大的不是乘过的，不能溢出。
        assert_eq!(without_premultiplied_alpha([200, 0, 0, 100]), [255, 0, 0, 100]);
    }

    #[test]
    fn a_system_program_has_a_name_and_an_icon() {
        let catalog = SystemAppCatalog::default();
        let app = catalog.info("Explorer.EXE", 64).expect("explorer is installed");
        assert!(!app.name.is_empty() && !app.name.to_lowercase().ends_with(".exe"), "{}", app.name);
        let icon = app.icon.clone().expect("an icon");
        let (width, height, pixels) = decode(&icon);
        assert_eq!((width, height), (64, 64));
        let opaque = pixels.as_chunks::<4>().0.iter().filter(|pixel| pixel[3] == 255).count();
        // 图标画了些什么，但没有铺满整个方块。
        assert!((400..4096).contains(&opaque), "{opaque} opaque pixels");
        // 第二次来自记住的结果，大小写不同也算同一个。
        assert_eq!(catalog.info("explorer.exe", 64), Some(app.clone()));
        assert_eq!(lock(&catalog.cache).len(), 1);
        assert_eq!(catalog.info("explorer.exe", 0), Some(AppInfo { name: app.name, icon: None }));
    }

    #[test]
    fn unknown_apps_are_not_installed() {
        let catalog = SystemAppCatalog::default();
        let missing = ["amai-no-such-app.exe", "Example.NoSuchApp_123!App", "", "!", r"..\explorer.exe", "*.exe"];
        for app_id in missing {
            assert_eq!(catalog.info(app_id, 64), None, "{app_id}");
        }
        let started = Instant::now();
        for _ in 0..200 {
            assert_eq!(catalog.info("amai-no-such-app.exe", 0), None);
        }
        // 没有安装的不会每次都把开始菜单读一遍。
        assert!(started.elapsed() < Duration::from_secs(1), "took {:?}", started.elapsed());
        assert!(lock(&catalog.cache).is_empty());
    }

    #[test]
    fn a_program_that_ran_is_found_wherever_it_is() {
        let own = std::env::current_exe().unwrap();
        let file = own.file_name().unwrap().to_str().unwrap();
        remember(file, &HSTRING::from(own.as_path()));
        assert!(SystemAppCatalog::default().info(&file.to_uppercase(), 32).is_some());
        // 之后被删掉的不算安装着。
        remember("amai-gone.exe", &HSTRING::from(r"C:\amai-no-such-folder\amai-gone.exe"));
        assert_eq!(SystemAppCatalog::default().info("amai-gone.exe", 0), None);
    }

    #[test]
    fn the_least_recently_used_app_is_forgotten_first() {
        let catalog = SystemAppCatalog::default();
        let entry = |index: usize| Entry {
            app_id: format!("app-{index}.exe"),
            icon_size: 64,
            info: AppInfo { name: index.to_string(), icon: None },
        };
        lock(&catalog.cache).extend((0..CACHE_CAPACITY).map(entry));
        assert!(catalog.cached("app-0.exe", 64).is_some());
        assert!(catalog.info("explorer.exe", 0).is_some());
        assert_eq!(lock(&catalog.cache).len(), CACHE_CAPACITY);
        assert!(catalog.cached("app-0.exe", 64).is_some());
        assert!(catalog.cached("app-1.exe", 64).is_none());
    }
}
