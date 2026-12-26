//! 连接同机的 Hub 的命名管道。

use std::io;
use std::os::windows::io::AsRawHandle;
use std::time::Duration;

use amai_node_core::platform::PipeConnector;
use futures::future::BoxFuture;
use tokio::net::windows::named_pipe::{ClientOptions, NamedPipeClient};
use windows::Win32::Foundation::{ERROR_PIPE_BUSY, HANDLE};
use windows::Win32::Storage::FileSystem::SECURITY_ANONYMOUS;

use super::process::{current_user, owner};

pub struct SystemPipeConnector;

impl PipeConnector for SystemPipeConnector {
    fn connect<'a>(&'a self, name: &'a str) -> BoxFuture<'a, io::Result<NamedPipeClient>> {
        Box::pin(async move {
            let pipe = open(name).await?;
            if owner(HANDLE(pipe.as_raw_handle()))? != current_user()? {
                return Err(io::Error::new(io::ErrorKind::PermissionDenied, "the pipe belongs to another user"));
            }
            Ok(pipe)
        })
    }
}

async fn open(name: &str) -> io::Result<NamedPipeClient> {
    /// Hub 接受一个连接之后马上再建一个实例，中间有很短的空当。
    const BUSY_PAUSE: Duration = Duration::from_millis(10);
    // 对方得不到我们的身份，不能冒用它。
    let mut options = ClientOptions::new();
    options.security_qos_flags(SECURITY_ANONYMOUS.0);
    loop {
        match options.open(name) {
            Err(error) if error.raw_os_error() == Some(ERROR_PIPE_BUSY.0 as i32) => {
                tokio::time::sleep(BUSY_PAUSE).await;
            }
            opened => return opened,
        }
    }
}

#[cfg(test)]
mod tests {
    use std::ffi::c_void;

    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};
    use windows::Win32::Foundation::{HLOCAL, LocalFree};
    use windows::Win32::Security::Authorization::{
        ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
    };
    use windows::Win32::Security::{PSECURITY_DESCRIPTOR, PSID, SECURITY_ATTRIBUTES};
    use windows::core::{HSTRING, PWSTR};

    use super::*;

    fn name(label: &str) -> String {
        format!(r"\\.\pipe\amai-test-{label}-{}", std::process::id())
    }

    /// 当前用户的 SID 的文字写法。
    fn user() -> String {
        let mut sid = current_user().unwrap();
        let mut text = PWSTR::null();
        // SAFETY: SID 有效；得到的文字由系统分配，读出之后释放。
        unsafe {
            ConvertSidToStringSidW(PSID(sid.as_mut_ptr().cast()), &mut text).unwrap();
            let user = text.to_string().unwrap();
            LocalFree(Some(HLOCAL(text.0.cast())));
            user
        }
    }

    /// 建一个指定了属主与访问控制的管道实例；没有权力指定这个属主时失败。
    fn server(name: &str, descriptor: &str, is_first: bool) -> io::Result<NamedPipeServer> {
        let mut parsed = PSECURITY_DESCRIPTOR::default();
        // SAFETY: 文字以 0 结尾；得到的描述符由系统分配，管道建好之后释放。
        unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                &HSTRING::from(descriptor),
                SDDL_REVISION_1,
                &mut parsed,
                None,
            )?;
            let mut attributes = SECURITY_ATTRIBUTES {
                nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: parsed.0,
                bInheritHandle: false.into(),
            };
            let server = ServerOptions::new()
                .first_pipe_instance(is_first)
                .max_instances(1)
                .create_with_security_attributes_raw(name, (&raw mut attributes).cast::<c_void>());
            LocalFree(Some(HLOCAL(parsed.0)));
            server
        }
    }

    #[tokio::test]
    async fn a_pipe_of_the_current_user_is_connected() {
        let (name, user) = (name("own"), user());
        let mut server = server(&name, &format!("O:{user}D:P(A;;GA;;;{user})"), true).unwrap();
        let mut client = SystemPipeConnector.connect(&name).await.unwrap();
        server.connect().await.unwrap();
        client.write_all(b"ping").await.unwrap();
        let mut received = [0; 4];
        server.read_exact(&mut received).await.unwrap();
        assert_eq!(&received, b"ping");
    }

    #[tokio::test]
    async fn a_pipe_of_another_owner_is_refused() {
        let name = name("other");
        // 只有以管理员身份运行时才能建属于别人的管道；否则借系统服务的管道来看。
        let server = server(&name, "O:BAD:P(A;;GA;;;WD)", true);
        let name = if server.is_ok() { name.as_str() } else { r"\\.\pipe\wkssvc" };
        let refused = SystemPipeConnector.connect(name).await.err().map(|error| error.kind());
        assert_eq!(refused, Some(io::ErrorKind::PermissionDenied));
    }

    #[tokio::test]
    async fn waits_while_every_instance_is_taken() {
        let (name, user) = (name("busy"), user());
        let server = server(&name, &format!("O:{user}D:P(A;;GA;;;{user})"), true).unwrap();
        let first = SystemPipeConnector.connect(&name).await.unwrap();
        server.connect().await.unwrap();

        let mut second = Box::pin(SystemPipeConnector.connect(&name));
        assert!(tokio::time::timeout(Duration::from_millis(100), &mut second).await.is_err());
        drop(first);
        server.disconnect().unwrap();
        let next = tokio::spawn(async move { server.connect().await.map(|()| server) });
        assert!(tokio::time::timeout(Duration::from_secs(5), second).await.unwrap().is_ok());
        next.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn a_missing_pipe_is_reported_at_once() {
        let missing = SystemPipeConnector.connect(&name("missing")).await.err().map(|error| error.kind());
        assert_eq!(missing, Some(io::ErrorKind::NotFound));
    }
}
