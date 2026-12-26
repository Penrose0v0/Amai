use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use amai_contract::hub::__buffa::oneof::export_markdown_response::Item;
use amai_contract::hub::{self, ExportJSONResponse, ExportedFile, MarkdownExportSummary};
use amai_contract::node::{ExportConflictReason, ExportMarkdownResponse};
use connectrpc::ConnectError;
use futures::future::BoxFuture;
use futures::{FutureExt, StreamExt, stream};
use jiff::Timestamp;
use tempfile::TempDir;

use super::*;

/// 记着台账的假 Hub。
#[derive(Default)]
pub(crate) struct FakeHub(Mutex<State>);

#[derive(Default)]
struct State {
    files: BTreeMap<String, String>,
    /// (目标, 路径) → 哈希。
    ledger: HashMap<(String, String), String>,
    /// 流里只有文件，没有汇总。
    truncated: bool,
    corrupted: bool,
    json: Vec<ExportJSONResponse>,
}

impl FakeHub {
    pub(crate) fn with(files: &[(&str, &str)]) -> Arc<Self> {
        let hub = Arc::new(Self::default());
        files.iter().for_each(|(path, contents)| hub.set(path, contents));
        hub
    }

    fn set(&self, path: &str, contents: &str) {
        self.0.lock().unwrap().files.insert(path.into(), contents.into());
    }

    fn recorded(&self) -> usize {
        self.0.lock().unwrap().ledger.len()
    }
}

impl ExportHub for FakeHub {
    fn markdown(
        &self,
        request: hub::ExportMarkdownRequest,
    ) -> BoxFuture<'static, Result<MarkdownStream, ConnectError>> {
        let state = self.0.lock().unwrap();
        let mut items: Vec<Item> = Vec::new();
        // 倒序给出：落盘的一方自己排序。
        for (path, contents) in state.files.iter().rev() {
            let key = (request.target.clone(), path.clone());
            let sha256 = if state.corrupted { "00".repeat(32) } else { sha256_hex(contents.as_bytes()) };
            let file = ExportedFile {
                path: path.clone(),
                data: contents.clone().into_bytes(),
                sha256,
                previous_sha256: state.ledger.get(&key).cloned().unwrap_or_default(),
                ..Default::default()
            };
            items.push(Item::File(Box::new(file)));
        }
        if !state.truncated {
            let summary = MarkdownExportSummary {
                memories: 3,
                activities: 2,
                notes: 1,
                suppressed_blocks: vec!["finance.md".into()],
                ..Default::default()
            };
            items.push(Item::Summary(Box::new(summary)));
        }
        let messages =
            items.into_iter().map(|item| Ok(hub::ExportMarkdownResponse { item: Some(item), ..Default::default() }));
        let stream: MarkdownStream = stream::iter(messages.collect::<Vec<_>>()).boxed();
        async move { Ok(stream) }.boxed()
    }

    fn confirm(&self, request: hub::ConfirmMarkdownExportRequest) -> BoxFuture<'static, Result<(), ConnectError>> {
        let mut state = self.0.lock().unwrap();
        for file in request.files {
            state.ledger.insert((request.target.clone(), file.path), file.sha256);
        }
        async { Ok(()) }.boxed()
    }

    fn json(&self) -> BoxFuture<'static, Result<JsonStream, ConnectError>> {
        let pieces: Vec<_> = self.0.lock().unwrap().json.iter().cloned().map(Ok).collect();
        async move { Ok(stream::iter(pieces).boxed()) }.boxed()
    }
}

async fn export(hub: &Arc<FakeHub>, folder: &Path, replace: &[&str]) -> Result<ExportMarkdownResponse, ExportError> {
    let replace: HashSet<String> = replace.iter().map(|path| (*path).to_owned()).collect();
    let now: Timestamp = "2026-12-27T03:04:05Z".parse().unwrap();
    export_markdown(hub.clone(), folder.to_owned(), replace, now).await
}

fn read(folder: &Path, path: &str) -> String {
    fs::read_to_string(folder.join(path)).unwrap()
}

/// 全部文件的相对路径。
fn listing(folder: &Path) -> Vec<String> {
    fn walk(folder: &Path, prefix: &str, found: &mut Vec<String>) {
        for entry in fs::read_dir(folder).unwrap().map(Result::unwrap) {
            let name = format!("{prefix}{}", entry.file_name().to_str().unwrap());
            if entry.file_type().unwrap().is_dir() {
                walk(&entry.path(), &format!("{name}/"), found);
            } else {
                found.push(name);
            }
        }
    }
    let mut found = Vec::new();
    walk(folder, "", &mut found);
    found.sort();
    found
}

fn folder() -> (TempDir, PathBuf) {
    let directory = tempfile::tempdir().unwrap();
    let folder = directory.path().join("Amai");
    (directory, folder)
}

fn reasons(report: &ExportMarkdownResponse) -> Vec<(&str, ExportConflictReason, &str)> {
    let conflicts = report.conflicts.iter();
    conflicts.map(|c| (c.path.as_str(), c.reason.as_known().unwrap(), c.pending_path.as_str())).collect()
}

#[tokio::test]
async fn a_second_export_changes_nothing_and_follows_the_hub_afterwards() {
    let (_directory, folder) = folder();
    let hub = FakeHub::with(&[("work.md", "work 1"), ("daily/2026-10-19.md", "monday")]);
    let first = export(&hub, &folder, &[]).await.unwrap();
    assert_eq!((first.written, first.unchanged, first.conflicts.len()), (2, 0, 0));
    assert_eq!((first.memories, first.activities, first.notes), (3, 2, 1));
    assert_eq!(first.suppressed_blocks, ["finance.md"]);
    assert_eq!(listing(&folder), ["daily/2026-10-19.md", "work.md"]);

    let second = export(&hub, &folder, &[]).await.unwrap();
    assert_eq!((second.written, second.unchanged), (0, 2));

    // 用户没有改过的文件跟着 Hub 更新。
    hub.set("work.md", "work 2");
    let third = export(&hub, &folder, &[]).await.unwrap();
    assert_eq!((third.written, third.unchanged, third.conflicts.len()), (1, 1, 0));
    assert_eq!(read(&folder, "work.md"), "work 2");
}

#[tokio::test]
async fn edited_files_are_kept_until_the_user_agrees_and_their_version_is_saved_first() {
    let (_directory, folder) = folder();
    let hub = FakeHub::with(&[("daily/2026-10-19.md", "from the hub")]);
    export(&hub, &folder, &[]).await.unwrap();
    fs::write(folder.join("daily/2026-10-19.md"), "edited").unwrap();
    hub.set("daily/2026-10-19.md", "newer from the hub");

    let kept = export(&hub, &folder, &[]).await.unwrap();
    let pending = ".conflicts/daily/2026-10-19.md";
    assert_eq!(reasons(&kept), [("daily/2026-10-19.md", ExportConflictReason::Modified, pending)]);
    assert_eq!(read(&folder, "daily/2026-10-19.md"), "edited");
    assert_eq!(read(&folder, pending), "newer from the hub");

    let replaced = export(&hub, &folder, &["daily/2026-10-19.md"]).await.unwrap();
    assert_eq!((replaced.written, replaced.conflicts.len()), (1, 0));
    let copy = ".conflicts/daily/2026-10-19.user-20261227-030405.md";
    assert_eq!(replaced.replaced[0].user_copy_path, copy);
    assert_eq!(read(&folder, copy), "edited");
    assert_eq!(read(&folder, "daily/2026-10-19.md"), "newer from the hub");
    // 作为冲突留下的那一份随之删掉。
    assert_eq!(listing(&folder), [copy, "daily/2026-10-19.md"]);

    // 同一秒里再替换一次：上一份另存的不被覆盖。
    fs::write(folder.join("daily/2026-10-19.md"), "edited again").unwrap();
    let again = export(&hub, &folder, &["daily/2026-10-19.md"]).await.unwrap();
    let second_copy = ".conflicts/daily/2026-10-19.user-20261227-030405-2.md";
    assert_eq!(again.replaced[0].user_copy_path, second_copy);
    assert_eq!((read(&folder, copy).as_str(), read(&folder, second_copy).as_str()), ("edited", "edited again"));
}

#[tokio::test]
async fn files_that_were_there_before_are_not_touched() {
    let (_directory, folder) = folder();
    let hub = FakeHub::with(&[("general.md", "same"), ("goals.md", "goals"), ("work.md", "work")]);
    fs::create_dir_all(folder.join("goals.md")).unwrap();
    fs::write(folder.join("general.md"), "same").unwrap();
    fs::write(folder.join("work.md"), "my own notes").unwrap();

    let report = export(&hub, &folder, &[]).await.unwrap();
    assert_eq!((report.written, report.unchanged), (0, 1));
    let expected = [
        ("goals.md", ExportConflictReason::Unreadable, ""),
        ("work.md", ExportConflictReason::NotCreatedByExport, ".conflicts/work.md"),
    ];
    assert_eq!(reasons(&report), expected);
    assert_eq!(read(&folder, "work.md"), "my own notes");
    // 内容本来就一样的那个补记下来：以后可以跟着 Hub 更新。
    hub.set("general.md", "newer");
    assert_eq!(export(&hub, &folder, &[]).await.unwrap().written, 1);
}

#[tokio::test]
async fn nothing_is_written_when_the_reply_is_not_whole() {
    let (directory, folder) = folder();
    let hub = FakeHub::with(&[("../outside.md", "x"), ("work.md", "work")]);
    assert!(matches!(export(&hub, &folder, &[]).await, Err(ExportError::Malformed("path"))));
    let hub = FakeHub::with(&[("work.md", "work")]);
    hub.0.lock().unwrap().corrupted = true;
    assert!(matches!(export(&hub, &folder, &[]).await, Err(ExportError::Malformed("file hash"))));
    let hub = FakeHub::with(&[("work.md", "work")]);
    hub.0.lock().unwrap().truncated = true;
    assert!(matches!(export(&hub, &folder, &[]).await, Err(ExportError::Malformed("no summary"))));
    assert_eq!(listing(directory.path()), Vec::<String>::new());
}

#[cfg(unix)]
#[tokio::test]
async fn files_written_before_a_failure_are_still_recorded() {
    use std::os::unix::fs::PermissionsExt;
    let (_directory, folder) = folder();
    let hub = FakeHub::with(&[("a.md", "first"), ("b/c.md", "second"), ("d.md", "third")]);
    let locked = folder.join("b");
    fs::create_dir_all(&locked).unwrap();
    fs::set_permissions(&locked, PermissionsExt::from_mode(0o500)).unwrap();
    assert!(matches!(export(&hub, &folder, &[]).await, Err(ExportError::Io(_))));
    assert_eq!((listing(&folder), hub.recorded()), (vec!["a.md".to_owned()], 1));

    // 内容随后变了：写下的那个仍然认得出是自己写的。
    fs::set_permissions(&locked, PermissionsExt::from_mode(0o700)).unwrap();
    hub.set("a.md", "newer");
    let report = export(&hub, &folder, &[]).await.unwrap();
    assert_eq!((report.written, report.conflicts.len()), (3, 0));
}

#[tokio::test]
async fn json_always_becomes_a_new_file() {
    let (_directory, folder) = folder();
    let document = r#"{"format":"amai-memory-export","memories":[{"id":1},{"id":2}],"activities":[{}],"notes":[]}"#;
    let (head, tail) = document.split_at(20);
    let piece = |chunk: &str| ExportJSONResponse { chunk: chunk.as_bytes().to_vec(), ..Default::default() };
    let pieces = [
        ExportJSONResponse { file_name: "amai-memory-20261227-120405.json".into(), ..piece(head) },
        ExportJSONResponse { last: true, sha256: sha256_hex(document.as_bytes()), ..piece(tail) },
    ];
    let hub = FakeHub::default();
    hub.0.lock().unwrap().json = pieces.to_vec();
    let first = export_json(&hub, folder.clone()).await.unwrap();
    assert_eq!(first.file_name, "amai-memory-20261227-120405.json");
    assert_eq!((first.memories, first.activities, first.notes), (2, 1, 0));
    assert_eq!(first.bytes, document.len() as i64);
    let second = export_json(&hub, folder.clone()).await.unwrap();
    assert_eq!(second.file_name, "amai-memory-20261227-120405-2.json");
    assert_eq!(listing(&folder), [second.file_name.as_str(), first.file_name.as_str()]);
    assert_eq!(read(&folder, &first.file_name), document);

    // 名字不能用时换成自己的。
    hub.0.lock().unwrap().json[0].file_name = "../escape.json".into();
    assert_eq!(export_json(&hub, folder.clone()).await.unwrap().file_name, "amai-memory.json");

    // 没有收完：不留下文件。
    let before = listing(&folder);
    hub.0.lock().unwrap().json.pop();
    assert!(matches!(export_json(&hub, folder.clone()).await, Err(ExportError::Malformed(_))));
    assert_eq!(listing(&folder), before);
}
