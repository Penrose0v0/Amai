//! 到 Hub 的 HTTP/1.1 连接：复用空闲的，请求放弃时断开。
//!
//! 一条连接同一时刻只走一个请求。HTTP/1.1 里没有"取消这个请求"：调用方放弃（包括丢弃没有读完的响应体）时断开连接，
//! Hub 随之取消处理——助手的一轮回答、一次很长的查询都靠这个停下来。

use std::collections::VecDeque;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use http::{Request, Response};
use http_body::{Body, Frame, SizeHint};
use http_body_util::Full;
use hyper::body::Incoming;
use hyper::client::conn::http1::{self, SendRequest};
use hyper_util::rt::TokioIo;
use tokio::time::{Instant, Sleep};
use tokio_util::task::AbortOnDropHandle;

use super::endpoint::Dialer;
use super::errors::HubTransportError;
use super::permits::Permit;

/// 留着复用的空闲连接。
const MAX_IDLE: usize = 2;

/// 空闲这么久就不再用它。Hub 在两分钟时关闭空闲连接：提前放弃，免得请求正好撞上。
const IDLE_LIMIT: Duration = Duration::from_secs(90);

struct Connection {
    sender: SendRequest<Full<Bytes>>,
    /// 驱动连接的任务。释放即中止它、关闭套接字。
    _driver: AbortOnDropHandle<()>,
}

pub(super) struct Pool {
    dialer: Dialer,
    idle: Mutex<Vec<(Connection, Instant)>>,
}

impl Pool {
    pub(super) fn new(dialer: Dialer) -> Self {
        Self { dialer, idle: Mutex::default() }
    }

    pub(super) fn dialer(&self) -> &Dialer {
        &self.dialer
    }

    /// 关掉空闲的连接。进行中的请求不受影响。
    pub(super) fn close_idle(&self) {
        // 先取出来再释放：中止连接的任务不需要拿着锁做。
        let _closed = std::mem::take(&mut *self.idle.lock().unwrap());
    }

    fn take_idle(&self) -> Option<Connection> {
        let mut idle = self.idle.lock().unwrap();
        idle.retain(|(connection, since)| !connection.sender.is_closed() && since.elapsed() < IDLE_LIMIT);
        idle.pop().map(|(connection, _)| connection)
    }

    fn put_back(&self, connection: Connection) {
        let mut idle = self.idle.lock().unwrap();
        if idle.len() == MAX_IDLE {
            idle.remove(0);
        }
        idle.push((connection, Instant::now()));
    }

    async fn open(&self) -> Result<Connection, HubTransportError> {
        let io = self.dialer.dial().await?;
        let (sender, driver) = http1::handshake(TokioIo::new(io)).await.map_err(|_| HubTransportError::Closed)?;
        let driver = tokio::spawn(async move {
            // 连接怎样结束的由请求一侧看到，这里没有要做的。
            let _ = driver.await;
        });
        Ok(Connection { sender, _driver: AbortOnDropHandle::new(driver) })
    }

    /// 发一个请求，等到响应头。`reuse`：可以用空闲的连接。
    ///
    /// 空闲的连接可能已经不在了：Hub 按空闲时间关掉了它，或者 Hub 重新启动过。这时在新的连接上再发一次。
    /// 请求多半没有被处理过，但不能完全确定，所以不能承受做两次的请求不要复用连接。新的连接上失败就是失败，不再重试。
    pub(super) async fn send(
        self: &Arc<Self>,
        reuse: bool,
        request: impl Fn() -> Request<Full<Bytes>>,
    ) -> Result<Response<HubBody>, HubTransportError> {
        if reuse && let Some(mut connection) = self.take_idle() {
            match exchange(&mut connection, request()).await {
                Ok(response) => return Ok(self.attach(response, connection)),
                Err(HubTransportError::Closed) => self.close_idle(),
                Err(error) => return Err(error),
            }
        }
        let mut connection = self.open().await?;
        let response = exchange(&mut connection, request()).await?;
        Ok(self.attach(response, connection))
    }

    fn attach(self: &Arc<Self>, response: Response<Incoming>, connection: Connection) -> Response<HubBody> {
        response.map(|incoming| {
            let mut live =
                Live { incoming, connection: Some(connection), pool: self.clone(), permit: None, deadline: None };
            // 没有响应体（HEAD、204）：连接现在就可以给别的请求用。
            let ended = live.incoming.is_end_stream();
            if ended {
                live.finish();
            }
            HubBody { unread: VecDeque::new(), live: (!ended).then_some(live) }
        })
    }
}

async fn exchange(
    connection: &mut Connection,
    request: Request<Full<Bytes>>,
) -> Result<Response<Incoming>, HubTransportError> {
    // 上一个响应刚读完时，连接的任务可能还没有准备好接下一个。
    connection.sender.ready().await.map_err(|_| HubTransportError::Closed)?;
    connection.sender.send_request(request).await.map_err(|error| {
        if error.is_parse() { HubTransportError::Malformed("not an HTTP response") } else { HubTransportError::Closed }
    })
}

/// Hub 的响应体，逐块到达。
///
/// 读完之后连接留给下一个请求；没有读完就丢弃时断开连接，Hub 随之停止处理。并发的位置在两种情况下都让出来。
pub struct HubBody {
    /// 已经读出来、还没有交给调用方的部分。
    unread: VecDeque<Bytes>,
    live: Option<Live>,
}

struct Live {
    incoming: Incoming,
    connection: Option<Connection>,
    pool: Arc<Pool>,
    permit: Option<Permit>,
    deadline: Option<Pin<Box<Sleep>>>,
}

impl Live {
    fn finish(&mut self) {
        if let Some(connection) = self.connection.take() {
            self.pool.put_back(connection);
        }
        self.permit = None;
    }
}

impl HubBody {
    /// 已经全部在内存里的响应体。
    pub(super) fn buffered(bytes: Bytes) -> Self {
        Self { unread: [bytes].into_iter().filter(|bytes| !bytes.is_empty()).collect(), live: None }
    }

    /// 读完之前一直占着这个位置。
    pub(super) fn hold(&mut self, permit: Permit) {
        if let Some(live) = &mut self.live {
            live.permit = Some(permit);
        }
    }

    /// 到这一刻还没有读完就算超时。
    pub(super) fn set_deadline(&mut self, deadline: Instant) {
        if let Some(live) = &mut self.live {
            live.deadline = Some(Box::pin(tokio::time::sleep_until(deadline)));
        }
    }

    /// 把提前读出来的部分放回去，调用方照常从头读。
    pub(super) fn unread(&mut self, pieces: VecDeque<Bytes>) {
        debug_assert!(self.unread.is_empty());
        self.unread = pieces;
    }
}

impl Body for HubBody {
    type Data = Bytes;
    type Error = HubTransportError;

    fn poll_frame(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Result<Frame<Bytes>, HubTransportError>>> {
        let this = self.get_mut();
        if let Some(piece) = this.unread.pop_front() {
            return Poll::Ready(Some(Ok(Frame::data(piece))));
        }
        let Some(live) = &mut this.live else { return Poll::Ready(None) };
        let frame = match Pin::new(&mut live.incoming).poll_frame(cx) {
            Poll::Ready(frame) => frame,
            Poll::Pending => {
                let expired = live.deadline.as_mut().is_some_and(|deadline| deadline.as_mut().poll(cx).is_ready());
                if !expired {
                    return Poll::Pending;
                }
                this.live = None;
                return Poll::Ready(Some(Err(HubTransportError::TimedOut)));
            }
        };
        match frame {
            Some(Ok(frame)) => {
                if live.incoming.is_end_stream() {
                    live.finish();
                    this.live = None;
                }
                Poll::Ready(Some(Ok(frame)))
            }
            None => {
                live.finish();
                this.live = None;
                Poll::Ready(None)
            }
            Some(Err(_)) => {
                this.live = None;
                Poll::Ready(Some(Err(HubTransportError::Closed)))
            }
        }
    }

    fn is_end_stream(&self) -> bool {
        self.unread.is_empty() && self.live.is_none()
    }

    fn size_hint(&self) -> SizeHint {
        let unread: u64 = self.unread.iter().map(|piece| piece.len() as u64).sum();
        let mut hint = self.live.as_ref().map_or_else(|| SizeHint::with_exact(0), |live| live.incoming.size_hint());
        if let Some(upper) = hint.upper() {
            hint.set_upper(upper + unread);
        }
        hint.set_lower(hint.lower() + unread);
        hint
    }
}

impl std::fmt::Debug for HubBody {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HubBody").field("ended", &self.is_end_stream()).finish_non_exhaustive()
    }
}
