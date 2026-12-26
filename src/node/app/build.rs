//! 编译期的三件事：声明页面能调用的命令、定下界面资源的位置、Windows 的清单与图标。

use std::env;
use std::path::Path;

/// 页面能调用的命令只有这两个。声明之后，没有在 capabilities 里授权的窗口也调不到。
const COMMANDS: &[&str] = &["node_call", "node_cancel"];

/// 假的 Node 用的静态页面；真正的界面编译在 `../ui/dist`。
const DEMO_PAGES: &str = "pages";
const UI_DIST: &str = "../ui/dist";

fn main() {
    let frontend = frontend_dist();
    merge_config(serde_json::json!({ "build": { "frontendDist": frontend } }));

    let attributes =
        tauri_build::Attributes::new().app_manifest(tauri_build::AppManifest::new().commands(COMMANDS));
    if let Err(error) = tauri_build::try_build(attributes) {
        panic!("tauri build script failed: {error:#}");
    }
}

fn frontend_dist() -> &'static str {
    println!("cargo:rerun-if-changed={DEMO_PAGES}");
    println!("cargo:rerun-if-changed={UI_DIST}");
    if env::var_os("CARGO_FEATURE_DEMO").is_some() {
        return DEMO_PAGES;
    }
    if Path::new(UI_DIST).join("index.html").is_file() {
        return UI_DIST;
    }
    // 只编译、检查外壳时不必先编界面。打包脚本另外核对，不会把这样的程序发出去。
    println!("cargo:warning=src/node/ui/dist is missing: embedding the shell's test pages instead of the interface");
    DEMO_PAGES
}

/// `generate_context!` 与 tauri-build 都从 `TAURI_CONFIG` 读取要合并的配置；打包工具也会设置它，这里在它的基础上合并。
fn merge_config(extra: serde_json::Value) {
    let mut config: serde_json::Value =
        env::var("TAURI_CONFIG").ok().and_then(|text| serde_json::from_str(&text).ok()).unwrap_or_default();
    merge(&mut config, extra);
    let text = config.to_string();
    println!("cargo:rustc-env=TAURI_CONFIG={text}");
    // SAFETY: 构建脚本是单线程的，此时还没有别的代码在读环境变量。
    unsafe { env::set_var("TAURI_CONFIG", text) };
}

fn merge(into: &mut serde_json::Value, from: serde_json::Value) {
    match from {
        serde_json::Value::Object(entries) => {
            if !into.is_object() {
                *into = serde_json::json!({});
            }
            for (key, value) in entries {
                merge(&mut into[key.as_str()], value);
            }
        }
        value => *into = value,
    }
}
