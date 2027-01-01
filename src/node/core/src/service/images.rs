//! 感知数据的画面：界面用图像地址懒加载，不经过 Connect 的调用。
//!
//! 地址是 `/<感知数据标识>?max_height=<像素>`：应用内挂在自定义协议上，开发时挂在回环服务的 `/images` 下。
//! 图像在 Hub 里已经永久脱敏；这里只核对参数，再以较低的优先级转发，不挤占界面的读写。
//!
//! 助手的图片走同一条路，由 Agent 给出：`/agent/<会话>?file=<标识>` 是用户发送的，`/agent/<会话>?path=<路径>`
//! 是回答里写着的（能取哪些由 Agent 决定）。

use bytes::Bytes;
use connectrpc::ConnectError;
use http::{HeaderName, HeaderValue, Method, Request, Response, StatusCode, header};

use percent_encoding::percent_decode_str;

use super::{Api, Body, full_body};
use crate::agent::AgentError;
use crate::hub::Priority;

/// 界面用到的最大高度（检查器里看原图）之上留了余量。
const MAX_HEIGHT: u32 = 4320;
const DEFAULT_HEIGHT: u32 = 1080;

/// Hub 说明为什么没有画面（过期、没有保存、脱敏没完成）的头，界面据此给出不同的提示。
const UNAVAILABLE: HeaderName = HeaderName::from_static("x-amai-image-unavailable");

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImageRequest {
    pub observation_id: String,
    pub max_height: u32,
}

impl ImageRequest {
    /// `target` 是路径加查询。标识只允许字母、数字、连字符、下划线与冒号，拼不出别的路径。
    pub fn parse(target: &str) -> Option<Self> {
        let (path, query) = target.split_once('?').unwrap_or((target, ""));
        let id = path.strip_prefix('/')?;
        let is_id = |c: char| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | ':');
        if id.is_empty() || id.len() > 128 || !id.chars().all(is_id) {
            return None;
        }
        let mut max_height = DEFAULT_HEIGHT;
        for (name, value) in query.split('&').filter(|pair| !pair.is_empty()).filter_map(|pair| pair.split_once('=')) {
            if name == "max_height" {
                max_height = value.parse().ok().filter(|height| (1..=MAX_HEIGHT).contains(height))?;
            }
        }
        Some(Self { observation_id: id.to_owned(), max_height })
    }
}

/// 助手的一张图片。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentPicture {
    Sent { session: String, file: String },
    Shown { session: String, path: String },
}

impl AgentPicture {
    /// `target` 是 `/agent/` 之后的部分。标识是否合规由 Agent 的客户端检查。
    fn parse(target: &str) -> Option<Self> {
        let (session, query) = target.split_once('?')?;
        let session = session.to_owned();
        query.split('&').filter_map(|pair| pair.split_once('=')).find_map(|(name, value)| match name {
            "file" => Some(Self::Sent { session: session.clone(), file: value.to_owned() }),
            "path" => Some(Self::Shown {
                session: session.clone(),
                path: percent_decode_str(value).decode_utf8().ok()?.into(),
            }),
            _ => None,
        })
    }
}

/// 网页视图能直接显示的图像格式。WebView2 不认 HEIC：那里要 Hub 转成 JPEG。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageFormats {
    Any,
    JpegOnly,
}

impl Api {
    /// 取一张画面。没有画面、标识不对时是 404，不区分原因。
    pub async fn image(&self, target: &str, formats: ImageFormats) -> Response<Body> {
        if let Some(target) = target.strip_prefix("/agent/") {
            return self.agent_picture(target).await;
        }
        let Some(image) = ImageRequest::parse(target) else {
            return empty(StatusCode::NOT_FOUND);
        };
        let mut request = Request::new(Bytes::new());
        *request.method_mut() = Method::GET;
        *request.uri_mut() = format!("/v1/observations/{}/image?max_height={}", image.observation_id, image.max_height)
            .parse()
            .expect("a checked id and a number form a valid path");
        if formats == ImageFormats::JpegOnly {
            request.headers_mut().insert(header::ACCEPT, HeaderValue::from_static("image/jpeg"));
        }
        match self.hub.forward(request, Priority::Image).await {
            Ok(response) => image_response(response),
            Err(error) => empty(status_for(&error)),
        }
    }

    async fn agent_picture(&self, target: &str) -> Response<Body> {
        let client = self.agent.as_ref().and_then(|agent| agent.client());
        let (Some(client), Some(picture)) = (client, AgentPicture::parse(target)) else {
            return empty(StatusCode::NOT_FOUND);
        };
        let fetched = match &picture {
            AgentPicture::Sent { session, file } => client.file(session, file).await,
            AgentPicture::Shown { session, path } => client.picture(session, path).await,
        };
        match fetched {
            Ok(response) => image_response(response.map(full_body)),
            Err(AgentError::Refused(_)) => empty(StatusCode::NOT_FOUND),
            Err(_) => empty(StatusCode::BAD_GATEWAY),
        }
    }
}

fn image_response(response: Response<Body>) -> Response<Body> {
    let (parts, body) = response.into_parts();
    if parts.status != StatusCode::OK {
        let mut reply = empty(parts.status);
        if let Some(reason) = parts.headers.get(UNAVAILABLE) {
            reply.headers_mut().insert(UNAVAILABLE, reason.clone());
        }
        return reply;
    }
    let mut reply = Response::new(body);
    let headers = reply.headers_mut();
    // 只认图像：别的内容不交给网页解释。
    let content_type = parts.headers.get(header::CONTENT_TYPE).filter(|value| value.as_bytes().starts_with(b"image/"));
    headers.insert(
        header::CONTENT_TYPE,
        content_type.cloned().unwrap_or(HeaderValue::from_static("application/octet-stream")),
    );
    headers.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    // 画面不会改，但用户可以删除它：不留在网页视图的磁盘缓存里。
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    reply
}

fn status_for(error: &ConnectError) -> StatusCode {
    error.http_status()
}

fn empty(status: StatusCode) -> Response<Body> {
    let mut response = Response::new(full_body(Bytes::new()));
    *response.status_mut() = status;
    response.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_missing_picture_keeps_the_reason_and_nothing_else() {
        let mut answer = Response::new(full_body(Bytes::from_static(b"not found")));
        *answer.status_mut() = StatusCode::GONE;
        answer.headers_mut().insert(UNAVAILABLE, HeaderValue::from_static("expired"));
        answer.headers_mut().insert("x-amai-internal", HeaderValue::from_static("detail"));
        let reply = image_response(answer);
        assert_eq!(reply.status(), StatusCode::GONE);
        assert_eq!(reply.headers()[UNAVAILABLE], "expired");
        assert!(!reply.headers().contains_key("x-amai-internal"));
        assert!(!reply.headers().contains_key(header::CONTENT_TYPE));
    }

    #[test]
    fn pictures_of_the_assistant_are_sent_files_or_paths() {
        let sent = AgentPicture::Sent { session: "s-1".into(), file: "f".into() };
        assert_eq!(AgentPicture::parse("s-1?file=f&token=t"), Some(sent));
        let shown = AgentPicture::Shown { session: "s-1".into(), path: "/tmp/图 1+2.png".into() };
        assert_eq!(AgentPicture::parse("s-1?path=%2Ftmp%2F%E5%9B%BE%201%2B2.png"), Some(shown));
        for target in ["s-1", "s-1?", "s-1?other=1", "s-1?path=%ff"] {
            assert_eq!(AgentPicture::parse(target), None, "{target}");
        }
    }

    #[test]
    fn only_plain_ids_and_sensible_sizes_are_accepted() {
        let parsed = ImageRequest::parse("/019b3a2e-7c11-7a00-8000-000000000001?max_height=360").unwrap();
        assert_eq!(parsed.observation_id, "019b3a2e-7c11-7a00-8000-000000000001");
        assert_eq!(parsed.max_height, 360);
        assert_eq!(ImageRequest::parse("/obs").unwrap().max_height, DEFAULT_HEIGHT);
        assert_eq!(ImageRequest::parse("/obs?v=2&max_height=40").unwrap().max_height, 40);
        for target in [
            "",
            "obs",
            "/",
            "/a/b",
            "/../admin",
            "/a%2Fb",
            "/a.b",
            "/obs?max_height=0",
            "/obs?max_height=-1",
            "/obs?max_height=99999",
            "/obs?max_height=1080%26x",
        ] {
            assert_eq!(ImageRequest::parse(target), None, "{target}");
        }
        assert_eq!(ImageRequest::parse(&format!("/{}", "a".repeat(129))), None);
    }
}
