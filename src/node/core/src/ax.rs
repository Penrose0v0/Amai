//! 读一个窗口的整棵控件树：遍历、裁剪、上限与按应用的预算。平台只提供逐个元素的读取（[`AxTreeSource`]）。
//!
//! 每个元素分两步读：先读结构（角色、位置、子元素），据此决定要不要读文字。
//!
//! - **密码框**：不读它的任何文字，不进入它的子元素，只记下位置，下游据此在图像上强制遮挡；位置不明时如实标记。
//! - **只保留可见的**：控件树读得到屏幕上看不见的内容（滚动区域之外的整篇文档、被别的窗口盖住的部分），
//!   不过滤的话保存下来的会超出"用户看到了什么"。报告了位置、却与可见区域不相交的元素连同子树一起跳过；没有位置的元素
//!   本身不保留，但继续看它的子元素；滚动区域把自己的范围作为子元素的裁剪边界。
//!   这只是几何上的近似：被同一窗口里别的元素盖住的、透明的文字照样会留下。
//! - 超过上限时停下，返回已读到的部分并如实标记。窗口对不上、应用不回应时报告读不到，不重试，也不去改变应用的状态。

use std::collections::HashMap;
use std::time::{Duration, Instant};

use unicode_segmentation::UnicodeSegmentation;

use crate::capture::{AxCapture, AxNode, AxSnapshot, AxTruncation, AxUnavailable, EditableRole};
use crate::geometry::Rect;
use crate::platform::{AxReadLimits, AxTarget};

/// 一次控件树查询的结果。
#[derive(Clone, Debug, PartialEq)]
pub enum AxFetch<T> {
    Value(T),
    /// 没有这个元素，或者它不支持所问的。跳过它，继续读别的。
    Failed,
    /// 元素还在，读它时出了错：里面有什么不知道，可能有密码框。继续读别的，但整棵树算没有读完。
    Broken,
    /// 目标应用在单条消息的时限内没有回应。整次读取到此为止。
    Unresponsive,
}

/// 一个元素的结构（第一步读取），不含任何文字。
#[derive(Clone, Debug)]
pub struct AxStructure<E> {
    /// 平台原始的角色名，见 [`AxNode::platform_role`]。
    pub platform_role: String,
    pub editable: Option<EditableRole>,
    /// 密码框。
    pub is_secure: bool,
    /// 会裁掉自己范围之外的子元素（滚动区域、网页区域）。
    pub clips_children: bool,
    /// 全局坐标。
    pub frame: Option<Rect>,
    pub children: Vec<E>,
    /// 表格、大纲、虚拟列表报告的当前可见的行。没有这个能力时为 `None`。
    pub visible_rows: Option<Vec<E>>,
    pub is_focused: bool,
}

/// 一个元素的文字（第二步读取）。多行文本区只给当前可见的那一段。
#[derive(Clone, Default, PartialEq)]
pub struct AxContent {
    pub title: Option<String>,
    pub value: Option<String>,
    pub description: Option<String>,
}

/// 控件树的 I/O 边界。实现必须是只读的：不设置任何属性、不执行任何动作。
///
/// 密码框由 [`read_tree`] 保护：对它们不调用 [`AxTreeSource::content`]。实现也不得在读结构时顺带读出它们的文字。
pub trait AxTreeSource {
    type Element;

    fn is_trusted(&self) -> bool;
    /// 目标窗口对应的元素。窗口对不上时为 `Value(None)`：配上去的树多半不属于截到的画面。
    fn window(&self, target: &AxTarget) -> AxFetch<Option<Self::Element>>;
    fn structure(&self, element: &Self::Element) -> AxFetch<AxStructure<Self::Element>>;
    fn content(&self, element: &Self::Element, structure: &AxStructure<Self::Element>) -> AxFetch<AxContent>;
}

/// 读一个窗口。阻塞，不得在界面线程上调用。
pub fn read_tree<S: AxTreeSource>(source: &S, target: &AxTarget, limits: &AxReadLimits) -> AxCapture {
    if !source.is_trusted() {
        return Err(AxUnavailable::NotTrusted);
    }
    let started = Instant::now();
    let root = match source.window(target) {
        AxFetch::Value(Some(root)) => root,
        AxFetch::Value(None) | AxFetch::Failed | AxFetch::Broken => return Err(AxUnavailable::WindowNotFound),
        AxFetch::Unresponsive => return Err(AxUnavailable::Unresponsive),
    };

    let mut snapshot = AxSnapshot::default();
    let mut text_length = 0;
    // 先序（文档顺序）遍历，用显式的栈：树的深度由目标应用决定，不能拿来递归。
    // 每个元素带着它能露出来的范围：窗口的可见区域，再被祖先里的滚动区域逐层裁小。
    let mut stack = vec![(root, 0u32, target.visible_region.clone())];
    while let Some((element, depth, clip)) = stack.pop() {
        let nodes = u32::try_from(snapshot.nodes.len()).unwrap_or(u32::MAX);
        if nodes >= limits.max_nodes || snapshot.visited_count >= limits.max_visited {
            mark(&mut snapshot, AxTruncation::NodeLimit);
            break;
        }
        if started.elapsed() >= limits.time_limit {
            mark(&mut snapshot, AxTruncation::TimeLimit);
            break;
        }
        if text_length >= limits.max_total_text_length {
            mark(&mut snapshot, AxTruncation::TextLimit);
            break;
        }
        snapshot.visited_count += 1;

        let structure = match source.structure(&element) {
            AxFetch::Value(structure) => structure,
            AxFetch::Failed => continue,
            AxFetch::Broken => {
                mark(&mut snapshot, AxTruncation::Unreadable);
                continue;
            }
            AxFetch::Unresponsive => {
                mark(&mut snapshot, AxTruncation::Unresponsive);
                break;
            }
        };
        let frame = structure.frame.filter(|frame| !frame.is_empty());
        let is_visible = frame.map(|frame| clip.iter().any(|part| part.intersects(&frame)));

        if structure.is_secure {
            match (frame, is_visible) {
                (Some(frame), Some(true)) => {
                    snapshot.secure_field_frames.push(frame);
                    snapshot.nodes.push(AxNode {
                        platform_role: structure.platform_role,
                        editable: None,
                        title: None,
                        value: None,
                        description: None,
                        frame: Some(frame),
                        depth,
                        child_count: 0,
                        is_focused: structure.is_focused,
                    });
                }
                (Some(_), _) => {}
                (None, _) => snapshot.has_unlocated_secure_field = true,
            }
            continue;
        }

        let is_window = depth == 0;
        if !is_window && is_visible == Some(false) {
            continue;
        }
        if is_window || is_visible == Some(true) {
            let content = match source.content(&element, &structure) {
                AxFetch::Value(content) => content,
                AxFetch::Failed => AxContent::default(),
                AxFetch::Broken => {
                    mark(&mut snapshot, AxTruncation::Unreadable);
                    AxContent::default()
                }
                AxFetch::Unresponsive => {
                    mark(&mut snapshot, AxTruncation::Unresponsive);
                    break;
                }
            };
            let mut clipped = |text: Option<String>| clip_text(text, limits.max_text_length, &mut snapshot);
            let node = AxNode {
                title: clipped(content.title),
                value: clipped(content.value),
                description: clipped(content.description),
                platform_role: structure.platform_role.clone(),
                editable: structure.editable,
                frame: structure.frame,
                depth,
                child_count: u32::try_from(structure.children.len()).unwrap_or(u32::MAX),
                is_focused: structure.is_focused,
            };
            text_length += node.texts().into_iter().map(text_size).sum::<u32>();
            snapshot.nodes.push(node);
        }

        // 表格与大纲只看当前可见的行，不逐个询问屏幕外成千上万行的位置。
        let children = structure.visible_rows.filter(|rows| !rows.is_empty()).unwrap_or(structure.children);
        if children.is_empty() {
            continue;
        }
        if depth >= limits.max_depth {
            mark(&mut snapshot, AxTruncation::DepthLimit);
            continue;
        }
        let child_clip = match frame {
            Some(frame) if structure.clips_children => {
                clip.iter().filter_map(|part| part.intersection(&frame)).collect()
            }
            _ => clip,
        };
        stack.extend(children.into_iter().rev().map(|child| (child, depth + 1, child_clip.clone())));
    }

    if snapshot.nodes.is_empty() && snapshot.truncations.contains(&AxTruncation::Unresponsive) {
        return Err(AxUnavailable::Unresponsive);
    }
    snapshot.elapsed_ms = u32::try_from(started.elapsed().as_millis()).unwrap_or(u32::MAX);
    Ok(snapshot)
}

fn mark(snapshot: &mut AxSnapshot, reason: AxTruncation) {
    if !snapshot.truncations.contains(&reason) {
        snapshot.truncations.push(reason);
    }
}

/// 字素簇的个数。
fn text_size(text: &str) -> u32 {
    let size = if text.is_ascii() { text.len() } else { text.graphemes(true).count() };
    u32::try_from(size).unwrap_or(u32::MAX)
}

fn clip_text(text: Option<String>, max: u32, snapshot: &mut AxSnapshot) -> Option<String> {
    let text = text.filter(|text| !text.is_empty())?;
    // 字素簇不会比字节多。
    if text.len() <= max as usize {
        return Some(text);
    }
    match text.grapheme_indices(true).nth(max as usize) {
        None => Some(text),
        Some((end, _)) => {
            mark(snapshot, AxTruncation::TextLimit);
            Some(text[..end].to_owned())
        }
    }
}

// MARK: 窗口对应

/// 按位置与标题把控件树里的窗口与窗口清单里的窗口对上，用于平台没有公开的直接对应方式时（macOS）。
///
/// - 位置尺寸一致的只有一个，就是它；
/// - 有几个叠在同一位置（系统标签页的每个标签是一个窗口），再看标题，仍分不清就放弃；
/// - 位置对不上（个别应用的窗口带看不见的边框）时，要求标题相同且范围大体重合。
///
/// 对不上返回 `None`：窗口在两次读取之间动过，或者应用没有暴露它。
pub fn match_window(title: Option<&str>, frame: &Rect, candidates: &[(Option<String>, Option<Rect>)]) -> Option<usize> {
    const TOLERANCE: f64 = 2.0;
    const MINIMUM_OVERLAP: f64 = 0.8;
    let close = |a: f64, b: f64| (a - b).abs() <= TOLERANCE;
    let indices = |accept: &dyn Fn(&Rect) -> bool| -> Vec<usize> {
        candidates
            .iter()
            .enumerate()
            .filter(|(_, (_, other))| other.as_ref().is_some_and(accept))
            .map(|(index, _)| index)
            .collect()
    };
    let same_frame = indices(&|other| {
        close(other.x, frame.x)
            && close(other.y, frame.y)
            && close(other.width, frame.width)
            && close(other.height, frame.height)
    });
    if let [only] = same_frame.as_slice() {
        return Some(*only);
    }
    let title = title.filter(|title| !title.is_empty())?;
    let pool = if same_frame.is_empty() {
        indices(&|other| {
            let shared = other.intersection(frame).map_or(0.0, |rect| rect.area());
            let union = other.area() + frame.area() - shared;
            union > 0.0 && shared / union >= MINIMUM_OVERLAP
        })
    } else {
        same_frame
    };
    let mut same_title = pool.into_iter().filter(|index| candidates[*index].0.as_deref() == Some(title));
    let first = same_title.next()?;
    same_title.next().is_none().then_some(first)
}

// MARK: 预算

/// 按应用自适应的读取间隔：一个应用的树读起来越慢，读它的间隔就越长。
///
/// 控件树的查询在目标应用的主线程上执行，树大的应用（浏览器、Electron）每读一次都会顿一下。同一个应用的几个窗口共用
/// 一份预算：慢的应用在一个间隔内只读一个窗口（从前到后询问，焦点窗口先得到）。
#[derive(Clone, Debug)]
pub struct AxBudget {
    configuration: AxBudgetConfiguration,
    apps: HashMap<String, AppReads>,
}

/// 一档：最近耗时的中位数不超过 `up_to_ms` 时，两次读取之间至少隔 `minimum_interval`。
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AxBudgetTier {
    pub up_to_ms: u32,
    pub minimum_interval: Duration,
}

#[derive(Clone, Debug, PartialEq)]
pub struct AxBudgetConfiguration {
    /// 从快到慢。超过最后一档的仍算最后一档。
    pub tiers: Vec<AxBudgetTier>,
    /// 参与分档的最近读取次数。
    pub sample_count: usize,
    /// 最多记住多少个应用，超出时丢掉最久没读的。
    pub max_apps: usize,
    /// **焦点窗口**两次读取之间的最长间隔：那一刻读不到就无法事后补回，而焦点窗口的内容与密码框位置最要紧。
    /// 代价是目标应用主线程的时间：按 3 秒、每次约 200 ms 算，最坏约 7%。
    pub focused_maximum_interval: Duration,
    /// 中位数超过它时焦点窗口也按所在档位：多数读取撞到了时限，频繁去读会让应用明显卡顿，读到的也多半不完整。
    pub focused_slow_above_ms: u32,
}

impl Default for AxBudgetConfiguration {
    fn default() -> Self {
        let tier = |up_to_ms, seconds| AxBudgetTier { up_to_ms, minimum_interval: Duration::from_secs(seconds) };
        Self {
            tiers: vec![tier(40, 0), tier(120, 3), tier(240, 15), tier(u32::MAX, 60)],
            sample_count: 8,
            max_apps: 64,
            focused_maximum_interval: Duration::from_secs(3),
            focused_slow_above_ms: 250,
        }
    }
}

#[derive(Clone, Debug, Default)]
struct AppReads {
    samples_ms: Vec<u32>,
    last_read_at: u64,
}

impl Default for AxBudget {
    fn default() -> Self {
        Self::new(AxBudgetConfiguration::default())
    }
}

impl AxBudget {
    pub fn new(configuration: AxBudgetConfiguration) -> Self {
        Self { configuration, apps: HashMap::new() }
    }

    /// 应用的标识：有应用标识用它，没有就按进程。
    pub fn key(app_id: Option<&str>, pid: u32) -> String {
        app_id.map_or_else(|| format!("pid:{pid}"), str::to_lowercase)
    }

    /// 最近几次读取耗时的中位数；没读过时为 `None`。
    pub fn median_ms(&self, app: &str) -> Option<u32> {
        let mut samples = self.apps.get(app)?.samples_ms.clone();
        samples.sort_unstable();
        samples.get(samples.len() / 2).copied()
    }

    /// 两次读取之间的最短间隔。没读过的应用在最快的一档：先读一次才知道它有多慢。
    pub fn minimum_interval(&self, app: &str, focused: bool) -> Duration {
        let median = self.median_ms(app).unwrap_or(0);
        let tiers = &self.configuration.tiers;
        let interval = tiers
            .iter()
            .find(|tier| median <= tier.up_to_ms)
            .or(tiers.last())
            .map_or(Duration::ZERO, |tier| tier.minimum_interval);
        if focused && median <= self.configuration.focused_slow_above_ms {
            interval.min(self.configuration.focused_maximum_interval)
        } else {
            interval
        }
    }

    pub fn allows(&self, app: &str, now_nanos: u64, focused: bool) -> bool {
        let Some(reads) = self.apps.get(app) else { return true };
        let interval = u64::try_from(self.minimum_interval(app, focused).as_nanos()).unwrap_or(u64::MAX);
        now_nanos >= reads.last_read_at.saturating_add(interval)
    }

    /// 记下一次读取。读不到（没有回应、超时）也要记：否则会每一批都去敲一个不回应的应用。
    pub fn record(&mut self, app: &str, capture: &AxCapture, now_nanos: u64) {
        let elapsed_ms = match capture {
            // 撞到时限的，实际耗时被截断了，按最慢的一档计。
            Ok(snapshot)
                if snapshot.truncations.contains(&AxTruncation::TimeLimit)
                    || snapshot.truncations.contains(&AxTruncation::Unresponsive) =>
            {
                u32::MAX
            }
            Ok(snapshot) => snapshot.elapsed_ms,
            Err(AxUnavailable::Unresponsive | AxUnavailable::TimedOut) => u32::MAX,
            // 没有读到树，谈不上快慢。
            Err(AxUnavailable::WindowNotFound | AxUnavailable::NotTrusted) => return,
        };
        let reads = self.apps.entry(app.to_owned()).or_default();
        reads.samples_ms.push(elapsed_ms);
        if reads.samples_ms.len() > self.configuration.sample_count {
            reads.samples_ms.remove(0);
        }
        reads.last_read_at = now_nanos;
        if self.apps.len() > self.configuration.max_apps {
            let oldest = self.apps.iter().min_by_key(|(_, reads)| reads.last_read_at).map(|(app, _)| app.clone());
            if let Some(oldest) = oldest {
                self.apps.remove(&oldest);
            }
        }
    }
}

#[cfg(test)]
mod tests;
