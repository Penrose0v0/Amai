//! 等着事后识别的面：省电、识别积压时没有做的文字识别，等允许做重活时从原始缓冲里的那一帧补。
//!
//! 等待记在发件箱里，与它所在的批次同一个事务：批次被删除、被放弃时等待一起去掉，之后做完的识别不会写回来。

use jiff::Timestamp;
use rusqlite::types::Value;
use rusqlite::{Connection, OptionalExtension, Row, Transaction, params, params_from_iter};
use uuid::Uuid;

use super::records::MAX_POSTPONEMENT;
use super::{Outbox, OutboxError, from_unix_seconds, unix_seconds};
use crate::capture::{DeferredRecognition, SurfaceScope};
use crate::geometry::{Rect, UnitRect};
use crate::sealed::SealedSurface;
use crate::wire;

type Result<T> = std::result::Result<T, OutboxError>;

/// 一次事后识别：原始缓冲的一帧里一个窗口的范围，识别一次，结果填给 `targets` 里的每一个面。
#[derive(Clone, PartialEq)]
pub struct DeferredRecognitionTask {
    /// 要识别的那一个面（`targets` 的第一个）。
    pub surface_id: Uuid,
    pub wall_time: Timestamp,
    /// 见 [`DeferredRecognition::reason`]。
    pub reason: String,
    pub raw_ref: String,
    pub region: UnitRect,
    pub visible_parts: Vec<UnitRect>,
    pub coverage: Rect,
    /// 窗口的完整范围，识别出的坐标相对它归一化保存。
    pub frame: Rect,
    /// 已经失败过的次数。
    pub attempts: u32,
    pub targets: Vec<RecognitionTarget>,
}

/// 等着同一次识别的一个面。L4 按各自的应用与标题判定，与正常的批次相同。
#[derive(Clone, PartialEq)]
pub struct RecognitionTarget {
    pub surface_id: Uuid,
    pub wall_time: Timestamp,
    pub app_name: Option<String>,
    pub app_id: Option<String>,
    /// 已脱敏。
    pub window_title: Option<String>,
    /// 窗口级的面：内容全部属于这个应用。
    pub is_window: bool,
}

/// 标题是用户的内容，不进日志。
impl std::fmt::Debug for DeferredRecognitionTask {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "DeferredRecognitionTask({} surfaces, attempt {})", self.targets.len(), self.attempts)
    }
}

impl Outbox {
    /// 现在可以做的事后识别，按时间从早到晚。还没到重试时刻的不返回。
    pub fn pending_recognitions(&self, limit: usize) -> Result<Vec<DeferredRecognitionTask>> {
        let now = unix_seconds(self.now());
        let store = self.lock();
        // 重试时刻远在将来只能是系统时间被往回调过。
        let mut statement = store.connection.prepare_cached(
            "SELECT observation_id, wall_time, reason, raw_ref, region_x, region_y, region_w, region_h,
                    coverage_x, coverage_y, coverage_w, coverage_h, frame_x, frame_y, frame_w, frame_h,
                    visible_parts, attempts
             FROM deferred
             WHERE same_as IS NULL AND (retry_after IS NULL OR retry_after <= ?1 OR retry_after > ?2)
             ORDER BY wall_time, observation_id LIMIT ?3",
        )?;
        let mut rows = statement.query(params![now, now + 2.0 * MAX_POSTPONEMENT.as_secs_f64(), limit])?;
        let mut tasks = Vec::new();
        while let Some(row) = rows.next()? {
            match task(&store.connection, row) {
                Ok(task) => tasks.push(task),
                // 一条坏的不能挡住后面的。
                Err(OutboxError::Damaged) => tracing::error!("skipped a damaged deferred recognition"),
                Err(error) => return Err(error),
            }
        }
        Ok(tasks)
    }

    /// 这次没有做成：记下失败的次数与最早的重试时刻。已经不在等待中的不做任何事。
    pub fn postpone_recognition(&self, surface_id: Uuid, attempts: u32, retry_at: Timestamp) -> Result<()> {
        self.write(|tx, _| {
            tx.execute(
                "UPDATE deferred SET attempts = ?2, retry_after = ?3 WHERE observation_id = ?1",
                params![wire::id_text(surface_id), attempts, unix_seconds(retry_at)],
            )?;
            Ok(())
        })
    }
}

fn task(connection: &Connection, row: &Row<'_>) -> Result<DeferredRecognitionTask> {
    let id: String = row.get(0)?;
    let coverage = Rect::new(row.get(8)?, row.get(9)?, row.get(10)?, row.get(11)?);
    let frame = match (row.get(12)?, row.get(13)?, row.get(14)?, row.get(15)?) {
        (Some(x), Some(y), Some(width), Some(height)) => Rect::new(x, y, width, height),
        _ => coverage,
    };
    let parts: Option<String> = row.get(16)?;
    // 读不出来时不能当作"整块都属于这个窗口"：那样别的窗口的内容会算到它头上。
    let parts: Vec<[f64; 4]> = match parts {
        Some(json) => serde_json::from_str(&json).map_err(|_| OutboxError::Damaged)?,
        None => Vec::new(),
    };
    Ok(DeferredRecognitionTask {
        surface_id: parse_id(&id)?,
        wall_time: from_unix_seconds(row.get(1)?)?,
        reason: row.get(2)?,
        raw_ref: row.get(3)?,
        region: UnitRect::new(row.get(4)?, row.get(5)?, row.get(6)?, row.get(7)?),
        visible_parts: parts.into_iter().map(|[x, y, width, height]| UnitRect::new(x, y, width, height)).collect(),
        coverage,
        frame: if frame.is_empty() { coverage } else { frame },
        attempts: row.get(17)?,
        targets: targets(connection, &id)?,
    })
}

fn targets(connection: &Connection, id: &str) -> Result<Vec<RecognitionTarget>> {
    let mut statement = connection.prepare_cached(
        "SELECT observation_id, wall_time, scope, app_name, bundle_id, window_title FROM deferred
         WHERE observation_id = ?1 OR same_as = ?1 ORDER BY (observation_id = ?1) DESC, wall_time, observation_id",
    )?;
    let mut rows = statement.query([id])?;
    let mut targets = Vec::new();
    while let Some(row) = rows.next()? {
        targets.push(RecognitionTarget {
            surface_id: parse_id(&row.get::<_, String>(0)?)?,
            wall_time: from_unix_seconds(row.get(1)?)?,
            is_window: row.get_ref(2)?.as_str()? == scope_name(SurfaceScope::Window),
            app_name: row.get(3)?,
            app_id: row.get(4)?,
            window_title: row.get(5)?,
        });
    }
    Ok(targets)
}

fn parse_id(text: &str) -> Result<Uuid> {
    Uuid::try_parse(text).map_err(|_| OutboxError::Damaged)
}

const fn scope_name(scope: SurfaceScope) -> &'static str {
    match scope {
        SurfaceScope::Display => "display",
        SurfaceScope::Window => "window",
        SurfaceScope::App => "app",
    }
}

// MARK: 与记录同一个事务的操作

pub(super) fn insert(
    tx: &Transaction<'_>,
    surface: &SealedSurface,
    deferral: &DeferredRecognition,
    batch_id: &str,
    wall_time: f64,
) -> Result<()> {
    let parts: Vec<_> = deferral.visible_parts.iter().map(|part| [part.x, part.y, part.width, part.height]).collect();
    let parts = (!parts.is_empty()).then(|| serde_json::to_string(&parts));
    let parts = parts.transpose().map_err(|_| OutboxError::Damaged)?;
    let frame = surface.window.as_ref().map(|window| window.frame).filter(|frame| !frame.is_empty());
    let (region, coverage) = (&deferral.region, &deferral.coverage);
    // `same_as` 指向的那个面自己也在等别人时，直接指向最前面的那一个；它已经不在等了就自己排队。
    tx.prepare_cached(
        "INSERT OR REPLACE INTO deferred (
             observation_id, batch_id, wall_time, same_as, reason, raw_ref,
             region_x, region_y, region_w, region_h, coverage_x, coverage_y, coverage_w, coverage_h,
             frame_x, frame_y, frame_w, frame_h, visible_parts, scope, app_name, bundle_id, window_title
         ) VALUES (?1, ?2, ?3, (SELECT COALESCE(same_as, observation_id) FROM deferred WHERE observation_id = ?4),
                   ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23)",
    )?
    .execute(params![
        wire::id_text(surface.id),
        batch_id,
        wall_time,
        deferral.same_as.map(wire::id_text),
        deferral.reason,
        deferral.raw_ref,
        region.x,
        region.y,
        region.width,
        region.height,
        coverage.x,
        coverage.y,
        coverage.width,
        coverage.height,
        frame.map(|frame| frame.x),
        frame.map(|frame| frame.y),
        frame.map(|frame| frame.width),
        frame.map(|frame| frame.height),
        parts,
        scope_name(surface.scope),
        surface.app_name,
        surface.app_id,
        surface.window_title
    ])?;
    Ok(())
}

/// 它指向别的面（画面相同，只识别一次）。
pub(super) fn is_follower(tx: &Transaction<'_>, id: &str) -> Result<bool> {
    let mut statement =
        tx.prepare_cached("SELECT EXISTS(SELECT 1 FROM deferred WHERE observation_id = ?1 AND same_as IS NOT NULL)")?;
    Ok(statement.query_row([id], |row| row.get(0))?)
}

/// 结束一个面的等待，返回它所在批次的时间；已经不在等待中时为 `None`。
pub(super) fn take(tx: &Transaction<'_>, id: &str) -> Result<Option<f64>> {
    let mut statement = tx.prepare_cached("DELETE FROM deferred WHERE observation_id = ?1 RETURNING wall_time")?;
    let wall_time = statement.query_row([id], |row| row.get(0)).optional()?;
    // 指向它的各条改为自己排队：这一次的结果没有填给它们。
    tx.prepare_cached("UPDATE deferred SET same_as = NULL WHERE same_as = ?1")?.execute([id])?;
    Ok(wall_time)
}

pub(super) fn remove_batch(tx: &Transaction<'_>, batch_id: &str) -> Result<()> {
    tx.prepare_cached("DELETE FROM deferred WHERE batch_id = ?1")?.execute([batch_id])?;
    Ok(())
}

pub(super) fn remove_between(tx: &Transaction<'_>, start: f64, end: f64) -> Result<()> {
    tx.execute("DELETE FROM deferred WHERE wall_time >= ?1 AND wall_time <= ?2", [start, end])?;
    detach_orphans(tx)
}

/// 指向的面已经不在等待中的，改为自己排队。
pub(super) fn detach_orphans(tx: &Transaction<'_>) -> Result<()> {
    tx.prepare_cached(
        "UPDATE deferred SET same_as = NULL
         WHERE same_as IS NOT NULL AND same_as NOT IN (SELECT observation_id FROM deferred)",
    )?
    .execute([])?;
    Ok(())
}

/// 一个批次里还在等的各行，原样。
pub(super) fn of_batch(connection: &Connection, batch_id: &str) -> Result<Vec<Vec<Value>>> {
    let mut statement =
        connection.prepare_cached("SELECT * FROM deferred WHERE batch_id = ?1 ORDER BY wall_time, observation_id")?;
    let columns = statement.column_count();
    let rows = statement.query_map([batch_id], |row| (0..columns).map(|index| row.get(index)).collect())?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

/// 把另一个发件箱里取出的各行放进来。两边的表结构相同。
pub(super) fn restore(tx: &Transaction<'_>, rows: &[Vec<Value>]) -> Result<()> {
    for row in rows {
        let places = vec!["?"; row.len()].join(", ");
        tx.execute(&format!("INSERT OR IGNORE INTO deferred VALUES ({places})"), params_from_iter(row))?;
    }
    detach_orphans(tx)
}
