//! Markdown 导出。
//!
//! 每个文件依次这样判断，"上次写下的"来自 Hub 的导出台账：
//!
//! 1. 没有这个文件 → 写；
//! 2. 与这次的内容相同 → 不动；
//! 3. 与上次写下的相同（用户没有改过）→ 覆盖；
//! 4. 用户同意替换 → 先把用户的版本另存到 `.conflicts/<文件名>.user-<时间>.md`，再写；
//! 5. 其余 → 不动它，把这次的内容放到 `.conflicts/<同样的路径>`，报告为冲突。

use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use amai_contract::hub::__buffa::oneof::export_markdown_response::Item;
use amai_contract::hub::{
    ConfirmMarkdownExportRequest, ConfirmedFile, ExportMarkdownRequest, ExportedFile, MarkdownExportSummary,
};
use amai_contract::node::{ExportConflict, ExportConflictReason, ExportMarkdownResponse, ExportReplacement};
use futures::TryStreamExt;
use jiff::Timestamp;

use super::path::{is_safe, target_id, within};
use super::{ExportError, ExportHub, on_disk, sha256_hex};
use crate::files;
use crate::instance::Os;

/// 放冲突文件（这次本来要写的内容、被替换掉的用户版本）的子文件夹。
const CONFLICTS: &str = ".conflicts";

/// 导出到 `folder`。`replace` 是用户同意替换的文件（上一次返回的 [`ExportConflict::path`]）。
///
/// 开始之后就会做完，丢弃返回的 future 也一样：写文件与报告给 Hub 是一体的，只做了前一半的话，下次会把自己写下的
/// 文件当成用户改过的。
pub async fn export_markdown(
    hub: Arc<dyn ExportHub>,
    folder: PathBuf,
    replace: HashSet<String>,
    now: Timestamp,
) -> Result<ExportMarkdownResponse, ExportError> {
    let export = tokio::spawn(run(hub, folder, replace, now));
    export.await.map_err(io::Error::other)?
}

async fn run(
    hub: Arc<dyn ExportHub>,
    folder: PathBuf,
    replace: HashSet<String>,
    now: Timestamp,
) -> Result<ExportMarkdownResponse, ExportError> {
    let (folder, target) = on_disk(move || {
        fs::create_dir_all(&folder)?;
        let target = target_id(&folder)?;
        io::Result::Ok((folder, target))
    })
    .await??;

    let (files, summary) = render(&*hub, &target).await?;
    let (confirmed, written) = on_disk(move || {
        let mut writer = Writer::new(&folder, &replace, now);
        let result = files.iter().try_for_each(|file| writer.export(file));
        (writer.confirmed, result.map(|()| writer.report))
    })
    .await?;

    // 中途失败时，已经写下的也要报告：它们是导出写的，不是用户改的。
    let recorded = if confirmed.is_empty() {
        Ok(())
    } else {
        hub.confirm(ConfirmMarkdownExportRequest { target, files: confirmed, ..Default::default() }).await
    };
    let report = written?;
    recorded?;
    tracing::info!(
        written = report.written,
        unchanged = report.unchanged,
        conflicts = report.conflicts.len(),
        "markdown export finished"
    );
    Ok(ExportMarkdownResponse {
        suppressed_blocks: summary.suppressed_blocks,
        memories: summary.memories,
        activities: summary.activities,
        notes: summary.notes,
        ..report
    })
}

/// 收齐全部文件并逐个核对。有一个不对就一个都不写。
async fn render(hub: &dyn ExportHub, target: &str) -> Result<(Vec<ExportedFile>, MarkdownExportSummary), ExportError> {
    let mut stream = hub.markdown(ExportMarkdownRequest { target: target.to_owned(), ..Default::default() }).await?;
    let mut files = Vec::new();
    let mut summary = None;
    while let Some(message) = stream.try_next().await? {
        match message.item {
            Some(Item::File(file)) => {
                if !is_safe(&file.path, Os::CURRENT) {
                    return Err(ExportError::Malformed("path"));
                }
                if !file.sha256.eq_ignore_ascii_case(&sha256_hex(&file.data)) {
                    return Err(ExportError::Malformed("file hash"));
                }
                files.push(*file);
            }
            Some(Item::Summary(received)) => summary = Some(*received),
            None => {}
        }
    }
    files.sort_by(|a, b| a.path.cmp(&b.path));
    Ok((files, summary.ok_or(ExportError::Malformed("no summary"))?))
}

struct Writer<'a> {
    folder: &'a Path,
    replace: &'a HashSet<String>,
    now: Timestamp,
    report: ExportMarkdownResponse,
    confirmed: Vec<ConfirmedFile>,
}

impl<'a> Writer<'a> {
    fn new(folder: &'a Path, replace: &'a HashSet<String>, now: Timestamp) -> Self {
        Self { folder, replace, now, report: ExportMarkdownResponse::default(), confirmed: Vec::new() }
    }

    fn export(&mut self, file: &ExportedFile) -> Result<(), ExportError> {
        let current = match fs::read(within(self.folder, &file.path)) {
            Ok(current) => current,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(self.write(file)?),
            Err(_) => {
                self.conflict(file, ExportConflictReason::Unreadable, String::new());
                return Ok(());
            }
        };
        let is = |hash: &str| hash.eq_ignore_ascii_case(&sha256_hex(&current));
        if is(&file.sha256) {
            if !file.previous_sha256.eq_ignore_ascii_case(&file.sha256) {
                self.confirm(file);
            }
            self.report.unchanged += 1;
        } else if is(&file.previous_sha256) {
            self.write(file)?;
        } else if self.replace.contains(&file.path) {
            let saved = self.save_user_copy(&file.path, &current);
            let user_copy_path = saved.map_err(|source| ExportError::UserCopy { path: file.path.clone(), source })?;
            self.write(file)?;
            self.report.replaced.push(ExportReplacement {
                path: file.path.clone(),
                user_copy_path,
                ..Default::default()
            });
        } else {
            let pending_path = pending_path(&file.path);
            let pending = within(self.folder, &pending_path);
            create_parent(&pending)?;
            files::replace_shared(&pending, &file.data)?;
            let reason = if file.previous_sha256.is_empty() {
                ExportConflictReason::NotCreatedByExport
            } else {
                ExportConflictReason::Modified
            };
            self.conflict(file, reason, pending_path);
        }
        Ok(())
    }

    fn write(&mut self, file: &ExportedFile) -> io::Result<()> {
        let path = within(self.folder, &file.path);
        create_parent(&path)?;
        files::replace_shared(&path, &file.data)?;
        self.confirm(file);
        // 之前作为冲突留下的那一份已经没有意义。删不掉也不影响结果。
        let _ = fs::remove_file(within(self.folder, &pending_path(&file.path)));
        self.report.written += 1;
        Ok(())
    }

    fn confirm(&mut self, file: &ExportedFile) {
        self.confirmed.push(ConfirmedFile {
            path: file.path.clone(),
            sha256: file.sha256.to_ascii_lowercase(),
            ..Default::default()
        });
    }

    fn conflict(&mut self, file: &ExportedFile, reason: ExportConflictReason, pending_path: String) {
        self.report.conflicts.push(ExportConflict {
            path: file.path.clone(),
            reason: reason.into(),
            pending_path,
            ..Default::default()
        });
    }

    /// 另存用户的版本，返回它的路径。不覆盖之前另存过的，写完读回来核对。
    fn save_user_copy(&self, path: &str, contents: &[u8]) -> io::Result<String> {
        let stem = path.strip_suffix(".md").unwrap_or(path);
        let time = self.now.strftime("%Y%m%d-%H%M%S");
        for number in 1.. {
            let suffix = if number == 1 { String::new() } else { format!("-{number}") };
            let copy_path = format!("{CONFLICTS}/{stem}.user-{time}{suffix}.md");
            let copy = within(self.folder, &copy_path);
            create_parent(&copy)?;
            let mut file = match File::create_new(&copy) {
                Ok(file) => file,
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => return Err(error),
            };
            file.write_all(contents)?;
            file.sync_all()?;
            if fs::read(&copy)? != contents {
                return Err(io::Error::other("the saved copy differs"));
            }
            return Ok(copy_path);
        }
        unreachable!("every number is tried once and only existing files are skipped")
    }
}

fn pending_path(path: &str) -> String {
    format!("{CONFLICTS}/{path}")
}

fn create_parent(path: &Path) -> io::Result<()> {
    path.parent().map_or(Ok(()), fs::create_dir_all)
}
