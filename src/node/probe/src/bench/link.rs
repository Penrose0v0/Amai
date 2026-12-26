//! 与评测进程的连接：一个线程只管读，请求按编号等回答，命令交给主循环。

use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use bytes::Bytes;
use tokio::sync::{mpsc, oneshot};

use super::protocol::{Frame, FromBench, ToBench, read_frame, write_frame};

/// 评测进程不在了，或流已经错位：没有回答会来。
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("the evaluation process is gone")]
pub struct Disconnected;

/// 一条消息与它的二进制部分。
pub type Message = (FromBench, Bytes);

pub struct Link {
    output: Mutex<Box<dyn Write + Send>>,
    /// 断开之后为 `None`：不再接受新的请求，否则它会永远等下去。
    waiting: Mutex<Option<HashMap<u64, oneshot::Sender<Message>>>>,
    next_id: AtomicU64,
    receiving_nanos: AtomicU64,
    failure: OnceLock<String>,
}

/// 命令的来源。评测离开、或流出错时结束，两者由 [`Link::failure`] 区分。
pub type Commands = mpsc::Receiver<Message>;

impl Link {
    pub fn open(input: impl Read + Send + 'static, output: impl Write + Send + 'static) -> (Arc<Self>, Commands) {
        let link = Arc::new(Self {
            output: Mutex::new(Box::new(output)),
            waiting: Mutex::new(Some(HashMap::new())),
            next_id: AtomicU64::new(1),
            receiving_nanos: AtomicU64::new(0),
            failure: OnceLock::new(),
        });
        // 协议规定上一条命令结束之前不会有下一条，留一个位置就够。
        let (commands, receiver) = mpsc::channel(1);
        let reader = link.clone();
        std::thread::spawn(move || {
            if let Err(error) = reader.read_all(BufReader::new(input), &commands) {
                let _ = reader.failure.set(error);
            }
            reader.waiting.lock().unwrap().take();
        });
        (link, receiver)
    }

    fn read_all(&self, mut input: impl BufRead, commands: &mpsc::Sender<Message>) -> Result<(), String> {
        loop {
            // 等到下一帧开始才计时：空等的时间不算在接收里。
            match input.fill_buf() {
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error.to_string()),
                Ok(_) => {}
            }
            let started = Instant::now();
            let Some(Frame { header, body }) = read_frame(&mut input).map_err(|error| error.to_string())? else {
                return Ok(());
            };
            if !body.is_empty() {
                // 含评测把画面写进管道的时间，所以是上界。
                self.receiving_nanos.fetch_add(nanos(started.elapsed()), Ordering::Relaxed);
            }
            // 解析错误只说位置，不带内容。
            let message = serde_json::from_slice::<FromBench>(&header)
                .map_err(|error| format!("unreadable message at column {} ({:?})", error.column(), error.classify()))?;
            if let Some(id) = answered_id(&message) {
                let waiting = self.waiting.lock().unwrap().as_mut().and_then(|waiting| waiting.remove(&id));
                // 等它的人已经放弃（超时、被取消）时丢掉。
                if let Some(waiting) = waiting {
                    let _ = waiting.send((message, body));
                }
            } else if commands.try_send((message, body)).is_err() {
                return Err("a command arrived before the previous one finished".into());
            }
        }
    }

    /// 流是怎么断的；评测正常离开时为 `None`。命令结束之后才有意义。
    pub fn failure(&self) -> Option<&str> {
        self.failure.get().map(String::as_str)
    }

    /// 接收画面用掉的时间。
    pub fn receiving_seconds(&self) -> f64 {
        Duration::from_nanos(self.receiving_nanos.load(Ordering::Relaxed)).as_secs_f64()
    }

    pub fn send(&self, message: &ToBench, body: &[Bytes]) -> Result<(), Disconnected> {
        let header = serde_json::to_vec(message).expect("messages have no fallible fields");
        // 直接在调用的线程上写：评测一侧总有线程在读，写不了多久。
        let mut output = self.output.lock().unwrap();
        write_frame(&mut *output, &header, body).map_err(|error| {
            tracing::error!(%error, "writing to the evaluation process failed");
            Disconnected
        })
    }

    /// 发出一个请求。回答从返回的接收端来，同步与异步的代码都能等。
    pub fn request(
        &self,
        message: impl FnOnce(u64) -> ToBench,
        body: &[Bytes],
    ) -> Result<oneshot::Receiver<Message>, Disconnected> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (sender, receiver) = oneshot::channel();
        // 先登记再发：回答可能比 `send` 返回得还早。
        self.waiting.lock().unwrap().as_mut().ok_or(Disconnected)?.insert(id, sender);
        self.send(&message(id), body)?;
        Ok(receiver)
    }
}

fn answered_id(message: &FromBench) -> Option<u64> {
    match message {
        FromBench::Screen { id, .. }
        | FromBench::Window { id, .. }
        | FromBench::Accessibility { id, .. }
        | FromBench::Stored { id, .. } => Some(*id),
        FromBench::Start(_)
        | FromBench::Beat(_)
        | FromBench::Finish
        | FromBench::Seal { .. }
        | FromBench::Redact { .. }
        | FromBench::Recognize => None,
    }
}

fn nanos(duration: Duration) -> u64 {
    u64::try_from(duration.as_nanos()).unwrap_or(u64::MAX)
}

#[cfg(test)]
mod tests {
    use std::io::{PipeReader, PipeWriter, pipe};

    use super::*;

    /// 评测的一侧：写给 Node 的一端与读 Node 的一端。
    fn open() -> (Arc<Link>, Commands, PipeWriter, PipeReader) {
        let (input, to_node) = pipe().unwrap();
        let (from_node, output) = pipe().unwrap();
        let (link, commands) = Link::open(input, output);
        (link, commands, to_node, from_node)
    }

    fn say(to_node: &mut PipeWriter, header: &str, body: Bytes) {
        write_frame(to_node, header.as_bytes(), &[body]).unwrap();
    }

    fn need_window(id: u64) -> ToBench {
        ToBench::NeedWindow { id, window_id: 7, max_height: 100 }
    }

    #[test]
    fn both_sides_can_write_more_than_a_pipe_holds_at_the_same_time() {
        const SIZE: usize = 24 << 20;
        let (link, _commands, mut to_node, mut from_node) = open();
        let small = link.request(need_window, &[]).unwrap();
        let writing = link.clone();
        let large = std::thread::spawn(move || writing.request(need_window, &[vec![1; SIZE].into()]).unwrap());
        // 这一侧先把整块写完才开始读，而那一侧也正在写。
        let image = format!(r#"{{"type":"window","id":1,"image":{{"width":1,"height":1,"stride":{SIZE}}}}}"#);
        say(&mut to_node, &image, vec![2; SIZE].into());
        say(&mut to_node, r#"{"type":"window","id":2}"#, Bytes::new());
        for expected in [0, SIZE] {
            assert_eq!(read_frame(&mut from_node).unwrap().unwrap().body.len(), expected);
        }
        let (_, body) = small.blocking_recv().unwrap();
        assert!(body.len() == SIZE && body.iter().all(|byte| *byte == 2));
        assert!(large.join().unwrap().blocking_recv().is_ok());
        assert!(link.receiving_seconds() > 0.0);
    }

    #[test]
    fn whoever_is_waiting_learns_that_the_evaluation_is_gone() {
        let (link, mut commands, to_node, _from_node) = open();
        let answer = link.request(need_window, &[]).unwrap();
        drop(to_node);
        assert!(answer.blocking_recv().is_err());
        assert!(commands.blocking_recv().is_none());
        assert_eq!(link.failure(), None, "leaving between two commands is not an error");
        assert_eq!(link.request(need_window, &[]).err(), Some(Disconnected), "nothing would answer it");
    }

    #[test]
    fn a_broken_stream_ends_the_session_with_a_reason() {
        let cases = [
            (r#"{"type":"finish"}"#, r#"{"type":"finish"}"#, "a command arrived before the previous one finished"),
            (r#"{"type":"finish"}"#, r#"{"type":"finnish"}"#, "unreadable message at column"),
        ];
        for (first, second, reason) in cases {
            let (link, mut commands, mut to_node, _from_node) = open();
            say(&mut to_node, first, Bytes::new());
            say(&mut to_node, second, Bytes::new());
            // 两条都已经读到之后才开始处理第一条。
            while link.waiting.lock().unwrap().is_some() {
                std::thread::yield_now();
            }
            assert!(matches!(commands.blocking_recv(), Some((FromBench::Finish, _))));
            assert!(link.failure().unwrap().starts_with(reason));
            assert!(commands.blocking_recv().is_none());
        }
    }
}
