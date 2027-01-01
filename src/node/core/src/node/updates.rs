//! 把"有什么变了"的通知变成给界面的流：每次重新算出要发的，太密的合并，读得慢的人只看到最新的。

use std::time::Duration;

use futures::Stream;
use futures::future::select_all;
use tokio::sync::watch;
use tokio::time::{Instant, sleep_until};

/// 每当 `versions` 里有一个变了，就用 `next` 取一次要发的；它返回 `None` 时没有新的。两次之间至少隔 `interval`。
///
/// 只在读的人来取时才算，所以不会积压。任何一个来源没有了就结束。
pub fn updates<T: Send>(
    versions: impl IntoIterator<Item = watch::Receiver<u64>>,
    interval: Duration,
    next: impl FnMut() -> Option<T> + Send,
) -> impl Stream<Item = T> + Send {
    let versions: Vec<_> = versions.into_iter().collect();
    futures::stream::unfold((versions, next, None), move |(mut versions, mut next, last)| async move {
        if let Some(last) = last {
            sleep_until(last + interval).await;
        }
        loop {
            // 先记下看过了再取：取的时候又变了的话，下一次还会来。
            versions.iter_mut().for_each(|version| _ = version.borrow_and_update());
            if let Some(update) = next() {
                return Some((update, (versions, next, Some(Instant::now()))));
            }
            changed(&mut versions).await.ok()?;
        }
    })
}

/// 等到其中一个变了。
pub async fn changed(versions: &mut [watch::Receiver<u64>]) -> Result<(), watch::error::RecvError> {
    select_all(versions.iter_mut().map(|version| Box::pin(version.changed()))).await.0
}

/// 与上次相同的不再发。
pub fn distinct<T: Clone + PartialEq>(mut read: impl FnMut() -> T) -> impl FnMut() -> Option<T> {
    let mut last = None;
    move || {
        let current = Some(read());
        (current != last).then(|| {
            last.clone_from(&current);
            current
        })?
    }
}

#[cfg(test)]
mod tests {
    use std::pin::pin;

    use futures::{FutureExt, StreamExt};

    use super::*;

    #[tokio::test(start_paused = true)]
    async fn frequent_changes_are_merged_and_nothing_is_lost() {
        let (one, two) = (watch::Sender::new(0), watch::Sender::new(0));
        let read = {
            let (one, two) = (one.subscribe(), two.subscribe());
            move || *one.borrow() + *two.borrow()
        };
        let interval = Duration::from_millis(50);
        let mut stream = pin!(updates([one.subscribe(), two.subscribe()], interval, distinct(read)));
        assert_eq!(stream.next().await, Some(0));
        for value in 1..=100 {
            one.send_replace(value);
        }
        let asked = Instant::now();
        assert_eq!(stream.next().await, Some(100));
        assert_eq!(asked.elapsed(), interval);
        // 通知来了，内容没有变。
        one.send_replace(100);
        assert!(stream.next().now_or_never().is_none());
        // 安静了一阵之后，下一次马上就到。
        tokio::time::sleep(interval).await;
        two.send_replace(1);
        assert_eq!(stream.next().now_or_never(), Some(Some(101)));
        drop(two);
        assert_eq!(stream.next().await, None);
    }
}
