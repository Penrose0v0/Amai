//! 图像文件：`blobs/<sha256>`，已封装、已永久脱敏。相同的画面只有一份文件。

use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use bytes::Bytes;
use sha2::{Digest, Sha256};

use crate::files::replace_durably;

pub(super) struct BlobFiles {
    directory: PathBuf,
}

impl BlobFiles {
    pub fn new(directory: PathBuf) -> Self {
        Self { directory }
    }

    /// 返回时文件已经完整地在磁盘上：之后才提交引用它的记录。
    pub fn write(&self, sha256: &str, data: &[u8]) -> io::Result<()> {
        let target = self.directory.join(sha256);
        // 同一张图被多个面引用。大小不对说明上一次没写完，重写。
        if fs::metadata(&target).is_ok_and(|existing| existing.len() == data.len() as u64) {
            return Ok(());
        }
        replace_durably(&target, data)?;
        sync_directory(&self.directory)
    }

    /// 文件不见了，或内容与哈希对不上时为 `None`。
    pub fn read(&self, sha256: &str) -> Option<Bytes> {
        let data = fs::read(self.directory.join(sha256)).ok()?;
        (hash_text(&data) == sha256).then(|| data.into())
    }

    /// 删不掉的留给下次清扫：没有记录引用它们了，不影响别的。
    pub fn remove(&self, names: &[String]) {
        for name in names {
            if let Err(error) = fs::remove_file(self.directory.join(name))
                && error.kind() != io::ErrorKind::NotFound
            {
                tracing::warn!(kind = %error.kind(), "an outbox image could not be deleted");
            }
        }
    }

    /// 删掉没有记录引用的文件：写到一半中断留下的临时文件、记录没有提交成功的图像。
    pub fn sweep(&self, known: &HashSet<String>) -> io::Result<()> {
        let mut orphans = Vec::new();
        for entry in fs::read_dir(&self.directory)? {
            if let Ok(name) = entry?.file_name().into_string()
                && !known.contains(&name)
            {
                orphans.push(name);
            }
        }
        self.remove(&orphans);
        Ok(())
    }
}

/// 契约里图像的标识。
pub(super) fn hash_text(data: &[u8]) -> String {
    hex::encode(Sha256::digest(data))
}

/// 新的目录项也要落盘。Windows 上不能（也不需要）这样打开目录。
fn sync_directory(directory: &Path) -> io::Result<()> {
    if cfg!(unix) { fs::File::open(directory)?.sync_all() } else { Ok(()) }
}
