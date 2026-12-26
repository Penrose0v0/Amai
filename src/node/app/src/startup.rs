//! 应用没有起来：进程马上就要结束，菜单栏里什么也不会出现，不说的话就像没有点到。

use std::io::ErrorKind;
use std::path::Path;

use amai_node_core::config::Language;

use crate::RunError;
use crate::dialogs;
use crate::strings::Strings;

/// 用系统的提示框说明是哪一类问题、怎么办，用户关掉之后返回。在主线程上调用。
pub fn explain(error: &RunError, language: Language) {
    let strings = Strings::of(language);
    dialogs::tell(&strings.startup_failed, &detail(error, strings));
}

fn detail(error: &RunError, strings: &Strings) -> String {
    match error {
        RunError::DataDirectory { error, .. }
            if matches!(error.kind(), ErrorKind::StorageFull | ErrorKind::QuotaExceeded) =>
        {
            strings.startup_failed_disk_full.clone()
        }
        RunError::DataDirectory { directory, .. } => match shown(directory) {
            Some(directory) => format!("{}\n\n{directory}", strings.startup_failed_data),
            None => strings.startup_failed_data.clone(),
        },
        RunError::System(_) | RunError::App(_) => strings.startup_failed_other.clone(),
    }
}

/// 给用户看的写法：主目录写成 `~`（Windows 写成 `%USERPROFILE%`），不露出用户名。不在主目录里的只写名字。
fn shown(directory: &Path) -> Option<String> {
    let home = std::env::home_dir().filter(|home| !home.as_os_str().is_empty());
    let shown = match home.and_then(|home| directory.strip_prefix(home).ok().map(Path::to_owned)) {
        Some(inside) => Path::new(if cfg!(windows) { "%USERPROFILE%" } else { "~" }).join(inside),
        None => directory.file_name()?.into(),
    };
    Some(shown.display().to_string())
}

#[cfg(test)]
mod tests {
    use std::io;

    use super::*;

    fn unusable(kind: ErrorKind, directory: &Path) -> RunError {
        RunError::DataDirectory { directory: directory.to_owned(), error: io::Error::from(kind) }
    }

    #[test]
    fn the_explanation_names_the_folder_but_not_the_user() {
        let home = std::env::home_dir().unwrap();
        let user = home.file_name().unwrap().to_str().unwrap().to_owned();
        let strings = Strings::of(Language::En);
        let detail = |directory: &Path| detail(&unusable(ErrorKind::PermissionDenied, directory), strings);

        let inside = detail(&home.join("Data").join("Amai"));
        let expected = if cfg!(windows) { r"%USERPROFILE%\Data\Amai" } else { "~/Data/Amai" };
        assert!(inside.ends_with(expected), "{inside}");
        assert!(!inside.contains(&user), "{inside}");

        let outside = detail(&Path::new("elsewhere").join(&user).join("Amai"));
        assert!(outside.ends_with("\n\nAmai"), "{outside}");
        assert_eq!(detail(Path::new("")), strings.startup_failed_data);
    }

    #[test]
    fn every_failure_says_what_to_do() {
        for language in Language::ALL {
            let strings = Strings::of(language);
            let detail = |error: &RunError| detail(error, strings);
            let folder = Path::new("Amai");
            assert_eq!(detail(&unusable(ErrorKind::StorageFull, folder)), strings.startup_failed_disk_full);
            assert!(detail(&unusable(ErrorKind::Other, folder)).starts_with(&strings.startup_failed_data));
            let other = RunError::System(io::Error::other("a reason nobody can act on"));
            assert_eq!(detail(&other), strings.startup_failed_other);
        }
    }
}
