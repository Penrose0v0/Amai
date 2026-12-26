fn main() {
    let root = "../../../../src/proto";
    connectrpc_build::Config::new()
        .files(&["common", "session", "ingest"].map(|name| format!("{root}/amai/v1/{name}.proto")))
        .includes(&[root])
        .generate_json(false)
        .include_file("_connectrpc.rs")
        .compile()
        .unwrap();
}
