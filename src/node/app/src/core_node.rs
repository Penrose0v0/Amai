//! 把核心的 [`Node`](core::Node) 接到外壳上。

use std::sync::Arc;

use amai_contract::node as pb;
use amai_node_core::hub::pairing::PairingPrompt;
use amai_node_core::node as core;
use amai_node_core::service::Api;
use futures::FutureExt;
use futures::future::BoxFuture;
use tokio::sync::watch;

use crate::node::{Node, ShellStatus};

pub struct CoreNode(Arc<core::Node>);

impl CoreNode {
    pub fn new(node: core::Node) -> Self {
        Self(Arc::new(node))
    }
}

impl Node for CoreNode {
    fn start(&self) -> BoxFuture<'static, ()> {
        let node = self.0.clone();
        async move { node.start().await }.boxed()
    }

    fn stop(&self) -> BoxFuture<'static, ()> {
        let node = self.0.clone();
        async move { node.stop().await }.boxed()
    }

    fn terminate_now(&self) {
        self.0.terminate_now();
    }

    fn api(&self) -> Api {
        self.0.api()
    }

    fn status(&self) -> watch::Receiver<ShellStatus> {
        self.0.status()
    }

    fn language(&self) -> watch::Receiver<String> {
        self.0.settings().locale()
    }

    fn hot_key(&self) -> watch::Receiver<Option<pb::HotKey>> {
        self.0.settings().hot_key()
    }

    fn hot_key_registered(&self, registered: bool) {
        self.0.settings().hot_key_registered(registered);
    }

    fn pairing(&self) -> watch::Receiver<Option<PairingPrompt>> {
        self.0.pairing()
    }

    fn pairing_dismissed(&self, request_id: &str) {
        self.0.dismiss_pairing(request_id);
    }

    fn show_main(&self) {
        self.0.navigator().show_main();
    }

    fn show_settings(&self, page: pb::SettingsPage) {
        self.0.navigator().show_settings(page);
    }

    fn panel_will_open(&self) -> BoxFuture<'static, ()> {
        let assistant = self.0.assistant().clone();
        async move { assistant.will_open().await }.boxed()
    }

    fn panel_did_open(&self) {
        self.0.assistant().did_open();
    }

    fn panel_did_close(&self) {
        self.0.assistant().did_close();
    }

    fn panel_pinned(&self) -> bool {
        self.0.assistant().watch_panel().borrow().pinned
    }

    fn is_answering(&self) -> bool {
        self.0.assistant().is_answering()
    }

    fn update_changed(&self, update: pb::Update) {
        self.0.update_changed(update);
    }
}
