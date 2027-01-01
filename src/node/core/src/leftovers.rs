//! 从 v0.2 升级上来的设备上留着的旧数据与备份。
//!
//! 升级从不删除它们：它们是回到旧版本的依据。但它们也是用户数据的副本，在界面里删除一段时间的记录并不会改动它们，
//! 所以要让用户看得到有哪些、占多少空间，并能在确认之后一次删掉。
//!
//! 只认得固定的几处。主数据库、现在的记忆导出、配置与原始缓冲都不在其中，不会被碰到。

use std::fs::{self, Metadata};
use std::io;
use std::path::{Path, PathBuf};

use amai_contract::node::{Leftover, LeftoverKind};

use crate::instance::NodePaths;

pub struct Leftovers {
    root: PathBuf,
    memory: PathBuf,
}

struct Candidate {
    kind: LeftoverKind,
    path: PathBuf,
    /// 由所在的位置与名字组成，两次扫描之间不变。
    id: String,
}

impl Leftovers {
    pub fn new(paths: &NodePaths, memory: impl Into<PathBuf>) -> Self {
        Self { root: paths.root().to_owned(), memory: memory.into() }
    }

    /// 存在的项目与各自占用的空间。只看目录结构与文件大小，不读内容。要走完整个目录，不能在界面线程上调用。
    pub fn scan(&self) -> Vec<Leftover> {
        // 空目录不算。
        self.candidates().iter().map(Candidate::measure).filter(|item| item.bytes > 0).collect()
    }

    /// 删掉 `ids` 指的项目，不认得的忽略。返回没能删掉的。
    pub fn remove(&self, ids: &[String]) -> Vec<Leftover> {
        let chosen = self.candidates().into_iter().filter(|candidate| ids.contains(&candidate.id));
        chosen
            .filter(|candidate| match remove(&candidate.path) {
                Ok(()) => false,
                Err(error) => {
                    tracing::warn!(kind = ?error.kind(), "a leftover could not be removed");
                    true
                }
            })
            .map(|candidate| candidate.measure())
            .collect()
    }

    fn candidates(&self) -> Vec<Candidate> {
        const INDEX: [&str; 5] =
            ["memory.sqlite", "memory.sqlite-wal", "memory.sqlite-shm", "memory-sync.json", "consolidation.json"];

        let archive = self.memory.join(".archive");
        let mut list = Vec::new();
        for name in names(&self.root) {
            let kind = match name.as_str() {
                "extracted" => LeftoverKind::Extracted,
                "snapshots" => LeftoverKind::Snapshots,
                name if name.starts_with("extracted.bak-") => LeftoverKind::Extracted,
                name if ["upgrade-backup-", "switch-archive-", "rollback-archive-"]
                    .iter()
                    .any(|prefix| name.starts_with(prefix)) =>
                {
                    LeftoverKind::Backup
                }
                _ => continue,
            };
            list.push(Candidate { kind, path: self.root.join(&name), id: format!("data/{name}") });
        }
        for name in names(&archive) {
            if name.starts_with("pre-sqlite-") || name == "schema-v1" {
                let path = archive.join(&name);
                list.push(Candidate { kind: LeftoverKind::MemoryArchive, path, id: format!("memory/{name}") });
            }
        }
        for name in INDEX {
            let path = self.root.join("index").join(name);
            list.push(Candidate { kind: LeftoverKind::LegacyIndex, path, id: format!("index/{name}") });
        }
        list
    }
}

impl Candidate {
    fn measure(&self) -> Leftover {
        Leftover {
            id: self.id.clone(),
            kind: self.kind.into(),
            bytes: i64::try_from(size(&self.path)).unwrap_or(i64::MAX),
            ..Default::default()
        }
    }
}

/// 目录里的名字，排好序。目录不存在时为空。
fn names(directory: &Path) -> Vec<String> {
    let entries = fs::read_dir(directory).into_iter().flatten().flatten();
    let mut names: Vec<String> = entries.filter_map(|entry| entry.file_name().into_string().ok()).collect();
    names.sort();
    names
}

/// 占用的磁盘空间。不跟随符号链接：链接到别处的内容不属于它。
fn size(path: &Path) -> u64 {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => {
            fs::read_dir(path).into_iter().flatten().flatten().map(|entry| size(&entry.path())).sum()
        }
        Ok(metadata) if metadata.is_file() => allocated(&metadata),
        _ => 0,
    }
}

#[cfg(unix)]
fn allocated(metadata: &Metadata) -> u64 {
    std::os::unix::fs::MetadataExt::blocks(metadata) * 512
}

#[cfg(not(unix))]
fn allocated(metadata: &Metadata) -> u64 {
    metadata.len()
}

fn remove(path: &Path) -> io::Result<()> {
    let removed = match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_dir() => fs::remove_dir_all(path),
        Ok(_) => fs::remove_file(path),
        Err(error) => Err(error),
    };
    removed.or_else(|error| if error.kind() == io::ErrorKind::NotFound { Ok(()) } else { Err(error) })
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use super::*;
    use crate::instance::Os;

    struct Fixture {
        directory: tempfile::TempDir,
        leftovers: Leftovers,
    }

    impl Fixture {
        fn new() -> Self {
            let directory = tempfile::tempdir().unwrap();
            let paths = NodePaths::new(directory.path().join("support"), Os::MacOs);
            let leftovers = Leftovers::new(&paths, directory.path().join("memory"));
            Self { directory, leftovers }
        }

        fn write(&self, relative: &str) -> PathBuf {
            let path = self.directory.path().join(relative);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, "synthetic").unwrap();
            path
        }
    }

    fn ids(items: &[Leftover]) -> Vec<String> {
        items.iter().map(|item| item.id.clone()).collect()
    }

    #[test]
    fn a_new_installation_has_none() {
        let fixture = Fixture::new();
        assert!(fixture.leftovers.scan().is_empty());
        for kept in ["support/config.json", "support/store/amai.sqlite", "memory/general.md"] {
            fixture.write(kept);
        }
        // 早先的版本每次启动都会建立的空目录。
        fs::create_dir_all(fixture.directory.path().join("support/extracted/2026-10-19")).unwrap();
        assert!(fixture.leftovers.scan().is_empty());
    }

    #[test]
    fn lists_and_removes_only_legacy_data_and_backups() {
        let fixture = Fixture::new();
        let kept = [
            "support/config.json",
            "support/store/amai.sqlite",
            "support/raw/2026-12-01/segment.mov",
            "support/index/assistant.sqlite",
            "support/index/assistant-recall.sqlite",
            "support/store-adoption-backups/20261216/manifest.json",
            "memory/general.md",
            "memory/daily/2026-12-01.md",
            "memory/.conflicts/general.md",
        ]
        .map(|path| fixture.write(path));
        let legacy = [
            "support/extracted/2026-10-19/segments.json",
            "support/extracted.bak-20261020-132252/2026-10-19/segments.json",
            "support/snapshots/2026-10-19/general.md",
            "support/upgrade-backup-20261207-101500/manifest.json",
            "support/switch-archive-20261128-143359/amai-before-switch.sqlite",
            "memory/.archive/pre-sqlite-20261207-101500/general.md",
            "memory/.archive/schema-v1/summary.md",
            "support/index/memory.sqlite",
            "support/index/consolidation.json",
        ]
        .map(|path| fixture.write(path));

        let items = fixture.leftovers.scan();
        assert_eq!(items.len(), legacy.len());
        assert!(items.iter().all(|item| item.bytes >= 9));
        let kinds: BTreeSet<i32> = items.iter().map(|item| item.kind.to_i32()).collect();
        assert_eq!(kinds, (1..=5).collect());

        assert!(fixture.leftovers.remove(&ids(&items)).is_empty());
        assert!(legacy.iter().all(|path| !path.exists()));
        assert!(kept.iter().all(|path| path.exists()));
        assert!(fixture.leftovers.scan().is_empty());
        // 已经不在了：不算失败。
        assert!(fixture.leftovers.remove(&ids(&items)).is_empty());
    }

    #[test]
    fn ids_cannot_point_anywhere_else() {
        let fixture = Fixture::new();
        let database = fixture.write("support/store/amai.sqlite");
        let forged = ["data/store", "data/extracted/../store", "../support/store", "store/amai.sqlite", ""];
        assert!(fixture.leftovers.remove(&forged.map(str::to_owned)).is_empty());
        assert!(database.exists());
    }

    #[cfg(unix)]
    #[test]
    fn a_link_is_removed_without_touching_its_target() {
        let fixture = Fixture::new();
        let outside = fixture.write("elsewhere/keep.md");
        fixture.write("support/snapshots/2026-10-19/general.md");
        let snapshots = fixture.directory.path().join("support/snapshots");
        std::os::unix::fs::symlink(outside.parent().unwrap(), snapshots.join("link")).unwrap();
        std::os::unix::fs::symlink(outside.parent().unwrap(), fixture.directory.path().join("support/extracted"))
            .unwrap();
        let items = fixture.leftovers.scan();
        assert_eq!(ids(&items), ["data/snapshots"]);
        assert!(fixture.leftovers.remove(&["data/snapshots".into(), "data/extracted".into()]).is_empty());
        assert!(outside.exists() && !snapshots.exists());
    }

    #[cfg(unix)]
    #[test]
    fn what_could_not_be_removed_is_returned() {
        use std::os::unix::fs::PermissionsExt;
        let fixture = Fixture::new();
        let file = fixture.write("support/snapshots/day/general.md");
        let set_mode = |mode| fs::set_permissions(file.parent().unwrap(), PermissionsExt::from_mode(mode)).unwrap();
        set_mode(0o555);
        let failed = fixture.leftovers.remove(&["data/snapshots".into()]);
        set_mode(0o755);
        assert_eq!(ids(&failed), ["data/snapshots"]);
        assert!(failed[0].bytes > 0);
    }
}
