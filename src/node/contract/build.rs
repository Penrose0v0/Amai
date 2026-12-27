//! 由描述符集生成 Rust 代码。描述符集（`contract.binpb`）提交在仓库里，构建时不需要 protoc 或 buf；
//! 改了 `src/proto` 之后用 `scripts/generate-node-protos.sh` 更新它。
//!
//! 只生成 Node 用到的文件：其余服务由界面经 Node 原样转发，Node 不解码它们。

const FILES: &[&str] = &[
    "amai/v1/assistant.proto",
    "amai/v1/common.proto",
    "amai/v1/device_control.proto",
    "amai/v1/evidence.proto",
    "amai/v1/export.proto",
    "amai/v1/ingest.proto",
    "amai/v1/observation.proto",
    "amai/v1/pairing.proto",
    "amai/v1/privacy.proto",
    "amai/v1/records.proto",
    "amai/v1/session.proto",
    "amai/v1/settings.proto",
    "amai/v1/status.proto",
    "amai/node/v1/agent.proto",
    "amai/node/v1/assistant.proto",
    "amai/node/v1/devices.proto",
    "amai/node/v1/export.proto",
    "amai/node/v1/node.proto",
];

fn main() {
    println!("cargo::rerun-if-changed=contract.binpb");
    connectrpc_build::Config::new()
        .descriptor_set("contract.binpb")
        .files(FILES)
        // Node 的两端都走二进制编码，不需要 JSON。
        .generate_json(false)
        .include_file("contract.rs")
        .emit_rerun_directives(false)
        .compile()
        .expect("generating the contract from contract.binpb");
}
