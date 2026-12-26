//! JSON 导出：总是一个新文件，以导出时间命名，不覆盖已有的。

use std::io::{self, Write};
use std::path::{Path, PathBuf};

use amai_contract::node::ExportJsonResponse;
use futures::TryStreamExt;
use serde::Deserialize;
use serde::de::IgnoredAny;
use tempfile::NamedTempFile;

use super::path::is_safe;
use super::{ExportError, ExportHub, on_disk, sha256_hex};
use crate::files;
use crate::instance::Os;

const EXTENSION: &str = ".json";
/// Hub 没有给出可用的文件名时用。
const FALLBACK_NAME: &str = "amai-memory";

/// 导出到 `folder` 里的一个新文件。没有完整收到时不留下文件。
pub async fn export_json(hub: &dyn ExportHub, folder: PathBuf) -> Result<ExportJsonResponse, ExportError> {
    let mut stream = hub.json().await?;
    let mut name = String::new();
    let mut document = Vec::new();
    let mut expected = None;
    while let Some(piece) = stream.try_next().await? {
        if !piece.file_name.is_empty() {
            name = piece.file_name;
        }
        document.extend_from_slice(&piece.chunk);
        if piece.last {
            expected = Some(piece.sha256);
        }
    }
    if !expected.is_some_and(|hash| hash.eq_ignore_ascii_case(&sha256_hex(&document))) {
        return Err(ExportError::Malformed("incomplete document"));
    }

    let report = on_disk(move || {
        std::fs::create_dir_all(&folder)?;
        let mut temporary = files::shared_temporary(&folder)?;
        temporary.write_all(&document)?;
        let file_name = keep_as_new_file(temporary, &folder, stem(&name))?;
        let counts = Counts::of(&document);
        io::Result::Ok(ExportJsonResponse {
            file_name,
            bytes: i64::try_from(document.len()).unwrap_or(i64::MAX),
            memories: count(&counts.memories),
            activities: count(&counts.activities),
            notes: count(&counts.notes),
            ..Default::default()
        })
    })
    .await??;
    tracing::info!(bytes = report.bytes, "JSON export finished");
    Ok(report)
}

/// Hub 建议的文件名去掉扩展名。它只能是文件夹里的一个 JSON 文件。
fn stem(name: &str) -> &str {
    let is_usable = is_safe(name, Os::CURRENT) && !name.contains('/');
    name.strip_suffix(EXTENSION).filter(|stem| is_usable && !stem.is_empty()).unwrap_or(FALLBACK_NAME)
}

/// 给临时文件一个没有人用的名字，同名时加序号。返回最后的名字。
fn keep_as_new_file(mut temporary: NamedTempFile, folder: &Path, stem: &str) -> io::Result<String> {
    for number in 1.. {
        let name = if number == 1 { format!("{stem}{EXTENSION}") } else { format!("{stem}-{number}{EXTENSION}") };
        let target = folder.join(&name);
        temporary = match temporary.persist_noclobber(&target) {
            Ok(_) => return Ok(name),
            Err(error) if target.symlink_metadata().is_ok() => error.file,
            // 不支持"不覆盖地改名"的文件系统（exFAT、部分网络盘）。刚确认过没有同名的，普通的改名也不会覆盖谁。
            Err(error) => {
                error.file.persist(&target)?;
                return Ok(name);
            }
        };
    }
    unreachable!("every number is tried once and only existing files are skipped")
}

/// 文档里各有多少条：契约的流只带字节。
#[derive(Default, Deserialize)]
#[serde(default)]
struct Counts {
    memories: Vec<IgnoredAny>,
    activities: Vec<IgnoredAny>,
    notes: Vec<IgnoredAny>,
}

impl Counts {
    fn of(document: &[u8]) -> Self {
        serde_json::from_slice(document).unwrap_or_default()
    }
}

fn count(items: &[IgnoredAny]) -> i32 {
    i32::try_from(items.len()).unwrap_or(i32::MAX)
}
