//! 内存里的 Hub：记下每一次调用，缺省全部收下；可以排好接下来几次的答复。

use std::collections::{HashSet, VecDeque};
use std::sync::{Mutex, MutexGuard};

use amai_contract::hub::record_result::Disposition;
use amai_contract::hub::{RecordResult, SubmitRequest, SubmitResponse, stream_record::Body};
use bytes::Bytes;
use connectrpc::ErrorCode;
use futures::FutureExt;
use futures::future::BoxFuture;
use tokio::sync::oneshot;

use super::super::TimeRange;
use super::super::transport::{ImageUpload, IngestTransport, TransportError};
use crate::hub::HubError;
use crate::hub::errors::HubCallError;

type Reply<T> = Result<T, TransportError>;

#[derive(Clone, Debug, PartialEq)]
pub(super) enum Call {
    HasImage(String),
    Upload(String),
    /// 请求里各条记录的序号。
    Submit(Vec<i64>),
    ReadStream,
    Erase(TimeRange),
}

type Answer = Box<dyn FnOnce(&mut State, &SubmitRequest) -> Reply<SubmitResponse> + Send>;

#[derive(Default)]
pub(super) struct State {
    pub calls: Vec<Call>,
    pub requests: Vec<SubmitRequest>,
    /// 收下的批次与补写，按收到的次序；重复的不再记。
    pub accepted: Vec<Body>,
    /// 已经上传的图像。
    pub images: HashSet<String>,
    /// 不收的图像。
    pub refused: HashSet<String>,
    /// 接下来几次 `Submit` 的答复，用完之后全部收下。
    pub answers: VecDeque<Answer>,
    /// 除 `Submit` 之外的调用都这样失败。
    pub outage: Option<TransportError>,
    /// 规则太旧，收不下这台设备的记录。
    pub is_outdated: bool,
    /// 下一次 `Submit` 收到之后停在那里，到放行为止。
    pub hold: Option<Hold>,
}

pub(super) struct Hold {
    pub reached: oneshot::Sender<()>,
    pub release: oneshot::Receiver<()>,
}

#[derive(Default)]
pub(super) struct FakeHub(Mutex<State>);

impl FakeHub {
    pub fn state(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap()
    }

    /// 排好下一次 `Submit` 的答复。
    pub fn answer(&self, answer: impl FnOnce(&mut State, &SubmitRequest) -> Reply<SubmitResponse> + Send + 'static) {
        self.state().answers.push_back(Box::new(answer));
    }

    /// 取走记下的调用。
    pub fn take_calls(&self) -> Vec<Call> {
        std::mem::take(&mut self.state().calls)
    }

    /// 让下一次 `Submit` 停在半路。第一个等到它收到，第二个放行。
    pub fn hold_next_submit(&self) -> (oneshot::Receiver<()>, oneshot::Sender<()>) {
        let (reached, is_reached) = oneshot::channel();
        let (release, released) = oneshot::channel();
        self.state().hold = Some(Hold { reached, release: released });
        (is_reached, release)
    }

    /// 收下的批次与补写的标识，排好序。
    pub fn accepted_ids(&self) -> Vec<String> {
        let mut ids: Vec<_> = self.state().accepted.iter().filter_map(id).map(str::to_owned).collect();
        ids.sort();
        ids
    }

    fn simple<T: Send + 'static>(&self, call: Call, reply: impl FnOnce(&mut State) -> T) -> BoxFuture<'_, Reply<T>> {
        let mut state = self.state();
        state.calls.push(call);
        let reply = match state.outage.clone() {
            Some(error) => Err(error),
            None => Ok(reply(&mut state)),
        };
        std::future::ready(reply).boxed()
    }
}

fn id(body: &Body) -> Option<&str> {
    match body {
        Body::Batch(batch) => Some(&batch.batch_id),
        Body::Recognition(completion) => Some(&completion.surface_id),
        Body::Gap(_) => None,
    }
}

/// 收下全部：第一次是保存，之后是重复。
pub(super) fn accept(state: &mut State, request: &SubmitRequest) -> SubmitResponse {
    let results = request.records.iter().map(|record| {
        let body = record.body.clone().unwrap();
        let is_known = state.accepted.contains(&body);
        if !is_known {
            state.accepted.push(body);
        }
        result(record.seq, if is_known { Disposition::DISPOSITION_DUPLICATE } else { Disposition::DISPOSITION_STORED })
    });
    SubmitResponse { results: results.collect(), ..Default::default() }
}

pub(super) fn result(seq: i64, disposition: Disposition) -> RecordResult {
    RecordResult { seq, disposition: disposition.into(), ..Default::default() }
}

/// 给请求里的每一条同样的结论。
pub(super) fn all(request: &SubmitRequest, disposition: Disposition) -> SubmitResponse {
    let results = request.records.iter().map(|record| result(record.seq, disposition)).collect();
    SubmitResponse { results, ..Default::default() }
}

pub(super) fn call_error(code: ErrorCode) -> TransportError {
    HubError::Call(HubCallError { code, http_status: None, message: String::new() }).into()
}

pub(super) fn unavailable() -> TransportError {
    call_error(ErrorCode::Unavailable)
}

impl IngestTransport for FakeHub {
    fn takes_records(&self) -> bool {
        !self.state().is_outdated
    }

    fn has_image<'a>(&'a self, sha256: &'a str, _content_type: &'a str) -> BoxFuture<'a, Reply<bool>> {
        self.simple(Call::HasImage(sha256.to_owned()), |state| state.images.contains(sha256))
    }

    fn upload_image<'a>(
        &'a self,
        sha256: &'a str,
        _content_type: &'a str,
        _data: Bytes,
    ) -> BoxFuture<'a, Reply<ImageUpload>> {
        self.simple(Call::Upload(sha256.to_owned()), |state| {
            if state.refused.contains(sha256) {
                return ImageUpload::Refused("http_422".into());
            }
            state.images.insert(sha256.to_owned());
            ImageUpload::Stored
        })
    }

    fn submit(&self, request: SubmitRequest) -> BoxFuture<'_, Reply<SubmitResponse>> {
        async move {
            let hold = {
                let mut state = self.state();
                state.calls.push(Call::Submit(request.records.iter().map(|record| record.seq).collect()));
                state.requests.push(request.clone());
                state.hold.take()
            };
            if let Some(Hold { reached, release }) = hold {
                let _ = reached.send(());
                let _ = release.await;
            }
            let mut state = self.state();
            match state.answers.pop_front() {
                Some(answer) => answer(&mut state, &request),
                None => Ok(accept(&mut state, &request)),
            }
        }
        .boxed()
    }

    fn read_stream<'a>(&'a self, _stream_id: &'a str) -> BoxFuture<'a, Reply<()>> {
        self.simple(Call::ReadStream, |_| ())
    }

    fn erase(&self, range: TimeRange) -> BoxFuture<'_, Reply<()>> {
        self.simple(Call::Erase(range), |_| ())
    }
}
