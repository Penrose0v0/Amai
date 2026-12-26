//! 发件箱在磁盘上的样子：目录、权限、表结构。
//!
//! ```text
//! outbox/                        0700
//! ├── outbox.sqlite(-wal/-shm)   0600
//! └── blobs/<sha256>             0600，见 `files`
//! ```
//!
//! 两个版本的 macOS Node 在同一个位置接着用同一个发件箱（升级与回退），所以表结构、迁移记录表（GRDB 的
//! `grdb_migrations`）和取值的写法必须完全一致：标识是大写的 UUID，时刻是 1970 年起的秒数，`digest` 是 SHA-256 的原始字节。
//! 已有的迁移不能改；`meta` 里可以加键，另一方会忽略不认识的键。

use std::fs::{self, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use jiff::Timestamp;
use rusqlite::{Connection, TransactionBehavior};

use super::OutboxError;
use crate::files::create_private_directory;

const DATABASE: &str = "outbox.sqlite";
pub(super) const BLOBS: &str = "blobs";

const MIGRATIONS: [(&str, &str); 2] = [
    ("v1", include_str!("schema_v1.sql")),
    // 从换下来的发件箱并进来的记录：原来的流与序号。中途被杀后重来时据此不重复写入。
    (
        "v2-adopted",
        "CREATE TABLE adopted (stream_id TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY (stream_id, seq)) WITHOUT ROWID",
    ),
];

/// 占用的统计，只在这个连接里（临时表与触发器，不改动文件里的结构）。
///
/// 上限在每次写入时都要检查，而 `record.bytes` 排在 `body` 之后：直接求和要把积压的全部正文从磁盘读一遍
///（`length(body)` 不用，长度在行首）。触发器与写入在同一个事务里，回滚时一起回滚，不会对不上。
const USAGE: &str = "
    CREATE TEMP TABLE usage (kind TEXT PRIMARY KEY, items INTEGER NOT NULL, bytes INTEGER NOT NULL);
    INSERT INTO usage SELECT 'batch', COUNT(*), COALESCE(SUM(length(body)), 0) FROM record WHERE kind = 'batch';
    INSERT INTO usage SELECT 'recognition', COUNT(*), COALESCE(SUM(length(body)), 0) FROM record WHERE kind = 'recognition';
    INSERT INTO usage SELECT 'gap', COUNT(*), COALESCE(SUM(length(body)), 0) FROM record WHERE kind = 'gap';
    INSERT INTO usage SELECT 'image', COUNT(*), COALESCE(SUM(bytes), 0) FROM blob;
    CREATE TEMP TRIGGER usage_record_added AFTER INSERT ON main.record BEGIN
        UPDATE usage SET items = items + 1, bytes = bytes + NEW.bytes WHERE kind = NEW.kind;
    END;
    CREATE TEMP TRIGGER usage_record_removed AFTER DELETE ON main.record BEGIN
        UPDATE usage SET items = items - 1, bytes = bytes - OLD.bytes WHERE kind = OLD.kind;
    END;
    CREATE TEMP TRIGGER usage_record_rewritten AFTER UPDATE OF bytes ON main.record BEGIN
        UPDATE usage SET bytes = bytes - OLD.bytes + NEW.bytes WHERE kind = NEW.kind;
    END;
    CREATE TEMP TRIGGER usage_image_added AFTER INSERT ON main.blob BEGIN
        UPDATE usage SET items = items + 1, bytes = bytes + NEW.bytes WHERE kind = 'image';
    END;
    CREATE TEMP TRIGGER usage_image_removed AFTER DELETE ON main.blob BEGIN
        UPDATE usage SET items = items - 1, bytes = bytes - OLD.bytes WHERE kind = 'image';
    END;
";

/// 打开 `directory` 里的发件箱，没有时建立。
pub(super) fn open(directory: &Path) -> Result<Connection, OutboxError> {
    for private in [directory, &directory.join(BLOBS)] {
        create_private_directory(private)?;
        restrict(private, 0o700)?;
    }
    let path = directory.join(DATABASE);
    // 先以 0600 建好：SQLite 给 -wal、-shm 沿用主文件的权限。
    let mut options = OpenOptions::new();
    options.write(true).create(true).truncate(false);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(&path)?;
    for name in [DATABASE, "outbox.sqlite-wal", "outbox.sqlite-shm"] {
        match restrict(&directory.join(name), 0o600) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            result => result?,
        }
    }

    let mut connection = Connection::open(&path)?;
    connection.set_prepared_statement_cache_capacity(64);
    connection.pragma_update(None, "journal_mode", "WAL")?;
    // 每次提交都同步：已经交给发件箱的记录在系统崩溃之后也还在。断电时最多丢掉还在驱动器缓存里的最后几条。
    connection.pragma_update(None, "synchronous", "FULL")?;
    // 检查点要等驱动器的缓存也写下去：macOS 的 fsync 不管它，断电会留下写了一半的数据库，积压的就全没了。
    // 系统自带的 SQLite 缺省就是开着的，随应用编译的不是。
    connection.pragma_update(None, "checkpoint_fullfsync", true)?;
    connection.pragma_update(None, "foreign_keys", true)?;
    // 删掉的内容在页面里清零，与 Hub 的数据库同一标准：用户删除之后不能还从文件里恢复出来。
    connection.pragma_update(None, "secure_delete", true)?;
    connection.pragma_update(None, "journal_size_limit", 32 * 1024)?;
    connection.pragma_update(None, "temp_store", "MEMORY")?;
    migrate(&mut connection)?;
    connection.execute_batch(USAGE)?;
    Ok(connection)
}

fn migrate(connection: &mut Connection) -> rusqlite::Result<()> {
    connection.execute_batch("CREATE TABLE IF NOT EXISTS grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")?;
    for (identifier, sql) in MIGRATIONS {
        let transaction = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let is_applied: bool = transaction.query_row(
            "SELECT EXISTS(SELECT 1 FROM grdb_migrations WHERE identifier = ?1)",
            [identifier],
            |row| row.get(0),
        )?;
        if !is_applied {
            transaction.execute_batch(sql)?;
            transaction.execute("INSERT INTO grdb_migrations (identifier) VALUES (?1)", [identifier])?;
            transaction.commit()?;
        }
    }
    Ok(())
}

/// 打不开是因为内容坏了，而不是暂时用不了。
///
/// 只有前者才换一个新的发件箱：磁盘满、没有权限、另一个进程正开着它时改名换新，会把还能用的记录搁在一边。
pub(super) fn is_unreadable(error: OutboxError) -> bool {
    use rusqlite::ffi;
    match error {
        OutboxError::Database(code) => {
            matches!(code & 0xff, ffi::SQLITE_ERROR | ffi::SQLITE_CORRUPT | ffi::SQLITE_NOTADB | ffi::SQLITE_MISMATCH)
        }
        OutboxError::Damaged => true,
        OutboxError::File(_) => false,
    }
}

// MARK: 改名留下的发件箱

/// 打不开的发件箱改名留在旁边，最多留这么久。
pub(super) const UNREADABLE_LIFETIME: Duration = Duration::from_secs(30 * 86400);

const UNREADABLE: &str = ".unreadable-";

/// 把打不开的发件箱改名为 `<名字>.unreadable-<时间>`。
pub(super) fn move_aside(directory: &Path, now: Timestamp) -> io::Result<PathBuf> {
    let name = name(directory)?;
    let aside = (now.as_second()..)
        .map(|stamp| directory.with_file_name(format!("{name}{UNREADABLE}{stamp}")))
        .find(|candidate| !candidate.exists())
        .ok_or(io::ErrorKind::AlreadyExists)?;
    fs::rename(directory, &aside)?;
    Ok(aside)
}

/// 删除 `parent` 里改名留下的发件箱：超过期限的，或 `lifetime` 为 `None` 时的全部。`name` 是 `None` 时不限是哪个发件箱的。
pub(super) fn remove_unreadable(
    parent: &Path,
    name: Option<&str>,
    lifetime: Option<Duration>,
    now: Timestamp,
) -> io::Result<()> {
    let oldest = lifetime.map(|lifetime| now - lifetime);
    let mut removed = 0;
    for entry in fs::read_dir(parent)? {
        let entry = entry?;
        let file_name = entry.file_name();
        let Some((of, stamp)) = file_name.to_str().and_then(|name| name.split_once(UNREADABLE)) else { continue };
        let moved_at = stamp.parse().ok().and_then(|seconds| Timestamp::from_second(seconds).ok());
        let is_expired = moved_at.zip(oldest).is_none_or(|(moved_at, oldest)| moved_at < oldest);
        if is_expired && name.is_none_or(|name| name == of) {
            fs::remove_dir_all(entry.path())?;
            removed += 1;
        }
    }
    if removed > 0 {
        tracing::info!(removed, "removed outboxes that could not be read");
    }
    Ok(())
}

pub(super) fn name(directory: &Path) -> io::Result<&str> {
    directory.file_name().and_then(|name| name.to_str()).ok_or(io::ErrorKind::InvalidInput.into())
}

// MARK: 权限

/// Windows 上不设：数据目录在用户自己的 `AppData` 里，沿用它的访问控制。
fn restrict(path: &Path, mode: u32) -> io::Result<()> {
    #[cfg(unix)]
    return fs::set_permissions(path, std::os::unix::fs::PermissionsExt::from_mode(mode));
    #[cfg(not(unix))]
    {
        let _ = mode;
        fs::metadata(path).map(drop)
    }
}
