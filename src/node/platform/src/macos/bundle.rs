//! 程序所在的应用包写明的身份。

use std::path::{Path, PathBuf};

use amai_node_core::instance::Instance;
use objc2::rc::{Retained, autoreleasepool};
use objc2::runtime::AnyObject;
use objc2_foundation::{NSDictionary, NSString, NSURL, ns_string};

/// 所在的应用包属于哪个实例（[`Instance::id`] 的写法）；不在包里时为 `None`。
///
/// 包里的辅助程序（`amai-mcp`）由别的应用直接启动，也可能经过符号链接：按程序自己的位置找，不看主程序是谁。
pub(super) fn package() -> Option<String> {
    let executable = std::env::current_exe().and_then(|path| path.canonicalize()).ok()?;
    variant(&info_plist(&executable)?)
}

/// `X.app/Contents/MacOS/程序` 对应的 Info.plist。
fn info_plist(executable: &Path) -> Option<PathBuf> {
    let folder = executable.parent()?;
    let contents = folder.parent()?;
    let is_bundled = folder.file_name()? == "MacOS" && contents.file_name()? == "Contents";
    is_bundled.then(|| contents.join("Info.plist"))
}

/// 正式安装没有写明实例的键，靠包标识认出来。读不出来时也算在包里，只是不知道是哪个实例。
fn variant(plist: &Path) -> Option<String> {
    autoreleasepool(|_| {
        let url = NSURL::fileURLWithPath(&NSString::from_str(&plist.to_string_lossy()));
        // SAFETY: 系统按文件内容建立字典；取出的值都先确认类型。
        let info: Option<Retained<NSDictionary<NSString, AnyObject>>> =
            unsafe { NSDictionary::dictionaryWithContentsOfURL_error(&url) }.ok();
        let text = |key: &NSString| {
            let value = info.as_ref()?.objectForKey(key)?;
            Some(value.downcast_ref::<NSString>()?.to_string())
        };
        let official = Instance::official();
        let written = text(&NSString::from_str(Instance::BUNDLE_KEY));
        let is_official = text(ns_string!("CFBundleIdentifier")).is_some_and(|id| id == official.bundle_identifier());
        Some(written.unwrap_or_else(|| if is_official { official.id() } else { String::new() }))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_programs_inside_an_app_have_a_package() {
        let plist = info_plist(Path::new("/Applications/Amai.app/Contents/MacOS/amai-mcp"));
        assert_eq!(plist, Some("/Applications/Amai.app/Contents/Info.plist".into()));
        for outside in ["/usr/local/bin/amai", "/Users/someone/MacOS/amai", "/amai"] {
            assert_eq!(info_plist(Path::new(outside)), None, "{outside}");
        }
        assert_eq!(package(), None);
    }

    #[test]
    fn the_official_app_is_recognized_by_its_identifier() {
        let directory = tempfile::tempdir().unwrap();
        let read = |entries: &str| {
            let plist = directory.path().join("Info.plist");
            std::fs::write(&plist, format!(r#"<plist version="1.0"><dict>{entries}</dict></plist>"#)).unwrap();
            variant(&plist)
        };
        let identifier = |id: &str| format!("<key>CFBundleIdentifier</key><string>{id}</string>");
        let written = |id: &str| format!("<key>{}</key><string>{id}</string>", Instance::BUNDLE_KEY);
        assert_eq!(read(&identifier("com.amai.app")), Some("official".into()));
        assert_eq!(read(&(identifier("com.amai.app.dev") + &written("dev"))), Some("dev".into()));
        // 写明的优先；既没有写明、又不是正式的包标识时，不会当成正式安装。
        assert_eq!(read(&(identifier("com.amai.app") + &written("test-ci"))), Some("test-ci".into()));
        let unknown = read(&identifier("com.example.other"));
        assert_eq!(Instance::resolve(unknown.as_deref(), &|_| Some("official".into())), Instance::dev());
        let missing = variant(&directory.path().join("nowhere.plist"));
        assert_eq!(Instance::resolve(missing.as_deref(), &|_| Some("official".into())), Instance::dev());
    }
}
