//! `amai.node.v1.NodeService`：这台设备的状态、记录的开关、权限、偏好，以及要系统或外壳做的事。

use std::path::Path;
use std::sync::Arc;

use amai_contract::node as pb;
use amai_contract::node::NodeService;
use connectrpc::{ConnectError, RequestContext, Response, ServiceRequest, ServiceResult, ServiceStream};
use futures::StreamExt;
use http::Uri;
use tokio::sync::watch;
use tokio_stream::wrappers::WatchStream;

use crate::control::DeviceControl;
use crate::leftovers::Leftovers;
use crate::node::connection::HubConnection;
use crate::node::recording::Recording;
use crate::node::settings::DeviceSettings;
use crate::node::shell::{Navigator, Reveal, Shell, ShellError, Updater};
use crate::node::status::{Status, permission_message};
use crate::platform::{AppCatalog, Permission};
use crate::update::RELEASES_PAGE;

const CHATGPT_USAGE_PAGE: &str = "https://chatgpt.com/#settings";

/// 一次至多查这么多个应用。
const MAX_APPS: usize = 100;
const APP_ICON_SIZE: u32 = 64;

pub struct NodeApi {
    pub status: watch::Receiver<Status>,
    pub navigator: Arc<Navigator>,
    pub recording: Arc<Recording>,
    pub settings: Arc<DeviceSettings>,
    pub leftovers: Arc<Leftovers>,
    pub apps: Arc<dyn AppCatalog>,
    pub shell: Arc<dyn Shell>,
    pub updater: Arc<dyn Updater>,
    pub connection: Arc<HubConnection>,
    pub control: Arc<DeviceControl>,
}

/// 会阻塞的事（读文件、问系统）放到阻塞线程上做。
async fn blocking<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> Result<T, ConnectError> {
    tokio::task::spawn_blocking(work).await.map_err(|_| ConnectError::internal("the work did not finish"))
}

fn shell_failed(error: ShellError) -> ConnectError {
    ConnectError::internal(error.to_string())
}

fn permission(kind: buffa::EnumValue<pb::PermissionKind>) -> Result<Permission, ConnectError> {
    match kind.as_known() {
        Some(pb::PermissionKind::ScreenRecording) => Ok(Permission::ScreenRecording),
        Some(pb::PermissionKind::Accessibility) => Ok(Permission::Accessibility),
        _ => Err(ConnectError::invalid_argument("unknown permission")),
    }
}

/// 页面给出的地址只能交给浏览器：别的写法可以启动本机的其他程序。
fn web_address(url: &str) -> Result<&str, ConnectError> {
    let address: Option<Uri> = url.parse().ok();
    let is_web = address.is_some_and(|address| {
        matches!(address.scheme_str(), Some("http" | "https")) && address.host().is_some_and(|host| !host.is_empty())
    });
    if is_web { Ok(url) } else { Err(ConnectError::invalid_argument("not a web address")) }
}

impl NodeApi {
    fn reveal(&self, folder: &Path) -> Result<(), ConnectError> {
        self.shell.reveal(Reveal::Folder(folder)).map_err(shell_failed)
    }
}

#[expect(refining_impl_trait, reason = "返回具体的消息类型，调用方只有生成的路由")]
impl NodeService for NodeApi {
    // MARK: 状态

    async fn get_status(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::GetStatusRequest>,
    ) -> ServiceResult<pb::GetStatusResponse> {
        let status = self.status.borrow().node.clone();
        Response::ok(pb::GetStatusResponse { status: Some(status).into(), ..Default::default() })
    }

    async fn watch_status(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::WatchStatusRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchStatusResponse>> {
        let changes = WatchStream::new(self.status.clone()).map(|status| status.node);
        Response::stream_ok(
            changes.map(|status| Ok(pb::WatchStatusResponse { status: Some(status).into(), ..Default::default() })),
        )
    }

    async fn watch_navigation(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::WatchNavigationRequest>,
    ) -> ServiceResult<ServiceStream<pb::WatchNavigationResponse>> {
        let window = request.window.as_known().unwrap_or_default();
        let destinations =
            self.navigator.watch(window).ok_or_else(|| ConnectError::invalid_argument("unknown window"))?;
        Response::stream_ok(destinations.map(|destination| {
            Ok(pb::WatchNavigationResponse { destination: Some(destination), ..Default::default() })
        }))
    }

    async fn open_settings(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::OpenSettingsRequest>,
    ) -> ServiceResult<pb::OpenSettingsResponse> {
        self.navigator.show_settings(request.page.as_known().unwrap_or_default());
        Response::ok(pb::OpenSettingsResponse::default())
    }

    async fn set_recording(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SetRecordingRequest>,
    ) -> ServiceResult<pb::SetRecordingResponse> {
        let recording = self.recording.set(request.recording).await?;
        Response::ok(pb::SetRecordingResponse { recording: Some(recording).into(), ..Default::default() })
    }

    async fn set_device_control(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::SetDeviceControlRequest>,
    ) -> ServiceResult<pb::SetDeviceControlResponse> {
        let (control, allowed) = (self.control.clone(), request.allowed);
        // 页面在这期间关掉了也做完：断开与存下来是一件事。
        let set = tokio::spawn(async move { control.set_allowed(allowed).await }).await;
        let set = set.map_err(|_| ConnectError::internal("the switch was not changed"))?;
        let device_control = set.map_err(|error| {
            tracing::error!(%error, "the device control switch was not saved");
            ConnectError::internal("the setting could not be saved")
        })?;
        Response::ok(pb::SetDeviceControlResponse { device_control: Some(device_control).into(), ..Default::default() })
    }

    async fn get_capture_metrics(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::GetCaptureMetricsRequest>,
    ) -> ServiceResult<pb::GetCaptureMetricsResponse> {
        let metrics = self.recording.metrics().await?;
        Response::ok(pb::GetCaptureMetricsResponse { metrics: Some(metrics).into(), ..Default::default() })
    }

    async fn retry_hub_connection(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::RetryHubConnectionRequest>,
    ) -> ServiceResult<pb::RetryHubConnectionResponse> {
        self.connection.retry();
        Response::ok(pb::RetryHubConnectionResponse::default())
    }

    // MARK: 权限

    async fn request_permission(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::RequestPermissionRequest>,
    ) -> ServiceResult<pb::RequestPermissionResponse> {
        let (recording, permission) = (self.recording.clone(), permission(request.kind)?);
        let reading = blocking(move || recording.request_permission(permission)).await?;
        let permission = Some(permission_message(&reading)).into();
        Response::ok(pb::RequestPermissionResponse { permission, ..Default::default() })
    }

    async fn open_permission_settings(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::OpenPermissionSettingsRequest>,
    ) -> ServiceResult<pb::OpenPermissionSettingsResponse> {
        let (recording, permission) = (self.recording.clone(), permission(request.kind)?);
        blocking(move || recording.open_permission_settings(permission)).await?;
        Response::ok(pb::OpenPermissionSettingsResponse::default())
    }

    // MARK: 设置

    async fn get_preferences(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::GetPreferencesRequest>,
    ) -> ServiceResult<pb::GetPreferencesResponse> {
        let settings = self.settings.clone();
        let preferences = blocking(move || settings.preferences()).await?;
        Response::ok(pb::GetPreferencesResponse { preferences: Some(preferences).into(), ..Default::default() })
    }

    async fn update_preferences(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::UpdatePreferencesRequest>,
    ) -> ServiceResult<pb::UpdatePreferencesResponse> {
        let (settings, request) = (self.settings.clone(), request.to_owned_message());
        let updated = blocking(move || settings.update(&request).map(|()| settings.preferences())).await?;
        Response::ok(pb::UpdatePreferencesResponse { preferences: Some(updated?).into(), ..Default::default() })
    }

    async fn open_login_item_settings(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::OpenLoginItemSettingsRequest>,
    ) -> ServiceResult<pb::OpenLoginItemSettingsResponse> {
        self.shell.open_login_item_settings().map_err(shell_failed)?;
        Response::ok(pb::OpenLoginItemSettingsResponse::default())
    }

    async fn get_perception_settings(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::GetPerceptionSettingsRequest>,
    ) -> ServiceResult<pb::GetPerceptionSettingsResponse> {
        let settings = self.settings.clone();
        Response::ok(blocking(move || settings.perception()).await?)
    }

    // MARK: 应用、文件夹与链接

    async fn get_app_info(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::GetAppInfoRequest>,
    ) -> ServiceResult<pb::GetAppInfoResponse> {
        let app_ids = request.to_owned_message().app_ids;
        if app_ids.len() > MAX_APPS {
            return Err(ConnectError::invalid_argument("too many apps at once"));
        }
        let catalog = self.apps.clone();
        let described = move || {
            let describe = |app_id: String| {
                let app = catalog.info(&app_id, APP_ICON_SIZE)?;
                let icon_png = app.icon.map(|icon| icon.to_vec()).unwrap_or_default();
                Some(pb::AppInfo { app_id, name: app.name, icon_png, ..Default::default() })
            };
            app_ids.into_iter().filter_map(describe).collect()
        };
        Response::ok(pb::GetAppInfoResponse { apps: blocking(described).await?, ..Default::default() })
    }

    async fn reveal_folder(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::RevealFolderRequest>,
    ) -> ServiceResult<pb::RevealFolderResponse> {
        match request.folder.as_known() {
            Some(pb::Folder::Data) => self.reveal(&self.settings.folders().data)?,
            Some(pb::Folder::Memory) => {
                // 还没有导出过时文件夹不存在：打开一个空的，好过什么都不发生。
                let folder = self.settings.folders().memory.clone();
                std::fs::create_dir_all(&folder).map_err(|error| ConnectError::internal(error.kind().to_string()))?;
                self.reveal(&folder)?;
            }
            Some(pb::Folder::Config) => {
                self.shell.reveal(Reveal::Item(self.settings.config_file())).map_err(shell_failed)?;
            }
            _ => return Err(ConnectError::invalid_argument("unknown folder")),
        }
        Response::ok(pb::RevealFolderResponse::default())
    }

    async fn open_external(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::OpenExternalRequest>,
    ) -> ServiceResult<pb::OpenExternalResponse> {
        use pb::open_external_request::Target;
        let target = request.to_owned_message().target;
        let page = match &target {
            Some(Target::Url(url)) => web_address(url)?,
            Some(Target::Page(page)) => match page.as_known() {
                Some(pb::KnownPage::Releases) => RELEASES_PAGE,
                Some(pb::KnownPage::ChatgptUsage) => CHATGPT_USAGE_PAGE,
                _ => return Err(ConnectError::invalid_argument("unknown page")),
            },
            None => return Err(ConnectError::invalid_argument("nothing to open")),
        };
        self.shell.open_url(page).map_err(shell_failed)?;
        Response::ok(pb::OpenExternalResponse::default())
    }

    // MARK: 升级、引导与重新启动

    async fn install_update(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::InstallUpdateRequest>,
    ) -> ServiceResult<pb::InstallUpdateResponse> {
        self.updater.install();
        Response::ok(pb::InstallUpdateResponse::default())
    }

    async fn dismiss_update_failure(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::DismissUpdateFailureRequest>,
    ) -> ServiceResult<pb::DismissUpdateFailureResponse> {
        self.updater.dismiss_failure();
        Response::ok(pb::DismissUpdateFailureResponse::default())
    }

    async fn finish_onboarding(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::FinishOnboardingRequest>,
    ) -> ServiceResult<pb::FinishOnboardingResponse> {
        let relaunching = self.recording.finish_onboarding().await?;
        self.settings.enable_hot_key();
        Response::ok(pb::FinishOnboardingResponse { relaunching, ..Default::default() })
    }

    async fn reopen_onboarding(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ReopenOnboardingRequest>,
    ) -> ServiceResult<pb::ReopenOnboardingResponse> {
        self.recording.reopen_onboarding();
        Response::ok(pb::ReopenOnboardingResponse::default())
    }

    async fn relaunch(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::RelaunchRequest>,
    ) -> ServiceResult<pb::RelaunchResponse> {
        self.shell.relaunch();
        Response::ok(pb::RelaunchResponse::default())
    }

    // MARK: 升级时留下的旧数据

    async fn list_leftovers(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::ListLeftoversRequest>,
    ) -> ServiceResult<pb::ListLeftoversResponse> {
        let leftovers = self.leftovers.clone();
        let items = blocking(move || leftovers.scan()).await?;
        Response::ok(pb::ListLeftoversResponse { items, ..Default::default() })
    }

    async fn remove_leftovers(
        &self,
        _: RequestContext,
        request: ServiceRequest<'_, pb::RemoveLeftoversRequest>,
    ) -> ServiceResult<pb::RemoveLeftoversResponse> {
        let (leftovers, ids) = (self.leftovers.clone(), request.to_owned_message().ids);
        let failed = blocking(move || leftovers.remove(&ids)).await?;
        Response::ok(pb::RemoveLeftoversResponse { failed, ..Default::default() })
    }

    async fn reveal_leftovers(
        &self,
        _: RequestContext,
        _: ServiceRequest<'_, pb::RevealLeftoversRequest>,
    ) -> ServiceResult<pb::RevealLeftoversResponse> {
        self.reveal(&self.settings.folders().data)?;
        Response::ok(pb::RevealLeftoversResponse::default())
    }
}
