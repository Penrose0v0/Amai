//! 启动合成窗口程序（`examples/mac_screen_stage.rs`），用完关掉。

use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, Stdio};

use objc2_core_foundation::{CFBoolean, CFDictionary, CFString, CFType};
use objc2_core_graphics::{
    CGDisplayIsAsleep, CGMainDisplayID, CGPreflightScreenCaptureAccess, CGSessionCopyCurrentDictionary,
};

pub struct Stage {
    child: Child,
    output: BufReader<ChildStdout>,
    pub pid: u32,
    /// 与启动参数同序。
    pub windows: Vec<u32>,
    _bundle: Option<tempfile::TempDir>,
}

impl Stage {
    pub fn launch(windows: &[&str]) -> Self {
        Self::spawn(&executable(), windows, None)
    }

    /// 装成一个有 bundle id 的应用再启动：排除名单按 bundle id 匹配。
    pub fn launch_app(bundle_id: &str, windows: &[&str]) -> Self {
        let directory = tempfile::tempdir().expect("temporary directory");
        let contents = directory.path().join("AmaiSyntheticStage.app/Contents");
        let macos = contents.join("MacOS");
        std::fs::create_dir_all(&macos).expect("bundle directory");
        let info = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>{bundle_id}</string>
<key>CFBundleName</key><string>Amai Synthetic Stage</string>
<key>CFBundleExecutable</key><string>stage</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>"#
        );
        std::fs::write(contents.join("Info.plist"), info).expect("Info.plist");
        let stage = macos.join("stage");
        std::fs::copy(executable(), &stage).expect("copy stage");
        Self::spawn(&stage, windows, Some(directory))
    }

    fn spawn(executable: &Path, windows: &[&str], bundle: Option<tempfile::TempDir>) -> Self {
        let mut child = Command::new(executable)
            .args(windows)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("stage starts");
        let output = BufReader::new(child.stdout.take().expect("stdout"));
        let mut stage = Self { child, output, pid: 0, windows: Vec::new(), _bundle: bundle };
        loop {
            let line = stage.line();
            match line.strip_prefix("ready ") {
                Some(pid) => {
                    stage.pid = pid.parse().expect("pid");
                    break;
                }
                None => stage.windows.push(line.parse().expect("window number")),
            }
        }
        // 窗口服务器还要合成一两帧才能截到。
        std::thread::sleep(std::time::Duration::from_millis(400));
        stage
    }

    pub fn show_page(&mut self, index: usize) {
        writeln!(self.child.stdin.as_mut().expect("stdin"), "page {index}").expect("stage is running");
        assert_eq!(self.line(), format!("page {index}"));
        std::thread::sleep(std::time::Duration::from_millis(100));
    }

    fn line(&mut self) -> String {
        let mut line = String::new();
        let read = self.output.read_line(&mut line).expect("stage output");
        assert!(read > 0, "the stage exited");
        line.trim_end().to_owned()
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// 示例程序与测试程序在同一个构建目录里：`<profile>/deps/<test>` 与 `<profile>/examples/<name>`。
fn executable() -> PathBuf {
    let test = std::env::current_exe().expect("current executable");
    let stage = test
        .ancestors()
        .find(|directory| directory.join("examples").is_dir())
        .expect("build directory")
        .join("examples/mac_screen_stage");
    assert!(stage.exists(), "run `cargo build -p amai-node-platform --examples` first");
    stage
}

pub const ASLEEP: &str = "the display is asleep";

/// 现在能不能截到合成窗口。锁屏、熄屏或没有权限时返回原因，测试据此跳过。
pub fn unavailable() -> Option<&'static str> {
    if !CGPreflightScreenCaptureAccess() {
        return Some("no screen recording permission");
    }
    if CGDisplayIsAsleep(CGMainDisplayID()) {
        return Some(ASLEEP);
    }
    if is_locked() {
        return Some("the screen is locked");
    }
    None
}

fn is_locked() -> bool {
    let Some(session) = CGSessionCopyCurrentDictionary() else { return true };
    // SAFETY: 键都是字符串；值的类型在下面检查。
    let session: &CFDictionary<CFString, CFType> = unsafe { session.cast_unchecked() };
    session
        .get(&CFString::from_static_str("CGSSessionScreenIsLocked"))
        .and_then(|value| value.downcast_ref::<CFBoolean>().map(CFBoolean::value))
        .unwrap_or(false)
}
