use std::sync::Mutex;

use amai_contract::hub::DeviceFailureReason as Reason;

use super::*;
use crate::platform::OpenError;

struct FakeWorkspace {
    installed: Vec<InstalledApp>,
    handler: Mutex<Option<InstalledApp>>,
    fails: Mutex<bool>,
    opened: Mutex<Vec<(Option<OpenTarget>, String)>>,
}

fn app(name: &str, app_id: &str, file: &str) -> InstalledApp {
    InstalledApp {
        name: name.into(),
        file_name: Some(file.into()),
        app_id: Some(app_id.into()),
        location: format!("/Applications/{file}.app"),
    }
}

impl Workspace for FakeWorkspace {
    fn applications(&self) -> Vec<InstalledApp> {
        self.installed.clone()
    }

    fn default_application(&self, _: &OpenTarget) -> Option<InstalledApp> {
        self.handler.lock().unwrap().clone()
    }

    fn open(&self, target: Option<&OpenTarget>, app: &InstalledApp) -> Result<(), OpenError> {
        if *self.fails.lock().unwrap() {
            return Err(OpenError);
        }
        self.opened.lock().unwrap().push((target.cloned(), app.name.clone()));
        Ok(())
    }

    /// 真的看文件，类型按扩展名猜。
    fn inspect(&self, path: &Path) -> io::Result<FileFacts> {
        let path = path.canonicalize()?;
        let data = path.metadata()?;
        #[cfg(unix)]
        let is_executable = std::os::unix::fs::PermissionsExt::mode(&data.permissions()) & 0o111 != 0;
        #[cfg(not(unix))]
        let is_executable = false;
        let kind = match path.extension().and_then(|extension| extension.to_str()) {
            Some("sh" | "py") => FileKind::Runnable,
            Some("txt" | "pdf" | "jpg") => FileKind::Document,
            _ => FileKind::Unknown,
        };
        Ok(FileFacts { path, is_folder: data.is_dir(), is_executable, kind })
    }
}

struct Rig {
    workspace: Arc<FakeWorkspace>,
    opener: Opener,
    folder: tempfile::TempDir,
}

impl Rig {
    fn new() -> Self {
        let installed = vec![
            app("访达", "com.apple.finder", "Finder"),
            app("Google Chrome", "com.google.Chrome", "Google Chrome"),
            app("Microsoft Word", "com.microsoft.Word", "Microsoft Word"),
            app("Microsoft Excel", "com.microsoft.Excel", "Microsoft Excel"),
            app("终端", "com.apple.Terminal", "Terminal"),
            app("预览", "com.apple.Preview", "Preview"),
        ];
        let workspace = Arc::new(FakeWorkspace {
            handler: Mutex::new(Some(installed[5].clone())),
            installed,
            fails: Mutex::default(),
            opened: Mutex::default(),
        });
        let folder = tempfile::tempdir().unwrap();
        let home = folder.path().canonicalize().unwrap();
        // Windows 给出的是 `\\?\` 开头的写法。
        let home = home.to_str().unwrap().trim_start_matches(r"\\?\").into();
        Self { opener: Opener { workspace: workspace.clone(), home }, workspace, folder }
    }

    fn open(&self, action: OpenAction) -> Result<String, Failure> {
        self.opener.open(&action)
    }

    fn reason(&self, action: OpenAction) -> Option<Reason> {
        self.open(action).err().map(|failure| failure.reason)
    }

    fn file(&self, name: &str, executable: bool) -> String {
        let path = self.folder.path().join(name);
        std::fs::write(&path, "x").unwrap();
        #[cfg(unix)]
        if executable {
            std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        }
        let _ = executable;
        path.to_str().unwrap().to_owned()
    }

    fn opened(&self) -> Vec<(Option<OpenTarget>, String)> {
        self.workspace.opened.lock().unwrap().clone()
    }
}

fn application(name: &str) -> OpenAction {
    OpenAction { application: name.into(), ..Default::default() }
}

fn path(application: &str, path: &str) -> OpenAction {
    OpenAction { application: application.into(), target: Some(Target::Path(path.into())), ..Default::default() }
}

fn web(application: &str, address: &str) -> OpenAction {
    OpenAction { application: application.into(), target: Some(Target::Url(address.into())), ..Default::default() }
}

#[test]
fn applications_are_found_in_either_language_by_identifier_or_by_an_unmistakable_part_of_the_name() {
    let extension = if cfg!(windows) { ".exe" } else { ".app" };
    for (wanted, name) in [
        ("Finder", "访达"),
        ("访达", "访达"),
        ("google chrome", "Google Chrome"),
        ("Chrome", "Google Chrome"),
        (&format!("Microsoft Word{extension}"), "Microsoft Word"),
        ("com.apple.Preview", "预览"),
        ("Terminal", "终端"),
        ("Ｗｏｒｄ", "Microsoft Word"),
        ("Wörd", "Microsoft Word"),
    ] {
        let rig = Rig::new();
        assert_eq!(rig.open(application(wanted)).as_deref(), Ok(name), "{wanted}");
        assert_eq!(rig.opened(), [(None, name.to_owned())]);
    }
}

#[test]
fn an_application_that_is_not_there_or_could_be_several_is_not_guessed() {
    let rig = Rig::new();
    assert_eq!(rig.reason(application("Photoshop")), Some(Reason::NotFound));
    let failure = rig.open(application("Microsoft")).unwrap_err();
    assert!(failure.reason == Reason::NotFound && failure.message.contains("Microsoft Word, Microsoft Excel"));
    assert_eq!(rig.reason(application("  ")), Some(Reason::NotFound));
    assert_eq!(rig.reason(application("Chro\u{200B}me")), Some(Reason::Blocked));
    assert_eq!(rig.reason(OpenAction::default()), Some(Reason::Unspecified));
    assert!(rig.opened().is_empty());
}

#[test]
fn only_http_and_https_pages_are_opened() {
    let rig = Rig::new();
    for (address, opened) in [
        ("https://example.com/a?b=c", "https://example.com/a?b=c"),
        ("HTTP://例え.jp/報告 1", "HTTP://例え.jp/報告%201"),
    ] {
        assert_eq!(rig.open(web("", address)).as_deref(), Ok("预览"));
        assert_eq!(rig.opened().last().unwrap().0, Some(OpenTarget::Web(opened.into())));
    }
    let refused = [
        "file:///etc/passwd",
        "javascript:alert(1)",
        "ssh://host",
        "x-apple.systempreferences:",
        "https://",
        "example.com",
        "",
        r"\\server\share",
        "https:example.com",
    ];
    for address in refused {
        assert_eq!(rig.reason(web("", address)), Some(Reason::Unspecified), "{address}");
    }
    assert_eq!(rig.reason(web("", "https://example.com/\u{202E}gpj.exe")), Some(Reason::Blocked));
}

#[test]
fn files_and_folders_are_opened_but_not_what_runs() {
    let rig = Rig::new();
    let folder = rig.folder.path().to_str().unwrap().to_owned();
    for path_name in [
        folder.clone(),
        rig.file("notes.txt", false),
        rig.file("报告.pdf", false),
        rig.file("photo.jpg", true),
        rig.file("README", false),
    ] {
        assert_eq!(rig.reason(path("", &path_name)), None, "{path_name}");
    }
    let refused: &[(&str, bool)] = if cfg!(windows) {
        &[("run.EXE", false), ("a.bat", false), ("b.ps1", false), ("c.lnk", false), ("d.msi", false), ("e.iso", false)]
    } else {
        &[
            ("run.command", false),
            ("run.sh", false),
            ("tool", true),
            ("script.py", false),
            ("setup.pkg", false),
            ("link.webloc", false),
            ("a.workflow", false),
            ("b.JAR", false),
            ("profile.mobileconfig", false),
            ("c.unknownkind", true),
            ("d.terminal", false),
        ]
    };
    for (name, executable) in refused {
        assert_eq!(rig.reason(path("", &rig.file(name, *executable))), Some(Reason::Blocked), "{name}");
    }
    assert_eq!(rig.reason(path("", &format!("{folder}/missing.txt"))), Some(Reason::NotFound));
    assert_eq!(rig.reason(path("", "notes.txt")), Some(Reason::Unspecified));
    assert_eq!(rig.reason(path("", "~someone/notes.txt")), Some(Reason::Unspecified));
    assert_eq!(rig.reason(path("Preview", "~")), None);
    let home = rig.opener.home.canonicalize().unwrap();
    assert_eq!(rig.opened().last().unwrap().0, Some(OpenTarget::File(home)));
}

/// 换个名字的链接也认得出来。
#[cfg(unix)]
#[test]
fn a_link_is_judged_by_what_it_points_to() {
    let rig = Rig::new();
    let link = rig.folder.path().join("innocent.txt");
    std::os::unix::fs::symlink(rig.file("run.sh", false), &link).unwrap();
    assert_eq!(rig.reason(path("", link.to_str().unwrap())), Some(Reason::Blocked));
}

#[cfg(windows)]
#[test]
fn only_plain_paths_on_local_drives_are_accepted() {
    let rig = Rig::new();
    let home = rig.opener.home.to_str().unwrap().to_owned();
    for accepted in [r"C:\Users", "C:/Users", r"~\a.txt", "~/a b.txt"] {
        assert!(rig.opener.absolute(accepted).is_ok(), "{accepted}");
    }
    let stream = format!(r"{home}\notes.txt:evil");
    for refused in [
        r"\\server\share\a.txt",
        "//server/share",
        r"\\?\C:\a.txt",
        r"\\.\pipe\x",
        r"C:a.txt",
        r"\a.txt",
        r"~\C:\a.txt",
        &stream,
        r"~\notes.txt:evil",
    ] {
        assert_eq!(
            rig.opener.absolute(refused).map_err(|failure| failure.reason),
            Err(Reason::Unspecified),
            "{refused}"
        );
    }
    rig.file("run.bat", false);
    assert_eq!(rig.reason(path("", &format!(r"{home}\run.bat. "))), Some(Reason::Blocked));
}

#[test]
fn a_terminal_may_be_opened_but_not_asked_to_open_something() {
    let rig = Rig::new();
    assert_eq!(rig.reason(application("Terminal")), None);
    assert_eq!(rig.reason(path("Terminal", "~")), Some(Reason::Blocked));
    assert_eq!(rig.reason(web("Terminal", "https://example.com")), Some(Reason::Blocked));
    *rig.workspace.handler.lock().unwrap() = Some(rig.workspace.installed[4].clone());
    assert_eq!(rig.reason(path("", "~")), Some(Reason::Blocked));
    *rig.workspace.handler.lock().unwrap() = None;
    assert_eq!(rig.reason(path("", "~")), Some(Reason::NotFound));
    *rig.workspace.fails.lock().unwrap() = true;
    assert_eq!(rig.reason(application("Finder")), Some(Reason::Unspecified));
}
