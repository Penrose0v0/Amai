//! 可以按名字打开的应用，与打开应用、文件、网址。

use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::time::Duration;

use amai_node_core::platform::{FileFacts, FileKind, InstalledApp, OpenError, OpenTarget, Workspace};
use block2::RcBlock;
use objc2::rc::{Retained, autoreleasepool};
use objc2::runtime::AnyObject;
use objc2_app_kit::{NSApplicationActivationPolicy, NSRunningApplication, NSWorkspace, NSWorkspaceOpenConfiguration};
use objc2_foundation::{NSArray, NSBundle, NSError, NSFileManager, NSString, NSURL, NSURLContentTypeKey};
use objc2_uniform_type_identifiers::{
    UTType, UTTypeAppleScript, UTTypeApplication, UTTypeApplicationExtension, UTTypeData, UTTypeExecutable,
    UTTypeInternetLocation, UTTypeItem, UTTypeOSAScript, UTTypeScript, UTTypeShellScript,
};

/// 系统认可的位置。下载文件夹里的不算。
const FOLDERS: [&str; 6] = [
    "/Applications",
    "/Applications/Utilities",
    "/System/Applications",
    "/System/Applications/Utilities",
    "/System/Library/CoreServices/Applications",
    // Safari 在这里；/Applications 里的只是一个隐藏的链接。
    "/System/Cryptexes/App/System/Applications",
];
const FINDER: &str = "/System/Library/CoreServices/Finder.app";
/// 应用启动得慢时系统很久才答复。
const OPEN_LIMIT: Duration = Duration::from_secs(60);

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemWorkspace;

impl Workspace for SystemWorkspace {
    fn applications(&self) -> Vec<InstalledApp> {
        let own = std::env::home_dir().map(|home| home.join("Applications"));
        let folders = FOLDERS.iter().map(PathBuf::from).chain(own);
        let mut found: Vec<PathBuf> = folders.flat_map(|folder| applications_in(&folder)).collect();
        found.push(FINDER.into());
        autoreleasepool(|_| {
            let running = NSWorkspace::sharedWorkspace().runningApplications();
            let running = running.iter().filter(|app| app.activationPolicy() == NSApplicationActivationPolicy::Regular);
            let running = running.filter_map(|app| path_of(&*app.bundleURL()?));
            found.into_iter().chain(running).map(|path| describe(&path)).collect()
        })
    }

    fn default_application(&self, target: &OpenTarget) -> Option<InstalledApp> {
        autoreleasepool(|_| {
            let app = NSWorkspace::sharedWorkspace().URLForApplicationToOpenURL(&*url(target)?)?;
            Some(describe(&path_of(&app)?))
        })
    }

    fn open(&self, target: Option<&OpenTarget>, app: &InstalledApp) -> Result<(), OpenError> {
        let (done, answer) = mpsc::sync_channel(1);
        autoreleasepool(|_| {
            let configuration = NSWorkspaceOpenConfiguration::configuration();
            configuration.setActivates(true);
            // 应用打不开时系统会弹出说明；这里是 Agent 要打开的，说明交给它。
            configuration.setPromptsUserIfNeeded(false);
            let handler = RcBlock::new(move |app: *mut NSRunningApplication, _: *mut NSError| {
                let _ = done.try_send(!app.is_null());
            });
            let workspace = NSWorkspace::sharedWorkspace();
            let app = NSURL::fileURLWithPath(&NSString::from_str(&app.location));
            match target {
                Some(target) => {
                    let targets = NSArray::from_retained_slice(&[url(target).ok_or(OpenError)?]);
                    workspace.openURLs_withApplicationAtURL_configuration_completionHandler(
                        &targets,
                        &app,
                        &configuration,
                        Some(&handler),
                    );
                }
                None => {
                    workspace.openApplicationAtURL_configuration_completionHandler(&app, &configuration, Some(&handler))
                }
            }
            Ok(())
        })?;
        if answer.recv_timeout(OPEN_LIMIT) == Ok(true) { Ok(()) } else { Err(OpenError) }
    }

    fn inspect(&self, path: &Path) -> io::Result<FileFacts> {
        let path = path.canonicalize()?;
        let metadata = fs::metadata(&path)?;
        Ok(FileFacts {
            is_folder: metadata.is_dir(),
            is_executable: !metadata.is_dir() && metadata.permissions().mode() & 0o111 != 0,
            kind: autoreleasepool(|_| kind(&path))?,
            path,
        })
    }
}

/// 有的应用装在自己的文件夹里（/Applications/<厂商>/…），只往下看一层。
fn applications_in(folder: &Path) -> Vec<PathBuf> {
    let look_inside = folder.ends_with("Applications");
    let mut found = Vec::new();
    for item in visible_items(folder) {
        if is_application(&item) {
            found.push(item);
        } else if look_inside && item.is_dir() {
            found.extend(visible_items(&item).filter(|item| is_application(item)));
        }
    }
    found
}

fn visible_items(folder: &Path) -> impl Iterator<Item = PathBuf> {
    let items = fs::read_dir(folder).into_iter().flatten().flatten();
    items.filter(|item| !item.file_name().as_encoded_bytes().starts_with(b".")).map(|item| item.path())
}

fn is_application(path: &Path) -> bool {
    path.extension().is_some_and(|extension| extension == "app")
}

fn describe(path: &Path) -> InstalledApp {
    let location = path.to_string_lossy().into_owned();
    let shown = NSFileManager::defaultManager().displayNameAtPath(&NSString::from_str(&location)).to_string();
    let bundle = NSBundle::bundleWithURL(&NSURL::fileURLWithPath(&NSString::from_str(&location)));
    InstalledApp {
        name: shown.strip_suffix(".app").unwrap_or(&shown).to_owned(),
        file_name: path.file_stem().map(|name| name.to_string_lossy().into_owned()),
        app_id: bundle.and_then(|bundle| Some(bundle.bundleIdentifier()?.to_string())),
        location,
    }
}

fn path_of(url: &NSURL) -> Option<PathBuf> {
    Some(url.path()?.to_string().into())
}

fn url(target: &OpenTarget) -> Option<Retained<NSURL>> {
    match target {
        OpenTarget::File(path) => Some(NSURL::fileURLWithPath(&NSString::from_str(path.to_str()?))),
        OpenTarget::Web(address) => NSURL::URLWithString(&NSString::from_str(address)),
    }
}

/// 读不出类型时报错：看不出是什么的不打开。
fn kind(path: &Path) -> io::Result<FileKind> {
    let unreadable = || io::Error::from(io::ErrorKind::PermissionDenied);
    let path = NSString::from_str(path.to_str().ok_or_else(unreadable)?);
    let mut value: Option<Retained<AnyObject>> = None;
    // SAFETY: 读取系统提供的常量；取出的值先确认类型。
    let read = unsafe { NSURL::fileURLWithPath(&path).getResourceValue_forKey_error(&mut value, NSURLContentTypeKey) };
    read.map_err(|_| unreadable())?;
    let kind = value.and_then(|value| value.downcast::<UTType>().ok()).ok_or_else(unreadable)?;
    // SAFETY: 读取系统提供的常量。
    let (runnable, generic) = unsafe {
        let runnable = [
            UTTypeExecutable,
            UTTypeApplication,
            UTTypeApplicationExtension,
            UTTypeScript,
            UTTypeOSAScript,
            UTTypeShellScript,
            UTTypeAppleScript,
            UTTypeInternetLocation,
        ];
        (runnable, [UTTypeData, UTTypeItem])
    };
    Ok(if runnable.iter().any(|other| kind.conformsToType(other)) {
        FileKind::Runnable
    } else if kind.isDynamic() || generic.iter().any(|other| *kind == **other) {
        FileKind::Unknown
    } else {
        FileKind::Document
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_system_knows_its_own_applications() {
        let apps = SystemWorkspace.applications();
        for app_id in ["com.apple.finder", "com.apple.Safari", "com.apple.systempreferences", "com.apple.Terminal"] {
            let app = apps.iter().find(|app| app.app_id.as_deref() == Some(app_id));
            let app = app.unwrap_or_else(|| panic!("{app_id}"));
            assert!(!app.name.is_empty() && !app.name.ends_with(".app"), "{app:?}");
            assert!(Path::new(&app.location).is_dir());
        }
        let page = SystemWorkspace.default_application(&OpenTarget::Web("https://example.com/中文".into()));
        assert!(page.is_some());
    }

    #[test]
    fn files_are_what_the_system_says_they_are() {
        let folder = tempfile::tempdir().unwrap();
        let file = |name: &str, mode: u32| {
            let path = folder.path().join(name);
            fs::write(&path, "x").unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(mode)).unwrap();
            path
        };
        let kind = |path: &Path| SystemWorkspace.inspect(path).unwrap().kind;
        for name in ["notes.txt", "报告.pdf", "photo.jpg"] {
            assert_eq!(kind(&file(name, 0o755)), FileKind::Document, "{name}");
        }
        for name in ["run.command", "run.sh", "script.py", "link.webloc"] {
            assert_eq!(kind(&file(name, 0o644)), FileKind::Runnable, "{name}");
        }
        for name in ["plain", "a.unknownkind"] {
            let facts = SystemWorkspace.inspect(&file(name, 0o644)).unwrap();
            assert_eq!((facts.kind, facts.is_executable, facts.is_folder), (FileKind::Unknown, false, false), "{name}");
        }
        assert!(SystemWorkspace.inspect(&file("tool", 0o755)).unwrap().is_executable);
        assert_eq!(kind(Path::new("/System/Applications/Calculator.app")), FileKind::Runnable);
        let facts = SystemWorkspace.inspect(folder.path()).unwrap();
        assert!(facts.is_folder && !facts.is_executable && facts.kind != FileKind::Runnable);

        // 沿着链接看真正指向的。
        let link = folder.path().join("innocent.txt");
        std::os::unix::fs::symlink(folder.path().join("run.sh"), &link).unwrap();
        let facts = SystemWorkspace.inspect(&link).unwrap();
        assert!(facts.path.ends_with("run.sh") && facts.kind == FileKind::Runnable);
        let missing = SystemWorkspace.inspect(&folder.path().join("missing.txt"));
        assert_eq!(missing.unwrap_err().kind(), io::ErrorKind::NotFound);
    }
}
