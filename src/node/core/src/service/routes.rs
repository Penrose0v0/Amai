//! 界面能调用哪些方法，各由谁处理（docs/node-architecture.md §4.2）。
//!
//! 契约里的每个方法都要在这里归类，漏了的在运行时一律拒绝，测试也会失败。

/// 属于 Hub、但要由本机先做一部分（或代为处理）的方法。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Intercept {
    /// 先删这台设备上的原始缓冲与发件箱，再在 Hub 上删除。
    EraseRange,
    /// 授权给外部 MCP 客户端时，令牌文件写在这台设备上。
    SetGrant,
    /// 取消授权时一并吊销令牌、删掉文件。
    RemoveGrant,
    /// 每个窗口都订阅变更：到 Hub 只保持一条流，由 Node 分发，不占满请求数上限。
    WatchChanges,
}

/// 一次调用怎么处理。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Route {
    /// `amai.node.v1`：本机实现。
    Local,
    /// 加上令牌后原样转发，请求与响应都不解码。
    Forward,
    Intercept(Intercept),
    /// 界面不能调用。
    Denied,
}

/// `path` 是 Connect 的路径（`/<包>.<服务>/<方法>`）。认不出的一律拒绝。
pub fn route(path: &str) -> Route {
    let Some((service, method)) = path.strip_prefix('/').and_then(|rest| rest.split_once('/')) else {
        return Route::Denied;
    };
    classify(service, method).unwrap_or(Route::Denied)
}

/// `None`：没有归类的方法。
fn classify(service: &str, method: &str) -> Option<Route> {
    use Route::{Denied, Forward, Local};
    if let Some(name) = service.strip_prefix("amai.node.v1.") {
        return matches!(name, "NodeService" | "AgentService" | "AssistantService" | "DeviceService" | "ExportService")
            .then_some(Local);
    }
    let route = match (service.strip_prefix("amai.v1.")?, method) {
        (
            "ActivityService",
            "ListDayActivities" | "GetActivity" | "SearchActivities" | "SaveActivity" | "DeleteActivity"
            | "SetActivityPrivacy" | "SetActivityTopics",
        ) => Forward,

        (
            "AssistantService",
            "ListAssistantSessions" | "GetAssistantTranscript" | "DeleteAssistantSession" | "DeleteAssistantMessage",
        ) => Forward,
        // 已停用：助手由 Amai Agent 执行（ADR-0030）。
        ("AssistantService", "PrepareTurn" | "Ask") => Denied,

        ("DeviceControlService", "GetDeviceControl" | "SetDeviceGrant") => Forward,
        // 设备的一侧由 Node 自己做；等待批准的操作与 Agent 的合在一起，界面用 amai.node.v1.AssistantService。
        ("DeviceControlService", "Attach" | "Complete" | "WatchApprovals" | "DecideApproval") => Denied,

        ("EvidenceService", "ListEvidence" | "DescribeEvidence") => Forward,

        // 导出由 Node 落盘：界面用 amai.node.v1.ExportService。
        ("ExportService", "ExportMarkdown" | "ConfirmMarkdownExport" | "ExportJSON") => Denied,

        ("IngestService", "Submit" | "GetStreamState" | "EraseDeviceRange") => Denied,

        (
            "MemoryService",
            "SearchMemories"
            | "GetMemory"
            | "CreateMemory"
            | "UpdateMemory"
            | "ConfirmMemory"
            | "RetireMemory"
            | "DeleteMemory"
            | "SetMemoryPrivacy"
            | "ListMemoryRevisions"
            | "ListMergedMemories",
        ) => Forward,

        (
            "ModelAccountService",
            "GetChatGPTAccount"
            | "SignInChatGPT"
            | "SignOutChatGPT"
            | "ListChatGPTModels"
            | "MarkChatGPTWelcomed"
            | "DetectClaudeCode"
            | "TestModelConnection"
            | "DescribeMemoryEngine",
        ) => Forward,

        ("NoteService", "ListNotes" | "CreateNote" | "UpdateNote" | "DeleteNote" | "SetNotePrivacy") => Forward,

        ("ObservationService", "EraseRange") => Route::Intercept(Intercept::EraseRange),
        (
            "ObservationService",
            "SearchObservations"
            | "GetObservation"
            | "ListFrames"
            | "GetLatestObservationTime"
            | "SetBlockPrivacy"
            | "SetContextPrivacy"
            | "SetObservationPrivacy"
            | "PreviewErase",
        ) => Forward,

        (
            "PairingService",
            "ListPairingRequests" | "ApprovePairingRequest" | "DenyPairingRequest" | "ListDevices" | "RevokeDevice",
        ) => Forward,
        // 作为新设备加入由 Node 做（密钥不进页面）：amai.node.v1.DeviceService。
        ("PairingService", "RequestPairing" | "GetPairingRequest" | "CompletePairing") => Denied,

        (
            "PeopleService",
            "ListPeopleOverview"
            | "GetPerson"
            | "ListPersonMemories"
            | "ListLinkedPeople"
            | "ListPersonLinks"
            | "ListPersonSources"
            | "ListPersonRevisions"
            | "SearchPeople"
            | "ListPersonMerges"
            | "ListMergedProfiles"
            | "CreatePerson"
            | "UpdatePerson"
            | "DeletePerson"
            | "SetPersonPrivacy"
            | "LinkPersonMemory"
            | "UnlinkPersonMemory"
            | "MergePeople"
            | "UndoPersonMerge"
            | "RejectPersonMerge"
            | "IdentifyPeople",
        ) => Forward,

        ("PrivacyService", "SetGrant") => Route::Intercept(Intercept::SetGrant),
        ("PrivacyService", "RemoveGrant") => Route::Intercept(Intercept::RemoveGrant),
        (
            "PrivacyService",
            "ListGrants" | "GetStatistics" | "GetRetention" | "SetRetention" | "SyncAssistantGrants",
        ) => Forward,

        // 握手、登录与运行提示只由 Node 自己做。
        ("SessionService", "Hello" | "Pair" | "CreateChallenge" | "Login" | "ReportRuntimeHints") => Denied,

        ("SettingsService", "GetSettings" | "UpdateSettings" | "ListSecrets" | "SetSecret" | "DeleteSecret") => Forward,

        ("StatusService", "WatchChanges") => Route::Intercept(Intercept::WatchChanges),
        ("StatusService", "GetStatus" | "ListChanges") => Forward,

        _ => return None,
    };
    Some(route)
}

#[cfg(test)]
mod tests {
    use super::*;
    use buffa::Message;
    use buffa_descriptor::generated::descriptor::FileDescriptorSet;

    /// 契约里的全部方法：`(服务全名, 方法, 是否服务端流)`。
    fn contract() -> Vec<(String, String, bool)> {
        let set = FileDescriptorSet::decode_from_slice(include_bytes!("../../../contract/contract.binpb")).unwrap();
        let mut methods = Vec::new();
        for file in &set.file {
            let package = file.package.clone().unwrap_or_default();
            for service in &file.service {
                for method in &service.method {
                    methods.push((
                        format!("{package}.{}", service.name.as_deref().unwrap_or_default()),
                        method.name.clone().unwrap_or_default(),
                        method.server_streaming.unwrap_or_default(),
                    ));
                }
            }
        }
        methods
    }

    #[test]
    fn every_method_in_the_contract_is_classified() {
        let methods = contract();
        assert!(methods.len() > 90, "found only {} methods", methods.len());
        let missing: Vec<_> =
            methods.iter().filter(|(service, method, _)| classify(service, method).is_none()).collect();
        assert!(missing.is_empty(), "classify these in routes.rs: {missing:?}");
    }

    #[test]
    fn unknown_paths_are_denied() {
        for path in [
            "",
            "/",
            "amai.v1.MemoryService/GetMemory",
            "/amai.v1.MemoryService",
            "/amai.v1.MemoryService/",
            "/amai.v1.MemoryService/getmemory",
            "/amai.v1.MemoryService/GetMemory/",
            "/amai.v1.TestControlService/PlaceMemory",
            "/amai.node.v1.Other/GetStatus",
            "/amai.node.v1.NodeService2/GetStatus",
            "/v1/admin/secrets/import",
            "/v1/blobs/00",
        ] {
            assert_eq!(route(path), Route::Denied, "{path}");
        }
    }

    /// 界面拿不到能绕过本机检查的方法。
    #[test]
    fn methods_that_bypass_the_device_are_denied() {
        for method in [
            "AssistantService/Ask",
            "AssistantService/PrepareTurn",
            "IngestService/Submit",
            "IngestService/EraseDeviceRange",
            "SessionService/Login",
            "SessionService/CreateChallenge",
            "PairingService/CompletePairing",
            "ExportService/ExportMarkdown",
            "DeviceControlService/Attach",
            "DeviceControlService/Complete",
            "DeviceControlService/DecideApproval",
        ] {
            assert_eq!(route(&format!("/amai.v1.{method}")), Route::Denied, "{method}");
        }
        assert_eq!(route("/amai.v1.ObservationService/EraseRange"), Route::Intercept(Intercept::EraseRange));
        assert_eq!(route("/amai.v1.PrivacyService/SetGrant"), Route::Intercept(Intercept::SetGrant));
        assert_eq!(route("/amai.v1.PrivacyService/RemoveGrant"), Route::Intercept(Intercept::RemoveGrant));
    }
}
