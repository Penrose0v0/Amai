//! 可以按名字打开的应用，与打开应用、文件、网址。

use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::{Component, Path, PathBuf, Prefix};
use std::thread;

use amai_node_core::platform::{FileFacts, FileKind, InstalledApp, OpenError, OpenTarget, WindowListSource, Workspace};
use windows::Win32::System::Com::{
    CLSCTX_LOCAL_SERVER, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE, CoAllowSetForegroundWindow,
    CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize,
};
use windows::Win32::UI::Shell::{
    ASSOCF_INIT_IGNOREUNKNOWN, ASSOCSTR, ASSOCSTR_APPID, ASSOCSTR_EXECUTABLE, ASSOCSTR_FRIENDLYAPPNAME,
    ApplicationActivationManager, AssocIsDangerous, AssocQueryStringW, IApplicationActivationManager, IShellItem,
    IShellItemArray, SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SHCreateItemFromParsingName,
    SHCreateShellItemArrayFromShellItem, SHELLEXECUTEINFOW, SIGDN, SIGDN_NORMALDISPLAY, SIGDN_PARENTRELATIVEPARSING,
    ShellExecuteExW,
};
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
use windows::core::{HSTRING, PCWSTR, PWSTR, Result as SystemResult};

use crate::windows::apartment::join_multithreaded;
use crate::windows::apps::{for_each_in_start_menu, system_folders, target as shortcut_target};
use crate::windows::process::executable;
use crate::windows::windows::{DesktopWindows, program_name};

/// 开始菜单里的一项的位置以它开头，后面是打包应用的 AUMID 或快捷方式的标识。
const START_MENU: &str = r"shell:AppsFolder\";
/// 系统为那种文件选的应用：由系统按它自己的登记打开，不必知道装在哪里。
const DEFAULT: &str = "default";
/// 文件资源管理器在开始菜单里不指向任何文件。
const EXPLORER: &str = "Microsoft.Windows.Explorer";

#[derive(Clone, Copy, Debug, Default)]
pub struct SystemWorkspace;

impl Workspace for SystemWorkspace {
    fn applications(&self) -> Vec<InstalledApp> {
        join_multithreaded();
        let mut apps = Vec::new();
        let mut programs = HashSet::new();
        let read = for_each_in_start_menu(|item| {
            let Some((app, program)) = describe(item) else { return };
            programs.extend(program.map(|program| program.to_lowercase()));
            apps.push(app);
        });
        if let Err(error) = read {
            tracing::warn!(target: "device_control", code = error.code().0, "could not list the applications");
        }
        // 正在运行而开始菜单里没有的。
        let windows = DesktopWindows::default().snapshot().map(|snapshot| snapshot.windows).unwrap_or_default();
        let pids: HashSet<u32> = windows.iter().filter(|window| window.layer == 0).map(|window| window.pid).collect();
        for path in pids.into_iter().filter(|pid| *pid != 0).filter_map(executable) {
            // 打包应用从安装位置直接启动会失去身份；它们都在开始菜单里。
            let is_packaged = path.components().any(|part| part.as_os_str().eq_ignore_ascii_case("WindowsApps"));
            let location = path.to_string_lossy().into_owned();
            if !is_packaged && programs.insert(location.to_lowercase()) {
                apps.extend(program(&location));
            }
        }
        apps
    }

    fn default_application(&self, target: &OpenTarget) -> Option<InstalledApp> {
        let kind = match target {
            OpenTarget::File(path) if path.is_dir() => return program(&explorer()?).map(as_default),
            OpenTarget::File(path) => format!(".{}", path.extension()?.to_str()?),
            OpenTarget::Web(address) => address.split_once(':')?.0.to_lowercase(),
        };
        let kind = HSTRING::from(kind);
        let packaged = association(&kind, ASSOCSTR_APPID).filter(|app_id| is_packaged(app_id));
        let path = association(&kind, ASSOCSTR_EXECUTABLE);
        let file = path.as_deref().and_then(file_name);
        // 说不出是哪个应用时，核心判断不了它会不会执行打开的东西。
        let app_id = packaged.or_else(|| file.map(str::to_owned))?;
        let name = association(&kind, ASSOCSTR_FRIENDLYAPPNAME);
        let name = name.or_else(|| program_name(&HSTRING::from(path.as_deref()?))).unwrap_or_else(|| app_id.clone());
        let file_name = file.map(without_extension);
        Some(as_default(InstalledApp { name, file_name, app_id: Some(app_id), location: String::new() }))
    }

    fn open(&self, target: Option<&OpenTarget>, app: &InstalledApp) -> Result<(), OpenError> {
        // 外壳的扩展多数只能在单线程套间里用，调用者的线程不是：另起一个。
        let opened = thread::scope(|scope| scope.spawn(|| open(target, &app.location)).join());
        match opened {
            Ok(Some(Ok(()))) => Ok(()),
            Ok(Some(Err(error))) => {
                tracing::warn!(target: "device_control", code = error.code().0, "the shell refused to open something");
                Err(OpenError)
            }
            _ => Err(OpenError),
        }
    }

    fn inspect(&self, path: &Path) -> io::Result<FileFacts> {
        // 链接、短文件名（`PROGRA~1`）与挂载点都换成真正的位置。
        let path = local_path(&path.canonicalize()?).ok_or(io::ErrorKind::PermissionDenied)?;
        let is_folder = fs::metadata(&path)?.is_dir();
        Ok(FileFacts { kind: kind(&path), is_folder, is_executable: false, path })
    }
}

// MARK: 应用

/// 开始菜单里的一项，与它指向的程序。指向文档、网页与说明的快捷方式不算应用。
fn describe(item: &IShellItem) -> Option<(InstalledApp, Option<String>)> {
    let id = shown(item, SIGDN_PARENTRELATIVEPARSING)?;
    let name = shown(item, SIGDN_NORMALDISPLAY)?;
    let location = format!("{START_MENU}{id}");
    if is_packaged(&id) {
        return Some((InstalledApp { name, file_name: None, app_id: Some(id), location }, None));
    }
    let program = if id == EXPLORER { explorer()? } else { shortcut_target(item)?.to_string_lossy() };
    let file = file_name(&program).filter(|file| is_program(file))?;
    let app = InstalledApp { name, file_name: Some(without_extension(file)), app_id: Some(file.to_owned()), location };
    Some((app, Some(program)))
}

fn program(path: &str) -> Option<InstalledApp> {
    let file = file_name(path).filter(|file| is_program(file))?;
    Some(InstalledApp {
        name: program_name(&HSTRING::from(path))?,
        file_name: Some(without_extension(file)),
        app_id: Some(file.to_owned()),
        location: path.to_owned(),
    })
}

fn as_default(app: InstalledApp) -> InstalledApp {
    InstalledApp { location: DEFAULT.to_owned(), ..app }
}

fn explorer() -> Option<String> {
    Some(format!(r"{}\explorer.exe", system_folders().last()?))
}

/// AUMID 是"包!应用"。
fn is_packaged(app_id: &str) -> bool {
    app_id.contains('!')
}

fn file_name(path: &str) -> Option<&str> {
    path.rsplit('\\').next().filter(|file| !file.is_empty())
}

fn is_program(file: &str) -> bool {
    Path::new(file).extension().is_some_and(|extension| extension.eq_ignore_ascii_case("exe"))
}

fn without_extension(file: &str) -> String {
    Path::new(file).file_stem().map(|stem| stem.to_string_lossy().into_owned()).unwrap_or_default()
}

fn shown(item: &IShellItem, form: SIGDN) -> Option<String> {
    // SAFETY: 返回的字符串由调用者释放，复制之后立即释放。
    unsafe {
        let name = item.GetDisplayName(form).ok()?;
        let copied = name.to_string().ok();
        CoTaskMemFree(Some(name.0.cast()));
        copied.filter(|name| !name.is_empty())
    }
}

/// 系统怎样打开这种扩展名（`.txt`）或地址（`http`）。没有登记时为 `None`，不算上"选择打开方式"。
fn association(kind: &HSTRING, what: ASSOCSTR) -> Option<String> {
    let mut buffer = [0u16; 1024];
    let mut length = buffer.len() as u32;
    let into = Some(PWSTR(buffer.as_mut_ptr()));
    // SAFETY: 缓冲区的长度照实给出；写回的内容以 0 结尾，放不下时返回的不是成功。
    let found = unsafe { AssocQueryStringW(ASSOCF_INIT_IGNOREUNKNOWN, what, kind, None, into, &mut length) };
    if found.0 != 0 {
        return None;
    }
    let length = buffer.iter().position(|unit| *unit == 0)?;
    Some(String::from_utf16_lossy(&buffer[..length])).filter(|answer| !answer.is_empty())
}

// MARK: 文件

/// 去掉 `\\?\`：外壳的接口多数不认。只认盘符开头的，网络上的与设备都不算。
fn local_path(path: &Path) -> Option<PathBuf> {
    let mut components = path.components();
    let Some(Component::Prefix(prefix)) = components.next() else { return None };
    let (Prefix::VerbatimDisk(drive) | Prefix::Disk(drive)) = prefix.kind() else { return None };
    let mut local = PathBuf::from(format!("{}:\\", char::from(drive)));
    local.extend(components.filter(|part| *part != Component::RootDir));
    Some(local)
}

fn kind(path: &Path) -> FileKind {
    let Some(extension) = path.extension().map(|extension| extension.to_string_lossy()) else {
        return FileKind::Unknown;
    };
    // 名字以 `.{…}` 结尾的文件夹，外壳当作那个标识代表的对象，不当作文件夹。
    let is_shell_object = extension.starts_with('{');
    // SAFETY: 没有前提。名单来自系统与组策略。
    let is_dangerous = unsafe { AssocIsDangerous(&HSTRING::from(format!(".{extension}"))) }.as_bool();
    if is_shell_object || is_dangerous { FileKind::Runnable } else { FileKind::Document }
}

// MARK: 打开

/// 离开时归还线程的套间。
struct SingleThreaded;

impl SingleThreaded {
    fn enter() -> SystemResult<Self> {
        // SAFETY: 成功时与 `CoUninitialize` 成对。
        unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE) }.ok().map(|()| Self)
    }
}

impl Drop for SingleThreaded {
    fn drop(&mut self) {
        // SAFETY: 只在 `enter` 成功后构造，没有离开那个线程。
        unsafe { CoUninitialize() };
    }
}

/// `None`：应用已经不在了。
fn open(target: Option<&OpenTarget>, location: &str) -> Option<SystemResult<()>> {
    let _apartment = match SingleThreaded::enter() {
        Ok(apartment) => apartment,
        Err(error) => return Some(Err(error)),
    };
    let Some(target) = target else { return Some(execute(&HSTRING::from(location), None)) };
    let argument = argument(target);
    if location == DEFAULT {
        return Some(execute(&argument, None));
    }
    let program = match location.strip_prefix(START_MENU) {
        Some(app_id) if is_packaged(app_id) => return Some(activate(app_id, target, &argument)),
        Some(EXPLORER) => HSTRING::from(explorer()?),
        Some(_) => {
            // SAFETY: 没有前提。
            let item: IShellItem = unsafe { SHCreateItemFromParsingName(&HSTRING::from(location), None) }.ok()?;
            shortcut_target(&item)?
        }
        None => HSTRING::from(location),
    };
    Some(execute(&program, Some(&quoted(&argument))))
}

fn argument(target: &OpenTarget) -> HSTRING {
    match target {
        OpenTarget::File(path) => HSTRING::from(path.as_path()),
        // 登记的命令把地址放在引号里：里面不能再有引号。
        OpenTarget::Web(address) => HSTRING::from(address.replace('"', "%22")),
    }
}

/// 作为一个参数。结尾的反斜杠（`C:\`）会让后面的引号不再是引号。
fn quoted(argument: &HSTRING) -> HSTRING {
    let argument = argument.to_os_string();
    let mut quoted = std::ffi::OsString::from("\"");
    quoted.push(&argument);
    if argument.as_encoded_bytes().ends_with(b"\\") {
        quoted.push("\\");
    }
    quoted.push("\"");
    HSTRING::from(quoted)
}

/// 与双击一样，但打不开时不弹出说明。程序要求管理员权限时系统照样询问用户，由用户决定。
fn execute(file: &HSTRING, parameters: Option<&HSTRING>) -> SystemResult<()> {
    let mut request = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
        // 这个线程随后就结束，要等启动做完。
        fMask: SEE_MASK_FLAG_NO_UI | SEE_MASK_NOASYNC,
        lpFile: PCWSTR(file.as_ptr()),
        lpParameters: parameters.map_or(PCWSTR::null(), |parameters| PCWSTR(parameters.as_ptr())),
        nShow: SW_SHOWNORMAL.0,
        ..Default::default()
    };
    // SAFETY: 结构的大小照实给出；字符串以 0 结尾，在调用期间有效。
    unsafe { ShellExecuteExW(&mut request) }
}

/// 用指定的打包应用打开。它没有登记能打开这种东西时失败。
fn activate(app_id: &str, target: &OpenTarget, argument: &HSTRING) -> SystemResult<()> {
    let app_id = HSTRING::from(app_id);
    // SAFETY: 各个对象由引用计数管理，在释放之后套间才离开。
    unsafe {
        let item: IShellItem = SHCreateItemFromParsingName(argument, None)?;
        let items: IShellItemArray = SHCreateShellItemArrayFromShellItem(&item)?;
        let manager: IApplicationActivationManager =
            CoCreateInstance(&ApplicationActivationManager, None, CLSCTX_LOCAL_SERVER)?;
        // 把"可以显示到前面"的资格转给它；我们自己没有时不成功，应用照样打开。
        let _ = CoAllowSetForegroundWindow(&manager, None);
        match target {
            OpenTarget::File(_) => manager.ActivateForFile(&app_id, &items, None)?,
            OpenTarget::Web(_) => manager.ActivateForProtocol(&app_id, &items)?,
        };
    }
    Ok(())
}

/// 不打开任何东西。
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_system_knows_its_own_applications() {
        let apps = SystemWorkspace.applications();
        let find = |file: &str| {
            let is_it = |app: &&InstalledApp| app.app_id.as_deref().is_some_and(|id| id.eq_ignore_ascii_case(file));
            apps.iter().find(is_it).unwrap_or_else(|| panic!("{file} is not listed"))
        };
        for file in ["explorer.exe", "powershell.exe", "cmd.exe"] {
            let app = find(file);
            assert!(!app.name.is_empty() && !app.name.ends_with(".exe"), "{app:?}");
            assert_eq!(app.file_name.as_deref().map(str::to_lowercase), file.strip_suffix(".exe").map(str::to_owned));
        }
        // 打包应用按 AUMID 认；每一项都打得开。
        assert!(apps.iter().any(|app| app.app_id.as_deref().is_some_and(is_packaged)));
        assert!(apps.iter().all(|app| app.app_id.is_some() && !app.location.is_empty()));
    }

    #[test]
    fn the_default_application_is_named_and_identified() {
        let of = |target| SystemWorkspace.default_application(&target);
        for target in [
            OpenTarget::Web("https://example.com/中文".into()),
            OpenTarget::File(r"C:\nowhere\notes.txt".into()),
            OpenTarget::File(system_folders().last().unwrap().into()),
        ] {
            let app = of(target.clone()).unwrap_or_else(|| panic!("{target:?}"));
            assert!(app.app_id.is_some() && !app.name.is_empty() && app.location == DEFAULT, "{app:?}");
        }
        for path in [r"C:\nowhere\notes.amai-no-such-kind", r"C:\nowhere\notes"] {
            assert_eq!(of(OpenTarget::File(path.into())), None, "{path}");
        }
    }

    #[test]
    fn files_are_what_the_system_says_they_are() {
        let folder = tempfile::tempdir().unwrap();
        let inspect = |name: &str| {
            let path = folder.path().join(name);
            fs::write(&path, "x").unwrap();
            SystemWorkspace.inspect(&path).unwrap()
        };
        for name in ["notes.txt", "报告.pdf", "photo.jpg"] {
            assert_eq!(inspect(name).kind, FileKind::Document, "{name}");
        }
        for name in ["run.exe", "run.BAT", "run.vbs", "link.lnk", "setup.msi", "run.scr"] {
            assert_eq!(inspect(name).kind, FileKind::Runnable, "{name}");
        }
        assert_eq!(inspect("plain").kind, FileKind::Unknown);
        let facts = inspect("notes.txt");
        assert!(!facts.is_folder && !facts.is_executable && !facts.path.to_string_lossy().starts_with(r"\\"));
        assert!(facts.path.is_file());

        let shell_object = folder.path().join("innocent.{21EC2020-3AEA-1069-A2DD-08002B30309D}");
        fs::create_dir(&shell_object).unwrap();
        assert_eq!(SystemWorkspace.inspect(&shell_object).unwrap().kind, FileKind::Runnable);
        assert!(SystemWorkspace.inspect(folder.path()).unwrap().is_folder);
        let missing = SystemWorkspace.inspect(&folder.path().join("missing.txt"));
        assert_eq!(missing.unwrap_err().kind(), io::ErrorKind::NotFound);
    }

    #[test]
    fn only_paths_on_a_drive_are_local() {
        let local = |path: &str| local_path(Path::new(path));
        assert_eq!(local(r"\\?\C:\Users\a\b.txt"), Some(r"C:\Users\a\b.txt".into()));
        assert_eq!(local(r"\\?\D:\"), Some(r"D:\".into()));
        for path in [r"\\?\UNC\server\share\a.txt", r"\\server\share\a.txt", r"\\.\PhysicalDrive0", r"a.txt"] {
            assert_eq!(local(path), None, "{path}");
        }
    }

    #[test]
    fn what_is_opened_stays_one_argument() {
        let quoted = |target| quoted(&argument(&target)).to_string_lossy();
        assert_eq!(quoted(OpenTarget::File(r"C:\a b\c.txt".into())), r#""C:\a b\c.txt""#);
        assert_eq!(quoted(OpenTarget::File(r"C:\".into())), r#""C:\\""#);
        let address = r#"https://example.com/" --run "x"#;
        assert_eq!(quoted(OpenTarget::Web(address.into())), r#""https://example.com/%22 --run %22x""#);
    }
}
