//! 识别器与下游的假实现，供采集侧的测试共用。

use std::collections::VecDeque;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use bytes::Bytes;
use futures::future::BoxFuture;
use tokio::sync::{Notify, Semaphore};

use super::{BatchRejected, BatchSink};
use crate::capture::{CaptureBatch, OcrLine, OcrResult};
use crate::geometry::UnitRect;
use crate::platform::{RecognizeError, TextRecognizer};

/// 每次识别给出一行文字，写着是第几次；位置固定在图像的左上四分之一。
pub(crate) struct FakeRecognizer {
    calls: AtomicU64,
    /// 接下来几次识别的错误。
    failures: Mutex<VecDeque<&'static str>>,
    turns: Semaphore,
}

pub(crate) fn recognized(call: u64, bounds: UnitRect) -> OcrResult {
    let text = format!("recognition {call}");
    OcrResult { lines: vec![OcrLine { text, confidence: Some(0.9), bounds: Some(bounds) }] }
}

impl FakeRecognizer {
    pub(crate) const BOUNDS: UnitRect = UnitRect::new(0.0, 0.0, 0.5, 0.5);

    pub(crate) fn new() -> Self {
        let turns = Semaphore::new(Semaphore::MAX_PERMITS);
        Self { calls: AtomicU64::new(0), failures: Mutex::default(), turns }
    }

    /// 识别停在半途，直到 [`Self::release`]。
    pub(crate) fn held() -> Self {
        Self { turns: Semaphore::new(0), ..Self::new() }
    }

    pub(crate) fn release(&self, recognitions: usize) {
        self.turns.add_permits(recognitions);
    }

    pub(crate) fn fail_next(&self, code: &'static str) {
        self.failures.lock().unwrap().push_back(code);
    }

    /// 开始过的识别次数。
    pub(crate) fn calls(&self) -> u64 {
        self.calls.load(Ordering::SeqCst)
    }
}

impl TextRecognizer for FakeRecognizer {
    fn recognize(&self, _jpeg: Bytes) -> BoxFuture<'_, Result<OcrResult, RecognizeError>> {
        Box::pin(async move {
            let call = self.calls.fetch_add(1, Ordering::SeqCst) + 1;
            self.turns.acquire().await.unwrap().forget();
            match self.failures.lock().unwrap().pop_front() {
                Some(code) => Err(RecognizeError(code.into())),
                None => Ok(recognized(call, Self::BOUNDS)),
            }
        })
    }
}

#[derive(Default)]
pub(crate) struct RecordingSink {
    batches: Mutex<Vec<CaptureBatch>>,
    pub(crate) rejects: AtomicBool,
    pub(crate) panics: AtomicBool,
    /// 测试拿着它的时候，交来的批次停在半途。
    pub(crate) turn: tokio::sync::Mutex<()>,
    received: Notify,
}

impl RecordingSink {
    /// 取走到现在为止收到的批次。
    pub(crate) fn take(&self) -> Vec<CaptureBatch> {
        std::mem::take(&mut self.batches.lock().unwrap())
    }

    /// 等到下一个批次交来，取走它。
    pub(crate) async fn next(&self) -> CaptureBatch {
        loop {
            let received = self.received.notified();
            {
                let mut batches = self.batches.lock().unwrap();
                if !batches.is_empty() {
                    return batches.remove(0);
                }
            }
            received.await;
        }
    }
}

impl BatchSink for RecordingSink {
    fn receive(&self, batch: CaptureBatch) -> BoxFuture<'_, Result<(), BatchRejected>> {
        Box::pin(async move {
            let _turn = self.turn.lock().await;
            assert!(!self.panics.load(Ordering::SeqCst), "a fault in the sink");
            if self.rejects.load(Ordering::SeqCst) {
                return Err(BatchRejected("full".into()));
            }
            self.batches.lock().unwrap().push(batch);
            self.received.notify_one();
            Ok(())
        })
    }
}
