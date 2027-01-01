//! 文字识别：Apple Vision，在本机上执行。

use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use amai_node_core::capture::{OcrLine, OcrResult};
use amai_node_core::geometry::UnitRect;
use amai_node_core::platform::{RecognizeError, TextRecognizer};
use bytes::Bytes;
use dispatch2::{DispatchQoS, DispatchQueue, GlobalQueueIdentifier};
use futures::future::BoxFuture;
use objc2::AnyThread;
use objc2::rc::{Retained, autoreleasepool};
use objc2_foundation::{NSArray, NSData, NSDictionary, NSError, NSString};
use objc2_vision::{
    VNImageRequestHandler, VNRecognizeTextRequest, VNRecognizedTextObservation, VNRequest,
    VNRequestTextRecognitionLevel,
};
use tokio::sync::{Semaphore, oneshot};

/// 语言的优先顺序。实际使用其中系统支持的。
const LANGUAGES: [&str; 4] = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"];

/// 同时进行的识别。后台的窗口识别之外，还容得下用户发起的一次屏幕读取；识别卡住时也不会占用更多线程。
const CONCURRENCY: usize = 2;

/// 两次重新载入模型之间至少隔这么久；没有用就加倍，最长约一小时。
const RELOAD_INTERVAL: Duration = Duration::from_secs(60);

/// 中线高低差在这之内的两段文字算同一行。
const ROW_TOLERANCE: f64 = 0.01;

/// Vision 文字识别。
#[derive(Clone, Debug)]
pub struct VisionTextRecognizer {
    slots: Arc<Semaphore>,
    reload: Arc<Mutex<Reload>>,
}

impl VisionTextRecognizer {
    pub fn new() -> Self {
        Self { slots: Arc::new(Semaphore::new(CONCURRENCY)), reload: Arc::default() }
    }
}

impl Default for VisionTextRecognizer {
    fn default() -> Self {
        Self::new()
    }
}

impl TextRecognizer for VisionTextRecognizer {
    fn recognize(&self, jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        Box::pin(async move {
            let slot = self.slots.clone().acquire_owned().await.map_err(|_| RecognizeError("closed".into()))?;
            let reload = self.reload.clone();
            let (reply, result) = oneshot::channel();
            // 用系统的低优先级队列：识别是后台工作，不与前台应用争性能核。
            let qos = GlobalQueueIdentifier::QualityOfService(DispatchQoS::Utility);
            DispatchQueue::global_queue(qos).exec_async(move || {
                // 名额跟着这段工作走：调用方不等了，也要等它真的结束才让出。
                let _slot = slot;
                if !reply.is_closed() {
                    let _ = reply.send(autoreleasepool(|_| recognize(&jpeg, &reload)));
                }
            });
            result.await.map_err(|_| RecognizeError("no reply".into()))?.map_err(|error| {
                // 只留域名与代码，不带系统的描述。
                RecognizeError(format!("{}#{}", error.domain(), error.code()))
            })
        })
    }
}

fn recognize(jpeg: &[u8], reload: &Mutex<Reload>) -> Result<OcrResult, Retained<NSError>> {
    let error = match perform(jpeg, None) {
        Ok(result) => return Ok(result),
        Err(error) => error,
    };
    // 同时失败的另一次可能正在重新载入。等它做完，先照常再试一次。
    let mut reload = reload.lock().unwrap_or_else(PoisonError::into_inner);
    if let Ok(result) = perform(jpeg, None) {
        return Ok(result);
    }
    let started = Instant::now();
    if !reload.is_due(started) {
        return Err(error);
    }
    let result = perform(jpeg, Some(&reload.unused_word())).and_then(|_| perform(jpeg, None));
    reload.finished(result.is_ok(), Instant::now());
    let elapsed = started.elapsed().as_secs();
    tracing::warn!(is_working = result.is_ok(), elapsed, "text recognition stopped working; loaded its models again");
    result
}

/// 识别失灵之后重新载入模型的记录。
///
/// 系统把编译好的模型放在 `~/Library/Caches` 里应用自己的目录下。运行中那里被清空之后（清理工具，或系统腾出磁盘空间），
/// 这个进程的每一次识别都会失败，直到重新启动。没有公开的接口让系统重新载入，但配置没有用过的请求会：系统重新编译一遍
/// （约 12 秒），之后原来的配置也恢复正常。
#[derive(Debug, Default)]
struct Reload {
    count: u32,
    /// 最近连续几次没有用。
    failures: u32,
    finished_at: Option<Instant>,
}

impl Reload {
    fn is_due(&self, now: Instant) -> bool {
        let interval = RELOAD_INTERVAL * 2_u32.pow(self.failures.min(6));
        self.finished_at.is_none_or(|finished_at| now.saturating_duration_since(finished_at) >= interval)
    }

    /// 每次不同：用过的配置不会再载入一次。
    fn unused_word(&mut self) -> String {
        self.count += 1;
        format!("reload{}", self.count)
    }

    fn finished(&mut self, is_working: bool, now: Instant) {
        self.failures = if is_working { 0 } else { self.failures + 1 };
        self.finished_at = Some(now);
    }
}

/// `custom_word` 只用来让这个请求的配置与以前的都不同。
fn perform(jpeg: &[u8], custom_word: Option<&str>) -> Result<OcrResult, Retained<NSError>> {
    let request = VNRecognizeTextRequest::new();
    // 只有这个级别支持中文与日文。
    request.setRecognitionLevel(VNRequestTextRecognitionLevel::Accurate);
    request.setUsesLanguageCorrection(true);
    if let Some(languages) = usable_languages(&request) {
        request.setRecognitionLanguages(&languages);
    }
    if let Some(word) = custom_word {
        request.setCustomWords(&NSArray::from_retained_slice(&[NSString::from_str(word)]));
    }
    let handler = VNImageRequestHandler::initWithData_options(
        VNImageRequestHandler::alloc(),
        &NSData::with_bytes(jpeg),
        &NSDictionary::new(),
    );
    handler.performRequests_error(&NSArray::from_slice(&[&*request as &VNRequest]))?;
    let observations = request.results().unwrap_or_default();
    let mut lines: Vec<OcrLine> = observations.iter().filter_map(|observation| line(&observation)).collect();
    sort_in_reading_order(&mut lines);
    Ok(OcrResult { lines })
}

fn usable_languages(request: &VNRecognizeTextRequest) -> Option<Retained<NSArray<NSString>>> {
    // SAFETY: 没有额外的前提。
    let supported = unsafe { request.supportedRecognitionLanguagesAndReturnError() }.ok()?;
    let languages: Vec<_> = LANGUAGES
        .iter()
        .map(|language| NSString::from_str(language))
        .filter(|it| supported.containsObject(it))
        .collect();
    (!languages.is_empty()).then(|| NSArray::from_retained_slice(&languages))
}

fn line(observation: &VNRecognizedTextObservation) -> Option<OcrLine> {
    let candidate = observation.topCandidates(1).firstObject()?;
    let text = candidate.string().to_string();
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    // SAFETY: 只读属性。
    let bounds = unsafe { observation.boundingBox() };
    let (origin, size) = (bounds.origin, bounds.size);
    Some(OcrLine {
        text: text.to_owned(),
        confidence: Some(candidate.confidence()),
        // Vision 的原点在左下。
        bounds: Some(UnitRect::new(origin.x, 1.0 - (origin.y + size.height), size.width, size.height)),
    })
}

/// 从上到下，同一行内从左到右。
///
/// 一行以其中最靠上的一段为准，中线与它相差在 [`ROW_TOLERANCE`] 之内的归进来。不能把"相差不多就比左右"直接当作
/// 比较函数：那不是全序（甲乙同行、乙丙同行、甲丙不同行），标准库的排序遇到它可能 panic。
fn sort_in_reading_order(lines: &mut [OcrLine]) {
    let bounds = |line: &OcrLine| line.bounds.unwrap_or_default();
    let middle = |line: &OcrLine| bounds(line).y + bounds(line).height / 2.0;
    lines.sort_by(|a, b| middle(a).total_cmp(&middle(b)));
    let mut rest = lines;
    while let Some(first) = rest.first() {
        let limit = middle(first) + ROW_TOLERANCE;
        let (row, below) = rest.split_at_mut(rest.partition_point(|line| middle(line) <= limit));
        row.sort_by(|a, b| bounds(a).x.total_cmp(&bounds(b).x));
        rest = below;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sorted(lines: &[(&str, f64, f64)]) -> String {
        let mut lines: Vec<OcrLine> = lines
            .iter()
            .map(|(text, x, middle)| OcrLine {
                text: (*text).into(),
                confidence: None,
                bounds: Some(UnitRect::new(*x, middle - 0.01, 0.1, 0.02)),
            })
            .collect();
        sort_in_reading_order(&mut lines);
        lines.into_iter().map(|line| line.text).collect()
    }

    #[test]
    fn models_are_reloaded_less_often_while_it_does_not_help() {
        let mut reload = Reload::default();
        let start = Instant::now();
        let minutes = |count: u64| start + Duration::from_secs(60 * count);
        assert!(reload.is_due(start));
        reload.finished(false, start);
        assert!(!reload.is_due(minutes(1)));
        assert!(reload.is_due(minutes(2)));
        for _ in 0..20 {
            reload.finished(false, start);
        }
        assert!(!reload.is_due(minutes(63)));
        assert!(reload.is_due(minutes(64)));
        // 有用之后也隔一分钟：两个程序抢同一份缓存时，不会一直轮流编译。
        reload.finished(true, start);
        assert!(!reload.is_due(start + Duration::from_secs(59)));
        assert!(reload.is_due(minutes(1)));
        assert_ne!(reload.unused_word(), reload.unused_word());
    }

    #[test]
    fn rows_read_from_left_to_right() {
        // 右栏的中线略高于左栏，仍是同一行。
        assert_eq!(sorted(&[("d", 0.1, 0.5), ("b", 0.6, 0.195), ("a", 0.1, 0.2), ("c", 0.05, 0.3)]), "abcd");
        assert_eq!(sorted(&[]), "");
    }

    #[test]
    fn a_dense_column_does_not_collapse_into_one_row() {
        // 相邻的两行都在容差之内，但首尾相差很多：不能连成一行。
        let lines = [("a", 0.5, 0.100), ("b", 0.1, 0.108), ("c", 0.4, 0.116), ("d", 0.0, 0.124), ("e", 0.3, 0.132)];
        assert_eq!(sorted(&lines), "badce");
    }
}
