//! 打开应用、文件、文件夹与网址。
//!
//! 这项能力可以设成不再询问，所以不能借它执行程序：不打开可执行文件、脚本、安装包与快捷方式，不用终端类应用打开任何
//! 东西；应用只认装在系统认可的位置的（或已经在运行的），不认下载文件夹里的。

use std::io;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use amai_contract::hub::OpenAction;
use amai_contract::hub::open_action::Target;
use http::Uri;
use unicode_normalization::UnicodeNormalization;
use unicode_normalization::char::is_combining_mark;

use super::apps::runs_commands;
use super::failure::Failure;
use super::text::require_plain;
use crate::platform::{FileFacts, FileKind, InstalledApp, OpenTarget, Workspace};

/// 本机的叫法，写在给 Agent 的说明里。
const COMPUTER: &str = if cfg!(windows) { "PC" } else { "Mac" };

#[derive(Clone)]
pub(super) struct Opener {
    pub workspace: Arc<dyn Workspace>,
    pub home: PathBuf,
}

impl Opener {
    /// 返回实际打开它的应用的名字。会阻塞。
    pub fn open(&self, action: &OpenAction) -> Result<String, Failure> {
        let OpenAction { application, target, .. } = action;
        let target = match target {
            Some(Target::Path(path)) => Some(OpenTarget::File(self.file(path)?)),
            Some(Target::Url(address)) => Some(OpenTarget::Web(web_page(address)?)),
            None => None,
        };
        let app = match &target {
            _ if !application.is_empty() => self.find(application)?,
            Some(target) => self.workspace.default_application(target).ok_or_else(|| {
                Failure::not_found(format!("No application on this {COMPUTER} opens that kind of file."))
            })?,
            None => return Err(Failure::other("Nothing to open was given.")),
        };
        if target.is_some() && runs_commands(app.app_id.as_deref()) {
            return Err(Failure::blocked(format!(
                "{} can run what it opens. Use run_command instead, so that the user can approve the command.",
                app.name
            )));
        }
        let opened = self.workspace.open(target.as_ref(), &app);
        opened.map_err(|_| Failure::other(format!("{} could not be opened.", app.name)))?;
        Ok(app.name)
    }

    // MARK: 应用

    fn find(&self, wanted: &str) -> Result<InstalledApp, Failure> {
        require_plain(wanted)?;
        let apps = self.workspace.applications();
        let name = fold(wanted.strip_suffix(if cfg!(windows) { ".exe" } else { ".app" }).unwrap_or(wanted));
        let names = |app: &InstalledApp| [Some(fold(&app.name)), app.file_name.as_deref().map(fold)];
        let is_exact = |app: &&InstalledApp| {
            app.app_id.as_deref().is_some_and(|app_id| fold(app_id) == name)
                || names(app).into_iter().flatten().any(|candidate| candidate == name)
        };
        if let Some(app) = apps.iter().find(is_exact) {
            return Ok(app.clone());
        }
        // 名字的一部分（"Chrome"、"Studio Code"），且只有一个应用符合。
        let words: Vec<&str> = name.split_whitespace().collect();
        let mut similar: Vec<&InstalledApp> = Vec::new();
        for app in &apps {
            let matches = |candidate: String| words.iter().all(|word| candidate.contains(word));
            if !words.is_empty()
                && names(app).into_iter().flatten().any(matches)
                && !similar.iter().any(|other| other.location == app.location)
            {
                similar.push(app);
            }
        }
        match similar.as_slice() {
            [app] => Ok((*app).clone()),
            [] => Err(Failure::not_found("There is no application with that name.")),
            several => {
                let names: Vec<&str> = several.iter().take(5).map(|app| &*app.name).collect();
                let hint = names.join(", ");
                Err(Failure::not_found(format!("There is no application with that name. Similar: {hint}.")))
            }
        }
    }

    // MARK: 目标

    fn file(&self, path: &str) -> Result<PathBuf, Failure> {
        const REFUSED: &str = "Programs, scripts, installers and shortcuts cannot be opened this way. \
            Give an application by name, or use run_command.";
        let path = self.absolute(path)?;
        // 先看写下来的名字：链接指向的可能是别的。
        if has_runnable_extension(&path) {
            return Err(Failure::blocked(REFUSED));
        }
        let facts = self.workspace.inspect(&path).map_err(|error| match error.kind() {
            io::ErrorKind::NotFound | io::ErrorKind::NotADirectory => {
                Failure::not_found("There is nothing at that path.")
            }
            // 看不出是什么的不打开。
            _ => Failure::blocked("Amai could not tell what is at that path."),
        })?;
        if can_run(&facts) { Err(Failure::blocked(REFUSED)) } else { Ok(facts.path) }
    }

    /// 绝对路径；`~` 代表用户的主目录。
    pub fn absolute(&self, path: &str) -> Result<PathBuf, Failure> {
        require_plain(path)?;
        let in_home = path.strip_prefix('~').filter(|rest| rest.is_empty() || rest.starts_with(is_separator));
        let path = match in_home {
            Some(rest) => self.home.join(rest.trim_start_matches(is_separator)),
            None => PathBuf::from(path),
        };
        // Windows 上接一个带盘符的路径会整个换掉前面的。
        let left_home = in_home.is_some() && !path.starts_with(&self.home);
        if is_local_and_absolute(&path) && !left_home {
            Ok(path)
        } else {
            Err(Failure::other("The path must be absolute or start with ~/."))
        }
    }
}

fn is_separator(character: char) -> bool {
    character == '/' || (cfg!(windows) && character == '\\')
}

/// Windows 上只认盘符开头的：网络路径（`\\server\share`）会让这台电脑去连别人的服务器并交出登录凭据，设备路径（`\\.\`）
/// 不是文件。冒号后面跟着别的（`a.txt:b`）是藏在文件里的另一个数据流。
fn is_local_and_absolute(path: &Path) -> bool {
    if !cfg!(windows) {
        return path.is_absolute();
    }
    let mut components = path.components();
    let drive = matches!(components.next(), Some(Component::Prefix(prefix))
        if matches!(prefix.kind(), std::path::Prefix::Disk(_)));
    let has_stream = |part: Component| part.as_os_str().to_string_lossy().contains(':');
    drive && components.next() == Some(Component::RootDir) && !components.any(has_stream)
}

/// 完整的 http 与 https 地址。
fn web_page(address: &str) -> Result<String, Failure> {
    require_plain(address)?;
    let address = address.trim().replace(' ', "%20");
    // 只检查结构。`Uri` 不认非 ASCII 的字符，而浏览器认（中文的路径与域名）：检查时换成一个普通的字母。
    let shape = address.replace(|character: char| !character.is_ascii(), "x");
    let uri: Option<Uri> = shape.parse().ok();
    let is_web = uri.is_some_and(|uri| {
        matches!(uri.scheme_str(), Some("http" | "https")) && uri.host().is_some_and(|host| !host.is_empty())
    });
    if is_web { Ok(address) } else { Err(Failure::other("Only complete http and https addresses can be opened.")) }
}

/// 不分大小写、全角半角与声调符号。
fn fold(text: &str) -> String {
    text.trim().nfkd().filter(|character| !is_combining_mark(*character)).collect::<String>().to_lowercase()
}

/// 打开它会不会执行什么：程序、脚本、安装包、配置描述文件，以及会转到别处的快捷方式。
fn can_run(facts: &FileFacts) -> bool {
    if has_runnable_extension(&facts.path) {
        return true;
    }
    match facts.kind {
        FileKind::Runnable => true,
        FileKind::Document => false,
        // 有执行权限而看不出是哪种文档：多半是没有扩展名的程序。有执行权限的图片、PDF 很常见（从 U 盘拷来的），照常打开。
        FileKind::Unknown => !facts.is_folder && facts.is_executable,
    }
}

fn has_runnable_extension(path: &Path) -> bool {
    // Windows 打开时会去掉名字结尾的点与空格。
    let name = path.file_name().map(|name| name.to_string_lossy().trim_end_matches(['.', ' ']).to_lowercase());
    let extension = name.as_deref().and_then(|name| name.rsplit_once('.')).map(|(_, extension)| extension);
    extension.is_some_and(|extension| RUNNABLE.contains(&extension))
}

/// 系统的类型判断（UTType）认不全的。
#[cfg(not(windows))]
const RUNNABLE: &[&str] = &[
    "app",
    "command",
    "tool",
    "terminal",
    "workflow",
    "action",
    "scpt",
    "scptd",
    "applescript",
    "shortcut",
    "jar",
    "jnlp",
    "pkg",
    "mpkg",
    "prefpane",
    "saver",
    "service",
    "mobileconfig",
    "configprofile",
    "inetloc",
    "fileloc",
    "webloc",
    "url",
    "ftploc",
    "afploc",
];

/// 依据三份公开的名单，取并集：`PATHEXT` 的缺省值；Windows 附件管理器的高风险类型（`AssocIsDangerous`，适配层另外再问一次
/// 系统）；Outlook 拦截的附件类型。再加上会挂载、安装或转到别处的（磁盘映像、应用包、快捷方式与各种连接文件）。
#[cfg(windows)]
const RUNNABLE: &[&str] = &[
    // 程序与它们的部件
    "com",
    "exe",
    "scr",
    "pif",
    "cpl",
    "dll",
    "ocx",
    "sys",
    "drv",
    "msc",
    "gadget",
    "prg",
    "ex_",
    // 脚本
    "bat",
    "cmd",
    "ps1",
    "ps1xml",
    "ps2",
    "ps2xml",
    "psc1",
    "psc2",
    "psd1",
    "psdm1",
    "psm1",
    "cdxml",
    "pssc",
    "vb",
    "vbe",
    "vbs",
    "vbp",
    "vbscript",
    "js",
    "jse",
    "mjs",
    "ws",
    "wsf",
    "wsh",
    "wsc",
    "sct",
    "hta",
    "py",
    "pyc",
    "pyo",
    "pyw",
    "pyz",
    "pyzw",
    "rb",
    "pl",
    "php",
    "sh",
    "bash",
    "ksh",
    "csh",
    "tcl",
    "lua",
    "ahk",
    "au3",
    "jar",
    "jnlp",
    "msh",
    "msh1",
    "msh2",
    "mshxml",
    "msh1xml",
    "msh2xml",
    "groovy",
    "gradle",
    "applescript",
    "command",
    // 安装包与系统的改动
    "msi",
    "msp",
    "mst",
    "msu",
    "msix",
    "msixbundle",
    "appx",
    "appxbundle",
    "appinstaller",
    "application",
    "appref-ms",
    "appcontent-ms",
    "settingcontent-ms",
    "inf",
    "ins",
    "isp",
    "reg",
    "cab",
    "diagcab",
    "diagcfg",
    "diagpkg",
    "theme",
    "themepack",
    "deskthemepack",
    "job",
    "wsb",
    "ppkg",
    "provxml",
    "xbap",
    "vsix",
    "nupkg",
    // 快捷方式与转到别处的
    "lnk",
    "url",
    "website",
    "webpnp",
    "scf",
    "shb",
    "shs",
    "library-ms",
    "search-ms",
    "searchconnector-ms",
    "mydocs",
    "rdp",
    "remoteapp",
    "cdmp",
    "xnk",
    "desklink",
    "mapimail",
    "zfsendtotarget",
    // 帮助文件里可以有脚本
    "chm",
    "hlp",
    "hpj",
    // Outlook 名单里的其余部分：Access 的数据库与快捷方式、证书等，以及 Office 的加载项与查询。
    // 名单里的 `mat` 除外：现在多半是 MATLAB 的数据文件
    "ade",
    "adp",
    "accda",
    "accde",
    "accdr",
    "asp",
    "aspx",
    "bas",
    "cer",
    "crt",
    "cnt",
    "der",
    "fxp",
    "grp",
    "its",
    "mad",
    "maf",
    "mag",
    "mam",
    "maq",
    "mar",
    "mas",
    "mau",
    "mav",
    "maw",
    "mcf",
    "mda",
    "mdb",
    "mde",
    "mdt",
    "mdw",
    "mdz",
    "ops",
    "osd",
    "pcd",
    "plg",
    "prf",
    "pst",
    "xll",
    "xlam",
    "xla",
    "ppam",
    "ppa",
    "wll",
    "iqy",
    "oqy",
    "dqy",
    "rqy",
    "slk",
    // 双击就挂载或打开成文件夹，里面的程序不带"来自网络"的记号
    "iso",
    "img",
    "vhd",
    "vhdx",
    "vmdk",
    "udf",
];

#[cfg(test)]
mod tests;
