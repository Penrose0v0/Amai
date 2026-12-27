//! 用 `/bin/zsh -lc` 运行命令。

use std::ffi::{CStr, CString, OsString};
use std::io;
use std::mem::MaybeUninit;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::time::Duration;

use amai_node_core::platform::{CommandHost, OutputStream, RunningCommand};
use libc::{c_char, c_int, pid_t};

const SHELL: &CStr = c"/bin/zsh";

/// 登录 shell：命令看到的 PATH 与用户在终端里的一样。
#[derive(Clone, Copy, Debug, Default)]
pub struct ZshCommandHost;

impl CommandHost for ZshCommandHost {
    fn shell(&self) -> &'static str {
        "zsh"
    }

    fn start(&self, command: &str, directory: &Path) -> io::Result<Box<dyn RunningCommand>> {
        let environment = login_environment(|name| std::env::var_os(name));
        Ok(Box::new(Zsh::start(command, directory, &environment)?))
    }
}

/// 命令的环境变量。只给登录 shell 要的几个：Amai 自己的（密钥、调试开关、用哪个实例）不传下去。
fn login_environment(own: impl Fn(&str) -> Option<OsString>) -> Vec<CString> {
    const INHERITED: [&str; 5] = ["HOME", "USER", "LOGNAME", "TMPDIR", "SSH_AUTH_SOCK"];
    // 没有 LANG 时，命令按 ASCII 处理中文。
    let language = own("LANG").filter(|language| !language.is_empty()).unwrap_or_else(|| "en_US.UTF-8".into());
    let fixed =
        [("PATH", "/usr/bin:/bin:/usr/sbin:/sbin".into()), ("SHELL", "/bin/zsh".into()), ("TERM", "dumb".into())];
    let inherited = INHERITED.into_iter().filter_map(|name| Some((name, own(name)?)));
    let all = fixed.into_iter().chain([("LANG", language)]).chain(inherited);
    all.filter_map(|(name, value)| CString::new([name.as_bytes(), b"=", value.as_bytes()].concat()).ok()).collect()
}

struct Zsh {
    /// 也是进程组的编号。收走退出状态之前，系统不会把它给别的进程。
    pid: pid_t,
    /// 收走退出状态之后为 `false`：编号可能已经是别人的，不能再向它发信号。
    is_ours: bool,
    /// 关上（读完）的为 `None`。
    pipes: [Option<OwnedFd>; 2],
}

impl Zsh {
    fn start(command: &str, directory: &Path, environment: &[CString]) -> io::Result<Self> {
        let text = |bytes: &[u8]| CString::new(bytes).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput));
        let command = text(command.as_bytes())?;
        let directory = text(directory.as_os_str().as_bytes())?;
        let ((stdout, stdout_end), (stderr, stderr_end)) = (pipe()?, pipe()?);

        let mut actions = FileActions::new()?;
        actions.open_null(libc::STDIN_FILENO)?;
        actions.duplicate(&stdout_end, libc::STDOUT_FILENO)?;
        actions.duplicate(&stderr_end, libc::STDERR_FILENO)?;
        actions.change_directory(&directory)?;
        let attributes = Attributes::new()?;

        let arguments = [SHELL, c"-lc", &command];
        let pid = spawn(&actions, &attributes, &arguments, environment)?;
        Ok(Self { pid, is_ours: true, pipes: [Some(stdout), Some(stderr)] })
    }

    /// 信号发给整个进程组。命令自己另开了会话的（`setsid`、`nohup` 不算）不在里面。
    fn signal(&self, signal: c_int) {
        if self.is_ours {
            // SAFETY: 只是发信号；`pid` 还没有被收走，是我们启动的那个组。组里已经没有进程时返回错误，不需要处理。
            unsafe { libc::kill(-self.pid, signal) };
        }
    }

    /// 收走退出状态。等到它退出为止。
    fn reap(&mut self) -> Option<i32> {
        let mut status = 0;
        // SAFETY: `status` 可写；`pid` 是还没有收走的子进程。
        while self.is_ours && unsafe { libc::waitpid(self.pid, &raw mut status, 0) } < 0 {
            if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                self.is_ours = false;
                return None;
            }
        }
        let was_ours = std::mem::replace(&mut self.is_ours, false);
        (was_ours && libc::WIFEXITED(status)).then(|| libc::WEXITSTATUS(status))
    }
}

impl RunningCommand for Zsh {
    fn read(&mut self, wait: Duration, sink: &mut dyn FnMut(OutputStream, &[u8])) -> bool {
        const STREAMS: [OutputStream; 2] = [OutputStream::Stdout, OutputStream::Stderr];
        // 编号为负的，系统略过。
        let mut waiting = [0, 1].map(|index: usize| libc::pollfd {
            fd: self.pipes[index].as_ref().map_or(-1, AsRawFd::as_raw_fd),
            events: libc::POLLIN,
            revents: 0,
        });
        let wait = c_int::try_from(wait.as_millis()).unwrap_or(c_int::MAX);
        if self.pipes.iter().all(Option::is_none) {
            std::thread::sleep(Duration::from_millis(wait.unsigned_abs().into()));
            return false;
        }
        // SAFETY: `waiting` 在调用期间有效，个数与长度一致。被信号打断时当作没有输出，下一次再读。
        unsafe { libc::poll(waiting.as_mut_ptr(), 2, wait) };
        for ((pipe, stream), ready) in self.pipes.iter_mut().zip(STREAMS).zip(waiting) {
            if ready.revents != 0 && pipe.as_ref().is_some_and(|pipe| drain(pipe.as_raw_fd(), stream, sink)) {
                *pipe = None;
            }
        }
        self.pipes.iter().any(Option::is_some)
    }

    fn has_exited(&mut self) -> bool {
        if !self.is_ours {
            return true;
        }
        let mut info = MaybeUninit::<libc::siginfo_t>::zeroed();
        let options = libc::WEXITED | libc::WNOHANG | libc::WNOWAIT;
        // 只看、不收走：编号还归我们，才能放心地向进程组发信号。
        // SAFETY: `info` 可写，全零是合法的值。
        let answer = unsafe { libc::waitid(libc::P_PID, self.pid.unsigned_abs(), info.as_mut_ptr(), options) };
        // SAFETY: 初始为全零，调用成功时由系统填好；没有退出时 `si_pid` 仍是 0。
        answer == 0 && unsafe { info.assume_init() }.si_pid == self.pid
    }

    fn stop(&mut self, force: bool) {
        self.signal(if force { libc::SIGKILL } else { libc::SIGTERM });
    }

    fn finish(&mut self) -> Option<i32> {
        self.reap()
    }
}

impl Drop for Zsh {
    /// 没有正常走完的（读输出时 panic 了）：不留下没有人管的命令。
    fn drop(&mut self) {
        if self.is_ours {
            self.signal(libc::SIGKILL);
            self.reap();
        }
    }
}

/// 读出现有的全部输出。返回 `true` 表示另一端已经全部关上，或读不了了。
fn drain(pipe: RawFd, stream: OutputStream, sink: &mut dyn FnMut(OutputStream, &[u8])) -> bool {
    /// 一次最多读这么多轮：一直在输出的命令不能让计时与取消等着。
    const ROUNDS: usize = 16;
    let mut buffer = [0u8; 16 << 10];
    for _ in 0..ROUNDS {
        // SAFETY: `buffer` 可写，长度正确；`pipe` 由调用方拿着。
        let count = unsafe { libc::read(pipe, buffer.as_mut_ptr().cast(), buffer.len()) };
        match usize::try_from(count) {
            Ok(0) => return true,
            Ok(count) => sink(stream, &buffer[..count]),
            Err(_) => {
                let error = io::Error::last_os_error().kind();
                return !matches!(error, io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted);
            }
        }
    }
    false
}

/// 读的一端与写的一端。读的一端不阻塞；两端都不会被别的子进程继承。
fn pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut ends = [0; 2];
    // SAFETY: `ends` 放得下两个描述符。
    check_last(unsafe { libc::pipe(ends.as_mut_ptr()) })?;
    // SAFETY: 刚刚建立，只归这里。
    let [read, write] = ends.map(|end| unsafe { OwnedFd::from_raw_fd(end) });
    for end in [&read, &write] {
        // SAFETY: 描述符有效。
        check_last(unsafe { libc::fcntl(end.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) })?;
    }
    // SAFETY: 描述符有效。
    check_last(unsafe { libc::fcntl(read.as_raw_fd(), libc::F_SETFL, libc::O_NONBLOCK) })?;
    Ok((read, write))
}

fn check_last(answer: c_int) -> io::Result<()> {
    if answer < 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
}

/// `posix_spawn` 一族直接返回错误码。
fn check(code: c_int) -> io::Result<()> {
    if code == 0 { Ok(()) } else { Err(io::Error::from_raw_os_error(code)) }
}

struct FileActions(libc::posix_spawn_file_actions_t);

impl FileActions {
    fn new() -> io::Result<Self> {
        let mut actions = std::ptr::null_mut();
        // SAFETY: 由系统填好。
        check(unsafe { libc::posix_spawn_file_actions_init(&raw mut actions) })?;
        Ok(Self(actions))
    }

    fn open_null(&mut self, target: RawFd) -> io::Result<()> {
        // SAFETY: 已经初始化；路径由系统复制。
        check(unsafe {
            libc::posix_spawn_file_actions_addopen(&raw mut self.0, target, c"/dev/null".as_ptr(), libc::O_RDONLY, 0)
        })
    }

    fn duplicate(&mut self, from: &OwnedFd, target: RawFd) -> io::Result<()> {
        // SAFETY: 已经初始化；`from` 活到启动之后。
        check(unsafe { libc::posix_spawn_file_actions_adddup2(&raw mut self.0, from.as_raw_fd(), target) })
    }

    fn change_directory(&mut self, directory: &CStr) -> io::Result<()> {
        // SAFETY: 已经初始化；路径由系统复制。
        check(unsafe { libc::posix_spawn_file_actions_addchdir_np(&raw mut self.0, directory.as_ptr()) })
    }
}

impl Drop for FileActions {
    fn drop(&mut self) {
        // SAFETY: 初始化成功之后才有这个值。
        unsafe { libc::posix_spawn_file_actions_destroy(&raw mut self.0) };
    }
}

struct Attributes(libc::posix_spawnattr_t);

impl Attributes {
    /// 自成一个进程组；只继承明说的描述符；信号的处理恢复成缺省（运行时忽略了 SIGPIPE，`yes | head` 会停不下来）。
    fn new() -> io::Result<Self> {
        const FLAGS: c_int = libc::POSIX_SPAWN_SETPGROUP
            | libc::POSIX_SPAWN_CLOEXEC_DEFAULT
            | libc::POSIX_SPAWN_SETSIGDEF
            | libc::POSIX_SPAWN_SETSIGMASK;
        let mut raw = std::ptr::null_mut();
        // SAFETY: 由系统填好。
        check(unsafe { libc::posix_spawnattr_init(&raw mut raw) })?;
        let mut attributes = Self(raw);
        let (mut all, mut none) = (0, 0);
        // SAFETY: 属性已经初始化，两个信号集合都可写。
        unsafe {
            libc::sigfillset(&raw mut all);
            libc::sigemptyset(&raw mut none);
            check(libc::posix_spawnattr_setsigdefault(&raw mut attributes.0, &raw const all))?;
            check(libc::posix_spawnattr_setsigmask(&raw mut attributes.0, &raw const none))?;
            check(libc::posix_spawnattr_setpgroup(&raw mut attributes.0, 0))?;
            check(libc::posix_spawnattr_setflags(&raw mut attributes.0, FLAGS as libc::c_short))?;
        }
        Ok(attributes)
    }
}

impl Drop for Attributes {
    fn drop(&mut self) {
        // SAFETY: 初始化成功之后才有这个值。
        unsafe { libc::posix_spawnattr_destroy(&raw mut self.0) };
    }
}

fn spawn(
    actions: &FileActions,
    attributes: &Attributes,
    arguments: &[&CStr],
    environment: &[CString],
) -> io::Result<pid_t> {
    let terminated = |pointers: &mut dyn Iterator<Item = *const c_char>| {
        pointers.map(<*const c_char>::cast_mut).chain([std::ptr::null_mut()]).collect::<Vec<_>>()
    };
    let arguments = terminated(&mut arguments.iter().map(|argument| argument.as_ptr()));
    let environment = terminated(&mut environment.iter().map(|variable| variable.as_ptr()));
    let mut pid = 0;
    // SAFETY: 两个数组都以空指针结尾，指向的字符串活到调用之后，系统只读；动作与属性都已经初始化。
    check(unsafe {
        libc::posix_spawn(
            &raw mut pid,
            SHELL.as_ptr(),
            &raw const actions.0,
            &raw const attributes.0,
            arguments.as_ptr(),
            environment.as_ptr(),
        )
    })?;
    Ok(pid)
}

/// 用真的 zsh 运行合成的命令。
#[cfg(test)]
mod tests {
    use std::time::Instant;

    use super::*;

    const WAIT: Duration = Duration::from_millis(50);

    #[derive(Default)]
    struct Printed {
        stdout: Vec<u8>,
        stderr: Vec<u8>,
    }

    impl Printed {
        fn stdout(&self) -> &str {
            str::from_utf8(&self.stdout).unwrap()
        }

        fn first_number(&self) -> pid_t {
            self.stdout().lines().next().unwrap().parse().unwrap()
        }
    }

    fn read(running: &mut dyn RunningCommand, printed: &mut Printed) -> bool {
        running.read(WAIT, &mut |stream, bytes| match stream {
            OutputStream::Stdout => printed.stdout.extend(bytes),
            OutputStream::Stderr => printed.stderr.extend(bytes),
        })
    }

    fn start(command: &str) -> Box<dyn RunningCommand> {
        ZshCommandHost.start(command, Path::new("/private/tmp")).unwrap()
    }

    fn until(mut condition: impl FnMut() -> bool) {
        let started = Instant::now();
        while !condition() {
            assert!(started.elapsed() < Duration::from_secs(20), "it never happened");
        }
    }

    fn run(command: &str) -> (Printed, Option<i32>) {
        let (mut running, mut printed) = (start(command), Printed::default());
        until(|| !read(&mut *running, &mut printed) && running.has_exited());
        (printed, running.finish())
    }

    fn is_alive(pid: pid_t) -> bool {
        // SAFETY: 信号 0 只问在不在。
        unsafe { libc::kill(pid, 0) == 0 }
    }

    #[test]
    fn output_exit_code_directory_and_no_input() {
        let (printed, code) = run("echo out; echo err >&2; cat; pwd; print -r -- \"$TERM\"; exit 3");
        assert_eq!((printed.stdout(), &*printed.stderr, code), ("out\n/private/tmp\ndumb\n", &b"err\n"[..], Some(3)));
        assert!(ZshCommandHost.start("true", Path::new("/nonexistent")).is_err());
        assert_eq!(run("kill -9 $$").1, None);
        // 运行时忽略 SIGPIPE，命令不能继承：否则 `yes` 不会停。
        assert_eq!(run("yes | head -1").0.stdout(), "y\n");
    }

    #[test]
    fn nothing_of_this_process_is_passed_on() {
        let own = |name: &str| match name {
            "USER" => Some("someone".into()),
            "LANG" => Some("ja_JP.UTF-8".into()),
            "AMAI_SECRET" => panic!("not asked for"),
            _ => None,
        };
        let variables: Vec<_> =
            login_environment(own).into_iter().map(|variable| variable.into_string().unwrap()).collect();
        assert!(variables.contains(&"USER=someone".into()) && variables.contains(&"LANG=ja_JP.UTF-8".into()));
        assert_eq!(variables.len(), 5);
        assert!(!run("env").0.stdout().contains("CARGO"));

        // 没有标成"不继承"的描述符也不会漏给命令。编号取大一点：命令自己打开的都是小的。
        let (_read, write) = pipe().unwrap();
        // SAFETY: 描述符有效；复制出来的只归这里。
        let leaked = unsafe { OwnedFd::from_raw_fd(libc::fcntl(write.as_raw_fd(), libc::F_DUPFD, 200)) };
        assert!(leaked.as_raw_fd() >= 200);
        let listed = run("ls /dev/fd").0;
        let open: Vec<RawFd> = listed.stdout().lines().map(|line| line.parse().unwrap()).collect();
        assert!(open.contains(&1) && !open.contains(&leaked.as_raw_fd()), "{open:?}");
    }

    #[test]
    fn stopping_ends_everything_the_command_started() {
        // 后台的子进程不理会 SIGTERM，只有强行结束才停。
        let (mut running, mut printed) = (start("(trap '' TERM; sleep 60) & echo $!; wait"), Printed::default());
        until(|| {
            read(&mut *running, &mut printed);
            printed.stdout.contains(&b'\n')
        });
        // 等到子进程设好陷阱。
        std::thread::sleep(Duration::from_millis(300));
        let child = printed.first_number();
        assert!(!running.has_exited() && is_alive(child));
        running.stop(false);
        until(|| running.has_exited());
        assert!(is_alive(child));
        running.stop(true);
        assert_eq!(running.finish(), None);
        until(|| !is_alive(child));
        // 收走之后不再向这个编号发信号。
        running.stop(true);
        assert!(running.has_exited());
    }

    #[test]
    fn a_program_left_in_the_background_keeps_running() {
        let (mut running, mut printed) = (start("sleep 30 & echo $!"), Printed::default());
        until(|| {
            read(&mut *running, &mut printed);
            running.has_exited()
        });
        read(&mut *running, &mut printed);
        assert_eq!(running.finish(), Some(0));
        drop(running);
        let child = printed.first_number();
        assert!(is_alive(child));
        // SAFETY: 这是上面的命令启动的。
        unsafe { libc::kill(child, libc::SIGKILL) };
    }

    #[test]
    fn a_command_nobody_waits_for_is_ended() {
        let (mut running, mut printed) = (start("echo $$; sleep 60"), Printed::default());
        until(|| {
            read(&mut *running, &mut printed);
            printed.stdout.contains(&b'\n')
        });
        drop(running);
        assert!(!is_alive(printed.first_number()));
    }
}
