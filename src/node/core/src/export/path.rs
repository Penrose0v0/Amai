//! 导出的路径。

use std::path::{Path, PathBuf};
use std::{fs, io};

use crate::instance::Os;

/// Hub 给出的路径必须是导出文件夹之内的相对路径，以 "/" 分隔。
///
/// Windows 上还要排除另有含义的写法：盘符与备用数据流（冒号）、设备名（`NUL.md` 写进的是设备，不是文件）、
/// 结尾的点与空格（系统会去掉它们，写到另一个文件上）。
pub(super) fn is_safe(path: &str, os: Os) -> bool {
    let is_safe_component = |component: &str| {
        !matches!(component, "" | "." | "..")
            && !component.contains(['\\', '\0'])
            && (os != Os::Windows || is_windows_name(component))
    };
    path.split('/').all(is_safe_component)
}

fn is_windows_name(name: &str) -> bool {
    let stem = name.split('.').next().unwrap_or(name).trim_end_matches(' ').to_ascii_uppercase();
    let numbered = ["COM", "LPT"].iter().any(|device| {
        stem.strip_prefix(device).is_some_and(|number| {
            let mut characters = number.chars();
            matches!((characters.next(), characters.next()), (Some('0'..='9' | '¹' | '²' | '³'), None))
        })
    });
    let is_device = numbered || matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$");
    let is_reserved = |character: char| character.is_ascii_control() || r#"<>:"|?*"#.contains(character);
    !is_device && !name.contains(is_reserved) && !name.ends_with(['.', ' '])
}

/// `path`（以 "/" 分隔）在 `root` 里的位置。
pub(super) fn within(root: &Path, path: &str) -> PathBuf {
    let mut full = root.to_owned();
    full.extend(path.split('/'));
    full
}

/// 导出目标在 Hub 的导出台账里的标识：文件夹真实路径的哈希。
///
/// 它要一直算出同一个值：变了的话，之前导出的文件全都会被当成不是导出写下的，报告为冲突。
pub(super) fn target_id(root: &Path) -> io::Result<String> {
    let resolved = fs::canonicalize(root)?;
    #[cfg(target_os = "macos")]
    let resolved = foundation_form(resolved);
    Ok(super::sha256_hex(resolved.as_os_str().as_encoded_bytes()))
}

/// 与 Foundation 的 `resolvingSymlinksInPath` 相同的写法，已有的记录是按它记的：不带 `/private`，
/// 名字是文件系统表示（规范分解，几段兼容字符除外，见 TN1150）。
#[cfg(target_os = "macos")]
fn foundation_form(resolved: PathBuf) -> PathBuf {
    use unicode_normalization::UnicodeNormalization;

    let is_alias = ["/private/tmp", "/private/var", "/private/etc"].iter().any(|alias| resolved.starts_with(alias));
    // 本机的文件系统只有 UTF-8 的名字；网络盘上可能有别的，那样的原样使用。
    let Some(path) = resolved.to_str() else { return resolved };
    let path = if is_alias { &path["/private".len()..] } else { path };
    let is_kept =
        |character| matches!(character, '\u{2000}'..='\u{2FFF}' | '\u{F900}'..='\u{FAFF}' | '\u{2F800}'..='\u{2FAFF}');
    let mut form = String::with_capacity(path.len());
    for part in path.split_inclusive(is_kept) {
        let text = part.trim_end_matches(is_kept);
        form.extend(text.nfd());
        form.push_str(&part[text.len()..]);
    }
    form.into()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_paths_inside_the_folder_are_accepted() {
        for path in ["general.md", "daily/2026-10-19.md", "日记/十月.md", "a..b.md", ".conflicts/x.md"] {
            assert!(is_safe(path, Os::MacOs) && is_safe(path, Os::Windows), "{path}");
        }
        for path in
            ["", "/etc/passwd", "../x.md", "daily/../../x.md", "daily//x.md", "./x.md", "daily/", "a\\b.md", "a\0"]
        {
            assert!(!is_safe(path, Os::MacOs) && !is_safe(path, Os::Windows), "{path:?}");
        }
    }

    #[test]
    fn windows_also_refuses_drives_streams_and_devices() {
        let refused = [
            "C:/x.md",
            "C:x.md",
            "x.md:hidden",
            "nul",
            "NUL.md",
            "daily/con.txt",
            "com1.md",
            "LPT9",
            "com¹",
            "aux .md",
            "CONIN$",
            "x.md.",
            "x.md ",
            "daily./x.md",
            "what?.md",
            "a|b",
            "tab\tname",
        ];
        for path in refused {
            assert!(!is_safe(path, Os::Windows), "{path:?}");
            assert!(is_safe(path, Os::MacOs), "{path:?}");
        }
        for path in ["console.md", "com10.md", "communication.md", "null.md", "auxiliary/x.md"] {
            assert!(is_safe(path, Os::Windows), "{path}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn the_target_id_follows_the_folder_not_the_way_it_is_written() {
        let directory = tempfile::tempdir().unwrap();
        let folder = directory.path().join("导出 Export");
        std::fs::create_dir(&folder).unwrap();
        std::os::unix::fs::symlink(&folder, directory.path().join("link")).unwrap();
        let id = target_id(&folder).unwrap();
        assert_eq!(target_id(&directory.path().join("link")).unwrap(), id);
        assert_eq!(target_id(&folder.join(".")).unwrap(), id);
        assert_ne!(target_id(directory.path()).unwrap(), id);
        assert!(target_id(&directory.path().join("absent")).is_err());
    }

    /// 右边是 Foundation 给出的结果（逐字节）。
    #[cfg(target_os = "macos")]
    #[test]
    fn existing_records_stay_valid() {
        for (path, form) in [
            ("/private/var/folders/x", "/var/folders/x"),
            ("/private/tmp", "/tmp"),
            ("/private/variety", "/private/variety"),
            ("/Users/a/ガイド é", "/Users/a/カ\u{3099}イト\u{3099} e\u{301}"),
            ("/Users/a/한", "/Users/a/\u{1112}\u{1161}\u{11AB}"),
            ("/Users/a/\u{FA19}\u{212B}é\u{2126}", "/Users/a/\u{FA19}\u{212B}e\u{301}\u{2126}"),
        ] {
            assert_eq!(foundation_form(path.into()), Path::new(form), "{path}");
        }
    }
}
