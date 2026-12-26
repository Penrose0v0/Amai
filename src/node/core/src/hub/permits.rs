//! 同时进行的请求。
//!
//! Hub 限制每台设备同时进行的请求数，超出的立即拒绝。在这里排队，而不是发出去等着被拒；也由这里决定谁先谁后。

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use tokio::sync::oneshot;

/// Hub 的每设备上限（`src/hub/internal/transport` 的 `limiter`）。
const TOTAL: usize = 4;

/// 流会一直开着。总给单次调用留一个位置：开多少个流，读写都不会永远等下去。
const STREAMS: usize = TOTAL - 1;

/// 一屏有几十张图像，不让它们占满：用户点下去的操作随时有位置。
const IMAGES: usize = 2;

/// 请求的先后。同一档里先来先走。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Priority {
    /// 用户在等：界面的读写与流。
    Interactive,
    /// Node 自己的：上传、同步、轮询。
    Normal,
    /// 图像：晚一点显示没有关系。
    Image,
}

/// 占着一个位置，释放即让给下一个。
pub(super) struct Permit {
    state: Arc<Mutex<State>>,
    priority: Priority,
    stream: bool,
}

#[derive(Default)]
struct State {
    active: usize,
    streams: usize,
    images: usize,
    waiting: [VecDeque<Waiter>; 3],
}

struct Waiter {
    stream: bool,
    ready: oneshot::Sender<Permit>,
}

#[derive(Default)]
pub(super) struct Permits(Arc<Mutex<State>>);

impl Permits {
    /// 等到一个位置。放弃等待（丢弃这个 future）就不再占着队伍。
    pub(super) async fn acquire(&self, priority: Priority, stream: bool) -> Permit {
        let (ready, granted) = oneshot::channel();
        self.0.lock().unwrap().waiting[priority as usize].push_back(Waiter { stream, ready });
        hand_out(&self.0);
        granted.await.expect("a waiter leaves the queue only with a permit")
    }
}

impl Drop for Permit {
    fn drop(&mut self) {
        {
            let mut state = self.state.lock().unwrap();
            state.active -= 1;
            state.streams -= usize::from(self.stream);
            state.images -= usize::from(self.priority == Priority::Image);
        }
        hand_out(&self.state);
    }
}

/// 把空出来的位置按先后交出去。轮到的那个因为自己那一类的上限走不了时，不挡住后面的。
fn hand_out(shared: &Arc<Mutex<State>>) {
    // 先收集、放开锁再交：对方刚好放弃时，退回来的 `Permit` 会在这里释放，它也要拿这把锁。
    let mut granted = Vec::new();
    {
        let mut guard = shared.lock().unwrap();
        let state = &mut *guard;
        for priority in [Priority::Interactive, Priority::Normal, Priority::Image] {
            let queue = &mut state.waiting[priority as usize];
            for _ in 0..queue.len() {
                let Some(waiter) = queue.pop_front() else { break };
                if waiter.ready.is_closed() {
                    continue;
                }
                let image = priority == Priority::Image;
                let full = state.active >= TOTAL
                    || (waiter.stream && state.streams >= STREAMS)
                    || (image && state.images >= IMAGES);
                if full {
                    queue.push_back(waiter);
                    continue;
                }
                state.active += 1;
                state.streams += usize::from(waiter.stream);
                state.images += usize::from(image);
                granted.push((waiter.ready, Permit { state: shared.clone(), priority, stream: waiter.stream }));
            }
        }
    }
    for (ready, permit) in granted {
        let _ = ready.send(permit);
    }
}

#[cfg(test)]
mod tests {
    use futures::FutureExt;

    use super::*;

    /// 现在就有位置时返回它。
    fn now(permits: &Permits, priority: Priority, stream: bool) -> Option<Permit> {
        permits.acquire(priority, stream).now_or_never()
    }

    #[test]
    fn at_most_four_requests_run_and_streams_leave_one_place_for_calls() {
        let permits = Permits::default();
        let streams: Vec<_> = (0..3).map(|_| now(&permits, Priority::Interactive, true).unwrap()).collect();
        assert!(now(&permits, Priority::Interactive, true).is_none());
        let call = now(&permits, Priority::Normal, false).unwrap();
        assert!(now(&permits, Priority::Interactive, false).is_none());
        drop(call);
        assert!(now(&permits, Priority::Normal, false).is_some());
        drop(streams);
        assert!(now(&permits, Priority::Interactive, true).is_some());
    }

    #[test]
    fn images_never_take_every_place() {
        let permits = Permits::default();
        let _images: Vec<_> = (0..2).map(|_| now(&permits, Priority::Image, false).unwrap()).collect();
        assert!(now(&permits, Priority::Image, false).is_none());
        assert!(now(&permits, Priority::Interactive, false).is_some());
    }

    #[tokio::test]
    async fn the_free_place_goes_to_the_most_urgent_and_abandoned_waits_do_not_block() {
        let permits = Permits::default();
        let mut held: Vec<_> = (0..4).map(|_| now(&permits, Priority::Normal, false).unwrap()).collect();
        let mut image = Box::pin(permits.acquire(Priority::Image, false));
        let mut upload = Box::pin(permits.acquire(Priority::Normal, false));
        let mut abandoned = Box::pin(permits.acquire(Priority::Interactive, false));
        let mut click = Box::pin(permits.acquire(Priority::Interactive, false));
        for waiting in [&mut image, &mut upload, &mut abandoned, &mut click] {
            assert!(waiting.now_or_never().is_none());
        }
        drop(abandoned);
        held.pop();
        assert!((&mut upload).now_or_never().is_none() && (&mut image).now_or_never().is_none());
        drop(click.now_or_never().expect("the interactive request goes first"));
        drop(upload.now_or_never().expect("then the upload"));
        assert!(image.now_or_never().is_some());
    }

    #[test]
    fn a_place_granted_to_someone_who_left_is_given_back() {
        let permits = Permits::default();
        let mut held: Vec<_> = (0..4).map(|_| now(&permits, Priority::Normal, false).unwrap()).collect();
        let mut waiting = Box::pin(permits.acquire(Priority::Normal, false));
        assert!((&mut waiting).now_or_never().is_none());
        held.pop();
        // 位置已经交给它了，但它还没来得及取就放弃了。
        drop(waiting);
        assert!(now(&permits, Priority::Normal, false).is_some());
    }
}
