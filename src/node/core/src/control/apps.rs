//! 操控时要区别对待的应用。按应用标识认，认不出的挡不住（ADR-0031「已知限制」）。

use std::sync::LazyLock;

use crate::perception::privacy::AppIds;

fn set(ids: &[&str]) -> AppIds {
    ids.iter().collect()
}

fn contains(set: &AppIds, app_id: Option<&str>) -> bool {
    app_id.is_some_and(|app_id| set.contains(app_id))
}

/// 能执行打进去（或打开）的内容的应用：终端、脚本编辑器、解释器。向它们输入等于运行命令，而命令要由用户逐条批准。
pub(super) fn runs_commands(app_id: Option<&str>) -> bool {
    static IDS: LazyLock<AppIds> = LazyLock::new(|| {
        set(&[
            // macOS
            "com.apple.terminal",
            "com.googlecode.iterm2",
            "dev.warp.warp-stable",
            "dev.warp.warp-preview",
            "com.mitchellh.ghostty",
            "net.kovidgoyal.kitty",
            "org.alacritty",
            "io.alacritty",
            "com.github.wez.wezterm",
            "co.zeit.hyper",
            "org.tabby",
            "com.raphaelamorim.rio",
            "com.apple.scripteditor2",
            "com.apple.automator",
            "com.apple.shortcuts",
            // Windows：控制台的窗口可能算在终端、控制台宿主或里面的程序名下。
            "windowsterminal.exe",
            "microsoft.windowsterminal",
            "microsoft.windowsterminalpreview",
            "microsoft.windowsterminalcanary",
            "wt.exe",
            "openconsole.exe",
            "conhost.exe",
            "cmd.exe",
            "powershell.exe",
            "powershell_ise.exe",
            "pwsh.exe",
            "microsoft.powershell",
            "microsoft.powershellpreview",
            "wsl.exe",
            "wslhost.exe",
            "bash.exe",
            "git-bash.exe",
            "mintty.exe",
            "alacritty.exe",
            "wezterm-gui.exe",
            "wezterm.exe",
            "kitty.exe",
            "hyper.exe",
            "tabby.exe",
            "warp.exe",
            "ghostty.exe",
            "rio.exe",
            "conemu.exe",
            "conemu64.exe",
            "putty.exe",
            "python.exe",
            "pythonw.exe",
            "py.exe",
            "pyw.exe",
            "node.exe",
            "java.exe",
            "javaw.exe",
            "wscript.exe",
            "cscript.exe",
            "mshta.exe",
            "rundll32.exe",
            "regsvr32.exe",
            "msiexec.exe",
            "hh.exe",
            "regedit.exe",
            "mmc.exe",
            "taskmgr.exe",
            "autohotkey.exe",
            "autohotkey32.exe",
            "autohotkey64.exe",
        ])
    });
    contains(&IDS, app_id)
}

/// Windows 的系统界面：地址栏、"运行"对话框与开始菜单的搜索框把打进去的命令直接执行。只不许输入，点击照常。
pub(super) fn runs_typed_commands(app_id: Option<&str>) -> bool {
    static IDS: LazyLock<AppIds> = LazyLock::new(|| {
        set(&[
            "explorer.exe",
            "searchhost.exe",
            "searchapp.exe",
            "searchui.exe",
            "startmenuexperiencehost.exe",
            "shellexperiencehost.exe",
            "microsoft.windows.search",
            "microsoft.windows.startmenuexperiencehost",
            "microsoft.windows.shellexperiencehost",
            "microsoftwindows.client.cbs",
            // PowerToys 的快速启动。
            "powertoys.powerlauncher.exe",
            "microsoft.cmdpal.ui.exe",
            "microsoft.commandpalette",
        ])
    });
    runs_commands(app_id) || contains(&IDS, app_id)
}

/// 要求授权、验证身份、确认打开下载内容的系统界面：只有用户能回答。
pub(super) fn is_protected(app_id: Option<&str>) -> bool {
    static IDS: LazyLock<AppIds> = LazyLock::new(|| {
        set(&[
            // macOS
            "com.apple.securityagent",
            "com.apple.localauthentication.uiagent",
            "com.apple.usernotificationcenter",
            "com.apple.accessibility.universalaccessauthwarn",
            "com.apple.coreservices.uiagent",
            "com.apple.corelocationagent",
            "com.apple.loginwindow",
            // Windows
            "consent.exe",
            "credentialuibroker.exe",
            "logonui.exe",
            "winlogon.exe",
            "lockapp.exe",
            "microsoft.lockapp",
            "smartscreen.exe",
            "securityhealthhost.exe",
        ])
    });
    contains(&IDS, app_id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn apps_are_recognized_however_they_are_written() {
        for app_id in ["com.apple.Terminal", "CMD.EXE", "Microsoft.WindowsTerminal_8wekyb3d8bbwe!App"] {
            assert!(runs_commands(Some(app_id)) && runs_typed_commands(Some(app_id)), "{app_id}");
        }
        assert!(
            is_protected(Some("com.apple.SecurityAgent")) && is_protected(Some("Microsoft.LockApp_cw5n1h2txyewy!App"))
        );
        assert!(runs_typed_commands(Some("Explorer.EXE")) && !runs_commands(Some("explorer.exe")));
        for app_id in [None, Some("com.apple.Notes"), Some("notepad.exe")] {
            assert!(!runs_typed_commands(app_id) && !is_protected(app_id));
        }
    }
}
