//! 助手能看到什么，以 Hub 上的授权为准：几台设备上的应用管理的是同一份。
//!
//! 从来没有设定过时（新安装、刚接管），由 Hub 所在的这台设备给出配置里的初始值。连接的是别的设备上的 Hub 时不做这一步。

use amai_contract::hub;

use super::Step;
use crate::config::AssistantAccess;
use crate::hub::client::HubClient;
use crate::hub::errors::HubError;

pub const STEP: &str = "assistant-grants";

pub fn step(client: HubClient, initial: &AssistantAccess) -> Step {
    let request = initial_grants(initial);
    Step::new(STEP, move || {
        let (client, request) = (client.clone(), request.clone());
        async move {
            let privacy = client.service(hub::PrivacyServiceClient::new);
            privacy.sync_assistant_grants(request).await.map_err(HubError::from)?;
            Ok(())
        }
    })
}

/// 用户修改过授权（包括全部撤销）之后，Hub 不再接受初始值。
fn initial_grants(initial: &AssistantAccess) -> hub::SyncAssistantGrantsRequest {
    let ceilings = initial.ceilings().map(|(scope, level)| hub::AssistantGrantCeiling {
        scope: scope.to_owned(),
        max_level: level.into(),
        ..Default::default()
    });
    hub::SyncAssistantGrantsRequest { ceilings: ceilings.collect(), only_if_unset: true, ..Default::default() }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_initial_access_only_applies_where_none_was_set() {
        let request = initial_grants(&AssistantAccess::default());
        assert!(request.only_if_unset);
        let ceilings: Vec<_> = request.ceilings.iter().map(|c| (c.scope.as_str(), c.max_level.as_known())).collect();
        let personal = Some(hub::PrivacyLevel::L1);
        assert_eq!(
            ceilings,
            [
                ("activity", personal),
                ("memory:general", personal),
                ("memory:goals", personal),
                ("memory:work", personal),
                ("observation", personal),
            ]
        );
    }
}
