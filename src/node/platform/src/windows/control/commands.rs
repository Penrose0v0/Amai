//! 用系统自带的 Windows PowerShell 运行命令。
//!
//! 命令在自己的作业对象里启动：它与它启动的一切都在里面，结束作业就是结束整个进程树，没有漏掉的。命令正常结束时放开
//! 作业，留在后台的程序继续运行。

use std::ffi::c_void;
use std::fs::File;
use std::io::{self, Read};
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::Path;
use std::ptr::null_mut;
use std::time::{Duration, Instant};

use amai_node_core::platform::{CommandHost, OutputStream, RunningCommand};
use base64::prelude::{BASE64_STANDARD, Engine as _};
use windows::Win32::Foundation::{
    GetLastError, HANDLE, HANDLE_FLAG_INHERIT, SetHandleInformation, WAIT_OBJECT_0, WIN32_ERROR,
};
use windows::Win32::Security::{TOKEN_DUPLICATE, TOKEN_QUERY};
use windows::Win32::System::Environment::{CreateEnvironmentBlock, DestroyEnvironmentBlock};
use windows::Win32::System::JobObjects::{
    CreateJobObjectW, JOB_OBJECT_LIMIT, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, JOBOBJECT_BASIC_ACCOUNTING_INFORMATION,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectBasicAccountingInformation, JobObjectExtendedLimitInformation,
    QueryInformationJobObject, SetInformationJobObject, TerminateJobObject,
};
use windows::Win32::System::Pipes::{CreatePipe, PeekNamedPipe};
use windows::Win32::System::Threading::{
    CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT, CreateProcessW, DeleteProcThreadAttributeList,
    EXTENDED_STARTUPINFO_PRESENT, GetCurrentProcess, GetExitCodeProcess, INFINITE, InitializeProcThreadAttributeList,
    LPPROC_THREAD_ATTRIBUTE_LIST, OpenProcessToken, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, PROC_THREAD_ATTRIBUTE_JOB_LIST,
    PROCESS_INFORMATION, STARTF_USESTDHANDLES, STARTUPINFOEXW, UpdateProcThreadAttribute, WaitForSingleObject,
};
use windows::core::{HSTRING, PCWSTR, PWSTR};

use crate::windows::apps::system_folders;

/// 每台 Windows 都有的那一个（5.1）。另外安装的 PowerShell 7 不一定在，也不去找它。
const POWERSHELL: &str = r"WindowsPowerShell\v1.0\powershell.exe";

#[derive(Clone, Copy, Debug, Default)]
pub struct PowerShellCommandHost;

impl CommandHost for PowerShellCommandHost {
    fn shell(&self) -> &'static str {
        "powershell"
    }

    fn start(&self, command: &str, directory: &Path) -> io::Result<Box<dyn RunningCommand>> {
        Ok(Box::new(PowerShell::start(command, directory)?))
    }
}

/// 整个命令行。命令编码之后传：引号、换行与任何语言的文字都原样到达。
fn command_line(program: &str, command: &str) -> String {
    // 输出一律是 UTF-8（缺省是系统的代码页）；进度条会混进错误输出。
    const BEFORE: &str = "$ProgressPreference='SilentlyContinue';\
        [Console]::OutputEncoding=$OutputEncoding=New-Object Text.UTF8Encoding $false\n";
    // PowerShell 自己只区分成功与失败，这里交出最后一个程序的退出码。隔一个空行：命令最后的续行符不会接上来。
    const AFTER: &str = "\n\nif(-not $?){if($LASTEXITCODE){exit $LASTEXITCODE};exit 1}";
    let script = format!("{BEFORE}{command}{AFTER}");
    let script: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
    let script = BASE64_STANDARD.encode(script);
    // `-OutputFormat Text`：否则错误输出是 XML。不执行用户的配置脚本：它们慢，也常常要一个真的终端。
    format!(
        "\"{program}\" -NoLogo -NoProfile -NonInteractive -InputFormat None -OutputFormat Text -EncodedCommand {script}"
    )
}

struct PowerShell {
    process: OwnedHandle,
    job: Job,
    /// 关上（读完）的为 `None`。
    pipes: [Option<File>; 2],
    is_stopped: bool,
    is_finished: bool,
}

impl PowerShell {
    fn start(command: &str, directory: &Path) -> io::Result<Self> {
        /// 系统的上限（UTF-16 单元，含结尾的 0）。
        const LONGEST: usize = 32_767;
        let system = system_folders().next().ok_or(io::ErrorKind::NotFound)?;
        let program = format!(r"{system}\{POWERSHELL}");
        let mut line: Vec<u16> = command_line(&program, command).encode_utf16().chain([0]).collect();
        if line.len() > LONGEST {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let environment = Environment::of_user()?;
        let job = Job::new()?;
        let input = OwnedHandle::from(File::open("NUL")?);
        let ((stdout, stdout_end), (stderr, stderr_end)) = (pipe()?, pipe()?);
        let inherited = [&input, &stdout_end, &stderr_end].map(handle);
        for end in inherited {
            // SAFETY: 句柄有效。命令启动之后，这几个句柄就关掉。
            unsafe { SetHandleInformation(end, HANDLE_FLAG_INHERIT.0, HANDLE_FLAG_INHERIT) }?;
        }

        let jobs = [handle(&job.0)];
        let mut attributes = Attributes::new(2)?;
        // SAFETY: 两个数组活到 `CreateProcessW` 返回之后。
        unsafe {
            // 只继承这三个句柄；生来就在作业里，没有来得及溜走的时刻。
            attributes.set(PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &inherited)?;
            attributes.set(PROC_THREAD_ATTRIBUTE_JOB_LIST, &jobs)?;
        }
        let mut startup = STARTUPINFOEXW::default();
        startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
        startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        [startup.StartupInfo.hStdInput, startup.StartupInfo.hStdOutput, startup.StartupInfo.hStdError] = inherited;
        startup.lpAttributeList = attributes.list();

        let mut started = PROCESS_INFORMATION::default();
        // SAFETY: 命令行可写、以 0 结尾；其余指向的内容都活到返回之后；标志说明了启动信息是带属性的那一种、
        // 环境变量是 UTF-16。
        unsafe {
            CreateProcessW(
                &HSTRING::from(program),
                Some(PWSTR(line.as_mut_ptr())),
                None,
                None,
                true,
                CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT,
                Some(environment.0),
                &HSTRING::from(directory),
                (&raw const startup).cast(),
                &mut started,
            )?;
            drop(OwnedHandle::from_raw_handle(started.hThread.0));
        }
        // SAFETY: 刚刚得到，只归这里。
        let process = unsafe { OwnedHandle::from_raw_handle(started.hProcess.0) };
        Ok(Self { process, job, pipes: [Some(stdout), Some(stderr)], is_stopped: false, is_finished: false })
    }

    /// 等命令自己的进程这么久（毫秒）。
    fn wait(&self, milliseconds: u32) -> bool {
        // SAFETY: 句柄有效。
        unsafe { WaitForSingleObject(handle(&self.process), milliseconds) == WAIT_OBJECT_0 }
    }
}

impl RunningCommand for PowerShell {
    fn read(&mut self, wait: Duration, sink: &mut dyn FnMut(OutputStream, &[u8])) -> bool {
        const STREAMS: [OutputStream; 2] = [OutputStream::Stdout, OutputStream::Stderr];
        /// 匿名管道不能等待，只能隔一会儿看一次。
        const POLL: Duration = Duration::from_millis(10);
        let deadline = Instant::now() + wait;
        loop {
            let mut has_output = false;
            for (pipe, stream) in self.pipes.iter_mut().zip(STREAMS) {
                let Some(open) = pipe else { continue };
                match drain(open, &mut |bytes| {
                    has_output = true;
                    sink(stream, bytes);
                }) {
                    Ok(()) => {}
                    // 另一端全部关上了，或读不了了。
                    Err(_) => {
                        *pipe = None;
                        has_output = true;
                    }
                }
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if has_output || left.is_zero() {
                break;
            }
            std::thread::sleep(left.min(POLL));
        }
        self.pipes.iter().any(Option::is_some)
    }

    fn has_exited(&mut self) -> bool {
        self.wait(0)
    }

    /// 没有"请它退出"这一步：没有窗口也没有控制台的进程收不到。
    fn stop(&mut self, _force: bool) {
        self.is_stopped = true;
        self.job.terminate();
    }

    fn finish(&mut self) -> Option<i32> {
        if self.is_stopped {
            self.job.wait_until_empty();
        }
        self.wait(INFINITE);
        self.is_finished = true;
        let mut code = 0;
        // SAFETY: 句柄有效，输出指针可写。
        let read = unsafe { GetExitCodeProcess(handle(&self.process), &mut code) };
        read.ok().filter(|()| !self.is_stopped).map(|()| code.cast_signed())
    }
}

impl Drop for PowerShell {
    /// 作业缺省随句柄一起结束；命令正常走完的先放开它，留在后台的程序继续运行。
    fn drop(&mut self) {
        if self.is_finished && !self.is_stopped && self.job.limit(JOB_OBJECT_LIMIT(0)).is_err() {
            tracing::warn!(target: "device_control", "programs left in the background end with the command");
        }
    }
}

/// 读出现有的输出。
fn drain(pipe: &mut File, sink: &mut dyn FnMut(&[u8])) -> io::Result<()> {
    /// 一次最多读这么多轮：一直在输出的命令不能让计时与取消等着。
    const ROUNDS: usize = 16;
    let mut buffer = [0u8; 16 << 10];
    for _ in 0..ROUNDS {
        let mut available = 0;
        // SAFETY: 句柄有效；只问有多少，不取内容。
        unsafe { PeekNamedPipe(HANDLE(pipe.as_raw_handle()), None, 0, None, Some(&mut available), None) }?;
        if available == 0 {
            break;
        }
        // 有内容时读取不会等待。
        let count = pipe.read(&mut buffer)?;
        sink(&buffer[..count]);
    }
    Ok(())
}

/// 读的一端与写的一端。都不能继承，写的一端启动命令之前才改。
fn pipe() -> io::Result<(File, OwnedHandle)> {
    let (mut read, mut write) = (HANDLE::default(), HANDLE::default());
    // SAFETY: 两个输出指针有效；得到的句柄只归这里。
    unsafe {
        CreatePipe(&mut read, &mut write, None, 0)?;
        Ok((File::from_raw_handle(read.0), OwnedHandle::from_raw_handle(write.0)))
    }
}

fn handle(owned: &OwnedHandle) -> HANDLE {
    HANDLE(owned.as_raw_handle())
}

struct Job(OwnedHandle);

impl Job {
    /// 句柄关上时，里面的进程一起结束：Amai 崩溃了也不留下没有人管的命令。
    fn new() -> io::Result<Self> {
        // SAFETY: 得到的句柄只归这里。
        let job = unsafe { OwnedHandle::from_raw_handle(CreateJobObjectW(None, PCWSTR::null())?.0) };
        let job = Self(job);
        job.limit(JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE)?;
        Ok(job)
    }

    fn limit(&self, flags: JOB_OBJECT_LIMIT) -> io::Result<()> {
        let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        limits.BasicLimitInformation.LimitFlags = flags;
        // SAFETY: 类别与结构对应，大小照实给出。
        unsafe {
            SetInformationJobObject(
                handle(&self.0),
                JobObjectExtendedLimitInformation,
                (&raw const limits).cast(),
                size_of_val(&limits) as u32,
            )
        }?;
        Ok(())
    }

    fn terminate(&self) {
        // SAFETY: 句柄有效。
        if let Err(error) = unsafe { TerminateJobObject(handle(&self.0), 1) } {
            tracing::error!(target: "device_control", code = error.code().0, "a command could not be ended");
        }
    }

    /// 结束是异步的：要等里面真的没有进程了。
    fn wait_until_empty(&self) {
        const LIMIT: Duration = Duration::from_secs(5);
        let started = Instant::now();
        while self.active_processes() != Some(0) {
            if started.elapsed() > LIMIT {
                tracing::error!(target: "device_control", "a command did not end");
                return;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn active_processes(&self) -> Option<u32> {
        let mut counts = JOBOBJECT_BASIC_ACCOUNTING_INFORMATION::default();
        // SAFETY: 类别与结构对应，大小照实给出。
        let read = unsafe {
            QueryInformationJobObject(
                Some(handle(&self.0)),
                JobObjectBasicAccountingInformation,
                (&raw mut counts).cast(),
                size_of_val(&counts) as u32,
                None,
            )
        };
        read.is_ok().then_some(counts.ActiveProcesses)
    }
}

/// 用户登录时得到的环境变量，由系统现做一份：里面没有 Amai 自己的（密钥、调试开关、用哪个实例）。
struct Environment(*const c_void);

impl Environment {
    fn of_user() -> io::Result<Self> {
        let (mut token, mut block) = (HANDLE::default(), null_mut());
        // SAFETY: 输出指针有效；令牌只归这里，用完关上；得到的一块内存由 `Drop` 释放。
        unsafe {
            OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY | TOKEN_DUPLICATE, &mut token)?;
            let _token = OwnedHandle::from_raw_handle(token.0);
            CreateEnvironmentBlock(&mut block, Some(token), false)?;
        }
        Ok(Self(block))
    }
}

impl Drop for Environment {
    fn drop(&mut self) {
        // SAFETY: 由 `CreateEnvironmentBlock` 得到，只释放一次。
        let _ = unsafe { DestroyEnvironmentBlock(self.0) };
    }
}

/// 启动进程时的附加属性。
struct Attributes {
    /// 按指针对齐。初始化之后不能挪动，内容在堆上。
    memory: Vec<usize>,
}

impl Attributes {
    fn new(count: u32) -> io::Result<Self> {
        /// 第一次只问大小，系统总是这样回答。
        const ERROR_INSUFFICIENT_BUFFER: WIN32_ERROR = WIN32_ERROR(122);
        let mut size = 0;
        // SAFETY: 没有给缓冲区，只写回大小。
        let asked = unsafe { InitializeProcThreadAttributeList(None, count, None, &mut size) };
        // SAFETY: 没有前提。
        if asked.is_err() && unsafe { GetLastError() } != ERROR_INSUFFICIENT_BUFFER {
            return Err(io::Error::last_os_error());
        }
        let mut memory = vec![0usize; size.div_ceil(size_of::<usize>())];
        let list = LPPROC_THREAD_ATTRIBUTE_LIST(memory.as_mut_ptr().cast());
        // SAFETY: 缓冲区有系统要的大小。
        unsafe { InitializeProcThreadAttributeList(Some(list), count, None, &mut size) }?;
        Ok(Self { memory })
    }

    fn list(&mut self) -> LPPROC_THREAD_ATTRIBUTE_LIST {
        LPPROC_THREAD_ATTRIBUTE_LIST(self.memory.as_mut_ptr().cast())
    }

    /// # Safety
    ///
    /// 系统只记下地址：`handles` 要活到用这些属性启动进程之后。
    unsafe fn set(&mut self, attribute: u32, handles: &[HANDLE]) -> io::Result<()> {
        // SAFETY: 列表已经初始化；这两种属性的值都是句柄的数组。
        unsafe {
            let (value, size) = (handles.as_ptr().cast(), size_of_val(handles));
            UpdateProcThreadAttribute(self.list(), 0, attribute as usize, Some(value), size, None, None)
        }?;
        Ok(())
    }
}

impl Drop for Attributes {
    fn drop(&mut self) {
        // SAFETY: 初始化成功之后才有这个值。
        unsafe { DeleteProcThreadAttributeList(self.list()) };
    }
}

/// 用真的 PowerShell 运行合成的命令。
#[cfg(test)]
mod tests {
    use super::*;
    use crate::windows::process::executable;

    #[derive(Default)]
    struct Printed {
        stdout: Vec<u8>,
        stderr: Vec<u8>,
    }

    impl Printed {
        fn stdout(&self) -> &str {
            str::from_utf8(&self.stdout).unwrap()
        }

        fn first_number(&self) -> u32 {
            self.stdout().lines().next().unwrap().trim().parse().unwrap()
        }
    }

    fn read(running: &mut dyn RunningCommand, printed: &mut Printed) -> bool {
        running.read(Duration::from_millis(50), &mut |stream, bytes| match stream {
            OutputStream::Stdout => printed.stdout.extend(bytes),
            OutputStream::Stderr => printed.stderr.extend(bytes),
        })
    }

    fn start(command: &str) -> Box<dyn RunningCommand> {
        PowerShellCommandHost.start(command, &std::env::temp_dir()).unwrap()
    }

    fn until(mut condition: impl FnMut() -> bool) {
        let started = Instant::now();
        while !condition() {
            assert!(started.elapsed() < Duration::from_secs(60), "it never happened");
        }
    }

    fn run(command: &str) -> (Printed, Option<i32>) {
        let (mut running, mut printed) = (start(command), Printed::default());
        until(|| !read(&mut *running, &mut printed) && running.has_exited());
        (printed, running.finish())
    }

    fn is_alive(pid: u32) -> bool {
        executable(pid).is_some()
    }

    #[test]
    fn the_command_arrives_as_it_was_written() {
        let line = command_line("p.exe", "echo \"你好\" # `");
        let encoded = line.rsplit(' ').next().unwrap();
        let units: Vec<u16> = BASE64_STANDARD
            .decode(encoded)
            .unwrap()
            .as_chunks::<2>()
            .0
            .iter()
            .map(|unit| u16::from_le_bytes(*unit))
            .collect();
        let script = String::from_utf16(&units).unwrap();
        assert!(script.contains("\necho \"你好\" # `\n\nif("), "{script}");
        // Hub 允许的最长的命令（8,000 字节）放得下。
        assert!(command_line(r"C:\Windows\System32\powershell.exe", &"x".repeat(8000)).len() < 32_767);
        assert!(PowerShellCommandHost.start(&"x".repeat(20_000), Path::new(r"C:\")).is_err());
    }

    #[test]
    fn output_exit_code_directory_and_no_input() {
        let (printed, code) =
            run("'输出 👋'; [Console]::Error.WriteLine('错误'); $input | Out-Null; (Get-Location).Path; exit 3");
        let mut lines = printed.stdout().lines();
        assert_eq!((lines.next(), code), (Some("输出 👋"), Some(3)));
        let directory = std::env::temp_dir();
        assert_eq!(Path::new(lines.next().unwrap()).canonicalize().unwrap(), directory.canonicalize().unwrap());
        assert_eq!(str::from_utf8(&printed.stderr).unwrap().trim(), "错误");
        assert!(PowerShellCommandHost.start("1", Path::new(r"C:\amai-no-such-folder")).is_err());
    }

    #[test]
    fn the_exit_code_is_the_last_programs() {
        assert_eq!(run("cmd /c exit 7").1, Some(7));
        assert_eq!(run("cmd /c exit 7; 'fine'").1, Some(0));
        let (printed, code) = run("Get-Item C:\\amai-no-such-file");
        assert_eq!(code, Some(1));
        let error = String::from_utf8(printed.stderr).unwrap();
        assert!(error.contains("amai-no-such-file") && !error.contains("CLIXML"), "{error}");
        // 写错的命令整个不执行。
        let (printed, code) = run("'before'; if (");
        assert_eq!((printed.stdout(), code), ("", Some(1)));
    }

    #[test]
    fn nothing_of_this_process_is_passed_on() {
        // Cargo 给测试的变量代表 Amai 自己的。
        assert!(std::env::var_os("CARGO_MANIFEST_DIR").is_some() || std::env::var_os("AMAI_OUT").is_some());
        let (printed, _) = run("Get-ChildItem Env: | ForEach-Object Name");
        let names: Vec<&str> = printed.stdout().lines().collect();
        assert!(names.contains(&"USERPROFILE") && names.iter().any(|name| name.eq_ignore_ascii_case("path")));
        assert!(!names.iter().any(|name| *name == "CARGO_MANIFEST_DIR" || *name == "AMAI_OUT"), "{names:?}");
    }

    #[test]
    fn stopping_ends_everything_the_command_started() {
        let command = "$child = Start-Process cmd '/c ping -n 60 127.0.0.1' -WindowStyle Hidden -PassThru; \
            $child.Id; Start-Sleep 60";
        let (mut running, mut printed) = (start(command), Printed::default());
        until(|| {
            read(&mut *running, &mut printed);
            printed.stdout.contains(&b'\n')
        });
        let child = printed.first_number();
        assert!(!running.has_exited() && is_alive(child));
        running.stop(false);
        assert_eq!(running.finish(), None);
        assert!(!is_alive(child));
    }

    #[test]
    fn a_program_left_in_the_background_keeps_running() {
        let command = "(Start-Process cmd '/c ping -n 8 127.0.0.1' -WindowStyle Hidden -PassThru).Id";
        let (printed, code) = run(command);
        assert_eq!(code, Some(0));
        // 它几秒之后自己结束。
        assert!(is_alive(printed.first_number()));
    }

    #[test]
    fn a_command_nobody_waits_for_is_ended() {
        let (mut running, mut printed) = (start("$PID; Start-Sleep 60"), Printed::default());
        until(|| {
            read(&mut *running, &mut printed);
            printed.stdout.contains(&b'\n')
        });
        drop(running);
        let process = printed.first_number();
        until(|| !is_alive(process));
    }
}
