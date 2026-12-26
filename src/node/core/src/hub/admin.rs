//! Hub 的管理端点（`/v1/admin/…`）：契约之外的普通 HTTP，正文是 JSON。

use bytes::Bytes;
use futures::future::BoxFuture;
use http::header::{CONTENT_TYPE, HeaderMap, HeaderValue};
use http::{Method, Response};
use serde::de::DeserializeOwned;
use serde_json::Value;

use super::client::HubClient;
use super::errors::{HubCallError, HubError, HubTransportError};

/// 执行一个管理请求。
pub trait HubAdmin: Send + Sync + 'static {
    /// 成功时是响应的正文。非 2xx 的答复是错误，错误码见 [`HubCallError::from_http`]。
    fn admin(&self, method: Method, path: String, body: Option<Value>) -> BoxFuture<'static, Result<Bytes, HubError>>;
}

impl HubAdmin for HubClient {
    fn admin(&self, method: Method, path: String, body: Option<Value>) -> BoxFuture<'static, Result<Bytes, HubError>> {
        let hub = self.clone();
        Box::pin(async move {
            let mut headers = HeaderMap::new();
            if body.is_some() {
                headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
            }
            let body = body.map(|body| Bytes::from(body.to_string())).unwrap_or_default();
            accepted(hub.http(method, &path, headers, body, None).await?)
        })
    }
}

fn accepted(response: Response<Bytes>) -> Result<Bytes, HubError> {
    if response.status().is_success() {
        Ok(response.into_body())
    } else {
        Err(HubCallError::from_http(response.status(), response.body()).into())
    }
}

/// 管理端点的正文里要用的部分。
pub(super) fn decode<T: DeserializeOwned>(body: &[u8]) -> Result<T, HubError> {
    serde_json::from_slice(body).map_err(|_| HubTransportError::Malformed("admin response").into())
}

#[cfg(test)]
pub(super) mod testing {
    use std::collections::VecDeque;
    use std::sync::Mutex;

    use super::*;

    /// 按顺序给出答复，记下收到的请求。
    pub struct ScriptedAdmin {
        replies: Mutex<VecDeque<(u16, String)>>,
        calls: Mutex<Vec<(String, Option<Value>)>>,
    }

    impl ScriptedAdmin {
        pub fn new(replies: &[(u16, &str)]) -> Self {
            let replies = replies.iter().map(|(status, body)| (*status, (*body).to_owned())).collect();
            Self { replies: Mutex::new(replies), calls: Mutex::default() }
        }

        /// 每个请求的 `<方法> <路径>` 与正文。
        pub fn calls(&self) -> Vec<(String, Option<Value>)> {
            self.calls.lock().unwrap().clone()
        }
    }

    impl HubAdmin for ScriptedAdmin {
        fn admin(
            &self,
            method: Method,
            path: String,
            body: Option<Value>,
        ) -> BoxFuture<'static, Result<Bytes, HubError>> {
            self.calls.lock().unwrap().push((format!("{method} {path}"), body));
            let (status, body) = self.replies.lock().unwrap().pop_front().expect("an unexpected request");
            let response = Response::builder().status(status).body(Bytes::from(body)).unwrap();
            Box::pin(async move { accepted(response) })
        }
    }
}
