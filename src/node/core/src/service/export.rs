//! `amai.node.v1.ExportService`：把记忆导出成这台设备上的文件（[`crate::export`]）。
//!
//! 界面不能给出路径：文件夹由用户在系统的对话框里选，界面拿到的是一个标识，只在这次运行期间有效。

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use amai_contract::node as pb;
use amai_contract::node::ExportService;
use connectrpc::{ConnectError, RequestContext, Response, ServiceRequest, ServiceResult};
use uuid::Uuid;

use crate::clock::Clock;
use crate::export::{self, ExportError, ExportHub};
use crate::node::shell::{Reveal, Shell};

pub struct ExportApi {
    hub: Arc<dyn ExportHub>,
    shell: Arc<dyn Shell>,
    clock: Arc<dyn Clock>,
    /// 自动导出在用的文件夹。Hub 随时会改写里面的文件，不能同时当作手动导出的目标。
    automatic: PathBuf,
    chosen: Mutex<HashMap<String, PathBuf>>,
}

impl ExportApi {
    pub fn new(hub: Arc<dyn ExportHub>, shell: Arc<dyn Shell>, clock: Arc<dyn Clock>, automatic: PathBuf) -> Self {
        Self { hub, shell, clock, automatic, chosen: Mutex::default() }
    }

    fn folder(&self, id: &str) -> Result<PathBuf, ConnectError> {
        let chosen = self.chosen.lock().unwrap().get(id).cloned();
        chosen.ok_or_else(|| ConnectError::failed_precondition("no such folder was chosen"))
    }

    fn target(&self, id: &str) -> Result<PathBuf, ConnectError> {
        let folder = self.folder(id)?;
        if is_inside(&folder, &self.automatic) {
            return Err(ConnectError::failed_precondition("the folder is used by the automatic export"));
        }
        Ok(folder)
    }
}

/// `folder` 就是 `root` 或在它里面。能解析时按真实的位置比较，不会被符号链接绕过去。
fn is_inside(folder: &Path, root: &Path) -> bool {
    let real = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_owned());
    real(folder).starts_with(real(root))
}

/// Hub 给出的错误原样交给界面；其余的都发生在写文件的时候，是 `internal`。
fn failed(error: ExportError) -> ConnectError {
    match error {
        ExportError::Hub(error) => error,
        // 里面有文件夹里的文件名，不写日志。
        ExportError::UserCopy { .. } => ConnectError::internal("the existing file could not be saved first"),
        error => {
            tracing::warn!(%error, "an export failed");
            ConnectError::internal(error.to_string())
        }
    }
}

#[expect(refining_impl_trait, reason = "返回具体的消息类型，调用方只有生成的路由")]
impl ExportService for ExportApi {
    async fn choose_folder(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ChooseFolderRequest>,
    ) -> ServiceResult<pb::ChooseFolderResponse> {
        let Some(path) = self.shell.choose_folder().await else {
            return Response::ok(pb::ChooseFolderResponse::default());
        };
        let folder = pb::ExportFolder {
            id: Uuid::new_v4().to_string(),
            path: path.to_string_lossy().into_owned(),
            reserved: is_inside(&path, &self.automatic),
            ..Default::default()
        };
        self.chosen.lock().unwrap().insert(folder.id.clone(), path);
        Response::ok(pb::ChooseFolderResponse { folder: Some(folder).into(), ..Default::default() })
    }

    async fn export_markdown(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::ExportMarkdownRequest>,
    ) -> ServiceResult<pb::ExportMarkdownResponse> {
        let request = request.to_owned_message();
        let folder = self.target(&request.folder_id)?;
        let replace = request.replace.into_iter().collect();
        let report = export::export_markdown(self.hub.clone(), folder, replace, self.clock.now()).await;
        Response::ok(report.map_err(failed)?)
    }

    async fn export_json(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::ExportJsonRequest>,
    ) -> ServiceResult<pb::ExportJsonResponse> {
        let folder = self.target(request.folder_id)?;
        Response::ok(export::export_json(&*self.hub, folder).await.map_err(failed)?)
    }

    async fn reveal_export(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::RevealExportRequest>,
    ) -> ServiceResult<pb::RevealExportResponse> {
        let folder = self.folder(request.folder_id)?;
        let revealed = if request.path.is_empty() {
            self.shell.reveal(Reveal::Folder(&folder))
        } else {
            let file = export::file_in(&folder, request.path)
                .ok_or_else(|| ConnectError::invalid_argument("not a file in the folder"))?;
            self.shell.reveal(Reveal::Item(&file))
        };
        revealed.map_err(|error| ConnectError::internal(error.to_string()))?;
        Response::ok(pb::RevealExportResponse::default())
    }
}

#[cfg(test)]
mod tests {
    use amai_contract::node::{ExportServiceClient, ExportServiceExt};
    use connectrpc::client::{ClientConfig, ServiceTransport};
    use connectrpc::{ConnectRpcService, ErrorCode, Router};
    use tempfile::TempDir;

    use super::*;
    use crate::clock::SystemClock;
    use crate::export::tests::FakeHub;
    use crate::node::shell::RecordingShell;

    struct Fixture {
        client: ExportServiceClient<ServiceTransport<ConnectRpcService<Router>>>,
        shell: Arc<RecordingShell>,
        directory: TempDir,
    }

    impl Fixture {
        fn new() -> Self {
            let directory = tempfile::tempdir().unwrap();
            let shell = Arc::new(RecordingShell::default());
            let hub = FakeHub::with(&[("general.md", "synthetic"), ("daily/2026-12-26.md", "synthetic")]);
            let automatic = directory.path().join("memory");
            let api = ExportApi::new(hub, shell.clone(), Arc::new(SystemClock), automatic);
            let service = ConnectRpcService::new(Arc::new(api).register(Router::new()));
            let config = ClientConfig::new("http://node".parse().unwrap());
            Self { client: ExportServiceClient::new(ServiceTransport::new(service), config), shell, directory }
        }

        /// 用户在对话框里选了 `name`。
        async fn choose(&self, name: &str) -> pb::ExportFolder {
            let path = self.directory.path().join(name);
            std::fs::create_dir_all(&path).unwrap();
            *self.shell.folder.lock().unwrap() = Some(path);
            let reply = self.client.choose_folder(pb::ChooseFolderRequest::default()).await.unwrap();
            reply.into_owned().folder.into_option().unwrap()
        }

        async fn export(&self, folder_id: &str) -> Result<pb::ExportMarkdownResponse, ConnectError> {
            let request = pb::ExportMarkdownRequest { folder_id: folder_id.to_owned(), ..Default::default() };
            Ok(self.client.export_markdown(request).await?.into_owned())
        }

        async fn reveal(&self, folder_id: &str, path: &str) -> Result<(), ConnectError> {
            let (folder_id, path) = (folder_id.to_owned(), path.to_owned());
            let request = pb::RevealExportRequest { folder_id, path, ..Default::default() };
            self.client.reveal_export(request).await.map(drop)
        }
    }

    #[tokio::test]
    async fn exports_go_only_to_a_folder_the_user_chose() {
        let fixture = Fixture::new();
        let cancelled = fixture.client.choose_folder(pb::ChooseFolderRequest::default()).await.unwrap();
        assert!(cancelled.into_owned().folder.as_option().is_none());
        let elsewhere = fixture.directory.path().to_str().unwrap();
        assert_eq!(fixture.export(elsewhere).await.unwrap_err().code, ErrorCode::FailedPrecondition);
        assert!(fixture.reveal(elsewhere, "").await.is_err());

        let folder = fixture.choose("Export").await;
        assert!(!folder.reserved);
        assert!(folder.path.ends_with("Export"));
        assert_eq!(fixture.export(&folder.id).await.unwrap().written, 2);
        assert!(fixture.directory.path().join("Export/daily/2026-12-26.md").exists());
        // 再选一次，之前的标识仍然有效。
        fixture.choose("Other").await;
        assert_eq!(fixture.export(&folder.id).await.unwrap().unchanged, 2);
    }

    #[tokio::test]
    async fn the_folder_of_the_automatic_export_is_refused_however_it_is_reached() {
        let fixture = Fixture::new();
        std::fs::create_dir_all(fixture.directory.path().join("memory")).unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(fixture.directory.path().join("memory"), fixture.directory.path().join("link"))
            .unwrap();
        for name in if cfg!(unix) { &["memory", "memory/daily", "link"][..] } else { &["memory", "memory/daily"] } {
            let folder = fixture.choose(name).await;
            assert!(folder.reserved, "{name}");
            assert_eq!(fixture.export(&folder.id).await.unwrap_err().code, ErrorCode::FailedPrecondition, "{name}");
        }
        assert!(!fixture.choose("memory-2").await.reserved);
    }

    #[tokio::test]
    async fn only_files_inside_the_folder_are_revealed() {
        let fixture = Fixture::new();
        let folder = fixture.choose("Export").await;
        fixture.shell.take_calls();
        fixture.reveal(&folder.id, "").await.unwrap();
        fixture.reveal(&folder.id, ".conflicts/general.md").await.unwrap();
        for outside in ["../memory/general.md", "/etc/passwd"] {
            assert_eq!(fixture.reveal(&folder.id, outside).await.unwrap_err().code, ErrorCode::InvalidArgument);
        }
        let calls = fixture.shell.take_calls();
        assert!(calls.len() == 2 && calls[0].starts_with("reveal Folder(") && calls[1].starts_with("reveal Item("));
        assert!(calls[1].contains("general.md"));
    }

    #[tokio::test]
    async fn a_folder_that_cannot_be_written_is_an_internal_error() {
        let fixture = Fixture::new();
        let folder = fixture.choose("Export").await;
        std::fs::remove_dir(fixture.directory.path().join("Export")).unwrap();
        std::fs::write(fixture.directory.path().join("Export"), "a file is in the way").unwrap();
        assert_eq!(fixture.export(&folder.id).await.unwrap_err().code, ErrorCode::Internal);
    }
}
