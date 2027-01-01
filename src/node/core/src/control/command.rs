//! 运行一条命令：计时、取消、收集输出。启动与结束进程由适配层做（[`CommandHost`]）。
//!
//! 命令以当前用户的身份运行，没有沙箱。它能运行，是因为用户看过并批准了这一条（ADR-0031）。

use std::io;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;

use crate::platform::{CommandHost, OutputStream, RunningCommand};

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Output {
    /// 没有自己退出（超时、被外力结束）时为 `None`。
    pub exit_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    pub truncated: bool,
    pub timed_out: bool,
}

#[derive(Clone, Copy)]
pub(super) struct Limits {
    /// 每个输出流开头与结尾各留这么多字节，中间的省略。
    pub kept: usize,
    /// 请进程自己退出之后还给多久，之后强行结束。
    pub grace: Duration,
    /// 命令退出之后，输出仍被它留下的后台进程占着时，再等多久。
    pub drain: Duration,
}

impl Default for Limits {
    fn default() -> Self {
        Self { kept: 32 << 10, grace: Duration::from_secs(2), drain: Duration::from_millis(500) }
    }
}

const READ_WAIT: Duration = Duration::from_millis(50);

/// `cancel` 触发时结束命令与它启动的进程，真的结束了才返回。放弃等待（丢弃这个 future）不会结束命令。
pub(super) async fn run(
    host: &Arc<dyn CommandHost>,
    command: &str,
    directory: &Path,
    timeout: Duration,
    limits: Limits,
    cancel: CancellationToken,
) -> io::Result<Output> {
    let (host, command, directory) = (host.clone(), command.to_owned(), directory.to_owned());
    let (done, output) = oneshot::channel();
    // 一条命令占一个线程：读输出、等退出、计时都在同一个循环里，没有并发的清理顺序要操心。不用公共的阻塞线程：
    // 命令可以运行十分钟。
    std::thread::Builder::new().name("amai-command".into()).spawn(move || {
        let output = host.start(&command, &directory);
        let output = output.map(|running| run_to_end(running, timeout, limits, &|| cancel.is_cancelled()));
        let _ = done.send(output);
    })?;
    output.await.unwrap_or_else(|_| Err(io::Error::other("the command thread failed")))
}

fn run_to_end(
    mut running: Box<dyn RunningCommand>,
    timeout: Duration,
    limits: Limits,
    is_cancelled: &dyn Fn() -> bool,
) -> Output {
    let (mut stdout, mut stderr) = (HeadAndTail::new(limits.kept), HeadAndTail::new(limits.kept));
    let mut read = |running: &mut dyn RunningCommand| {
        running.read(READ_WAIT, &mut |stream, bytes| match stream {
            OutputStream::Stdout => stdout.append(bytes),
            OutputStream::Stderr => stderr.append(bytes),
        })
    };
    let started = Instant::now();
    let (mut exited, mut stopped): (Option<Instant>, Option<Instant>) = (None, None);
    let mut timed_out = false;
    loop {
        let is_open = read(&mut *running);
        let now = Instant::now();
        if exited.is_none() && running.has_exited() {
            exited = Some(now);
        }
        match (stopped, exited) {
            (Some(stopped), _) if exited.is_some() || now - stopped >= limits.grace => {
                // 命令自己退出了，它启动的可能还在。
                running.stop(true);
                break;
            }
            (Some(_), _) => {}
            (None, Some(exited)) if !is_open || now - exited >= limits.drain => break,
            (None, Some(_)) => {}
            (None, None) if is_cancelled() || now - started >= timeout => {
                timed_out = !is_cancelled();
                stopped = Some(now);
                running.stop(false);
            }
            (None, None) => {}
        }
    }
    let exit_code = running.finish().filter(|_| stopped.is_none());
    read(&mut *running);
    Output {
        exit_code,
        truncated: stdout.omitted() > 0 || stderr.omitted() > 0,
        stdout: stdout.text(),
        stderr: stderr.text(),
        timed_out,
    }
}

/// 只保留开头与结尾各 `limit` 字节：很长的输出里，最有用的是开头和最后的错误。
struct HeadAndTail {
    limit: usize,
    head: Vec<u8>,
    tail: Vec<u8>,
    dropped: usize,
}

impl HeadAndTail {
    /// 省略处往回（往后）找换行的范围。
    const LINE_SEARCH: usize = 4 << 10;

    fn new(limit: usize) -> Self {
        Self { limit, head: Vec::new(), tail: Vec::new(), dropped: 0 }
    }

    fn append(&mut self, bytes: &[u8]) {
        let (head, tail) = bytes.split_at(bytes.len().min(self.limit - self.head.len()));
        self.head.extend_from_slice(head);
        self.tail.extend_from_slice(tail);
        // 攒到两倍再裁，免得每次追加都移动整段。
        if self.tail.len() > 2 * self.limit {
            self.trim();
        }
    }

    fn trim(&mut self) {
        let extra = self.tail.len().saturating_sub(self.limit);
        self.tail.drain(..extra);
        self.dropped += extra;
    }

    /// 省略了多少字节。
    fn omitted(&self) -> usize {
        self.dropped + self.tail.len().saturating_sub(self.limit)
    }

    /// 不是合法 UTF-8 的字节换成 U+FFFD。省略处尽量落在换行上：从中间切开的一行里可能留着半个凭据，替换规则认不出来。
    fn text(mut self) -> String {
        self.trim();
        let Self { head, tail, dropped, .. } = self;
        if dropped == 0 {
            return String::from_utf8_lossy(&[head, tail].concat()).into_owned();
        }
        let is_newline = |byte: &u8| *byte == b'\n';
        let searched = head.len().saturating_sub(Self::LINE_SEARCH);
        let start = head[searched..].iter().rposition(is_newline).map_or(head.len(), |index| searched + index + 1);
        let end = tail.iter().take(Self::LINE_SEARCH).position(is_newline).map_or(0, |index| index + 1);
        let omitted = dropped + head.len() - start + end;
        let (start, end) = (String::from_utf8_lossy(&head[..start]), String::from_utf8_lossy(&tail[end..]));
        format!("{start}\n[… {omitted} bytes left out …]\n{end}")
    }
}

#[cfg(test)]
mod tests {
    use std::collections::VecDeque;
    use std::sync::Mutex;

    use super::*;

    #[test]
    fn the_head_and_tail_buffer_counts_what_it_left_out() {
        let buffer = |pieces: &[&[u8]], limit| {
            let mut buffer = HeadAndTail::new(limit);
            pieces.iter().for_each(|piece| buffer.append(piece));
            (buffer.omitted(), buffer.text())
        };
        assert_eq!(buffer(&[b"abc"], 4), (0, "abc".into()));
        assert_eq!(buffer(&[b"abc", b"defgh"], 4), (0, "abcdefgh".into()));
        let mut many: Vec<&[u8]> = vec![b"abcdefgh"];
        many.extend([b"ijkl".as_slice(); 10]);
        assert_eq!(buffer(&many, 4), (40, "abcd\n[… 40 bytes left out …]\nijkl".into()));
        // 省略处落在换行上，去掉的半行也算进省略的字节数。
        assert_eq!(buffer(&[b"a\nbcd", b"xxxxxxxx", b"ef\nghi"], 5), (9, "a\n\n[… 14 bytes left out …]\nghi".into()));
        // 不是合法 UTF-8 的字节不会让整段丢掉。
        assert_eq!(buffer(&[&[0x61, 0xFF, 0x62]], 10), (0, "a\u{FFFD}b".into()));
    }

    /// 按脚本走的命令：每读一次走一步。
    #[derive(Default)]
    struct Script {
        steps: VecDeque<Step>,
        exited: bool,
        open: bool,
        code: Option<i32>,
        /// 请它退出时照做；否则只有强行结束才停。
        polite: bool,
        stops: Arc<Mutex<Vec<bool>>>,
    }

    enum Step {
        Print(&'static str),
        Exit(i32),
        Close,
    }

    impl RunningCommand for Script {
        fn read(&mut self, _: Duration, sink: &mut dyn FnMut(OutputStream, &[u8])) -> bool {
            match self.steps.pop_front() {
                Some(Step::Print(text)) => sink(OutputStream::Stdout, text.as_bytes()),
                Some(Step::Exit(code)) => (self.exited, self.code) = (true, Some(code)),
                Some(Step::Close) => self.open = false,
                None => std::thread::sleep(Duration::from_millis(1)),
            }
            self.open
        }

        fn has_exited(&mut self) -> bool {
            self.exited
        }

        fn stop(&mut self, force: bool) {
            self.stops.lock().unwrap().push(force);
            if force || self.polite {
                self.exited = true;
            }
        }

        fn finish(&mut self) -> Option<i32> {
            assert!(self.exited);
            self.code
        }
    }

    const LIMITS: Limits = Limits { kept: 100, grace: Duration::from_millis(30), drain: Duration::from_millis(30) };

    fn script(steps: impl IntoIterator<Item = Step>) -> Script {
        Script { steps: steps.into_iter().collect(), open: true, ..Default::default() }
    }

    #[test]
    fn output_written_before_the_end_is_kept_and_the_result_waits_for_it() {
        let script = script([Step::Print("a"), Step::Exit(3), Step::Print("b"), Step::Close, Step::Print("late")]);
        let stops = script.stops.clone();
        let output = run_to_end(Box::new(script), Duration::from_secs(9), LIMITS, &|| false);
        assert_eq!((output.exit_code, &*output.stdout, output.timed_out), (Some(3), "ablate", false));
        assert!(stops.lock().unwrap().is_empty());
    }

    #[test]
    fn a_program_left_in_the_background_does_not_hold_the_result() {
        let script = script([Step::Exit(0)]);
        let stops = script.stops.clone();
        let output = run_to_end(Box::new(script), Duration::from_secs(9), LIMITS, &|| false);
        assert_eq!((output.exit_code, output.timed_out), (Some(0), false));
        assert!(stops.lock().unwrap().is_empty());
    }

    #[test]
    fn what_does_not_leave_when_asked_is_ended() {
        for polite in [true, false] {
            let script = Script { polite, ..script([Step::Print("partial")]) };
            let stops = script.stops.clone();
            let output = run_to_end(Box::new(script), Duration::from_millis(10), LIMITS, &|| false);
            assert_eq!((output.exit_code, &*output.stdout, output.timed_out), (None, "partial", true));
            assert_eq!(*stops.lock().unwrap(), [false, true]);
        }
        let output = run_to_end(Box::new(script([])), Duration::from_secs(9), LIMITS, &|| true);
        assert!(!output.timed_out && output.exit_code.is_none());
    }
}
