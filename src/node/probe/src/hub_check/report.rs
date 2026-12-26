//! 逐项执行检查并记下结果。

use std::error::Error;
use std::future::Future;
use std::time::Duration;

use crate::ProbeError;

/// 一项检查的上限。真的卡住时算没有通过，接着做下一项。
const LIMIT: Duration = Duration::from_secs(120);

pub type Failure = Box<dyn Error + Send + Sync>;

pub fn ensure(condition: bool, otherwise: impl Into<Failure>) -> Result<(), Failure> {
    if condition { Ok(()) } else { Err(otherwise.into()) }
}

#[derive(serde::Serialize)]
struct Outcome {
    group: &'static str,
    name: &'static str,
    passed: bool,
    /// 没有通过的原因：错误的类别与数量，不含令牌、密钥与验证码。
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
}

pub struct Report {
    json: bool,
    group: &'static str,
    outcomes: Vec<Outcome>,
}

impl Report {
    pub fn new(json: bool) -> Self {
        Self { json, group: "", outcomes: Vec::new() }
    }

    /// 之后的检查属于这一组。
    pub fn group(&mut self, name: &'static str) {
        self.group = name;
        if !self.json {
            println!("{name}");
        }
    }

    /// 执行一项检查，返回它有没有通过。
    pub async fn check(&mut self, name: &'static str, check: impl Future<Output = Result<(), Failure>>) -> bool {
        let result = tokio::time::timeout(LIMIT, check).await;
        let result = result.unwrap_or_else(|_| Err("没有在时限之内完成".into()));
        let reason = result.err().map(|error| error.to_string());
        if !self.json {
            match &reason {
                None => println!("  ✓ {name}"),
                Some(reason) => println!("  ✗ {name}：{reason}"),
            }
        }
        let passed = reason.is_none();
        self.outcomes.push(Outcome { group: self.group, name, passed, reason });
        passed
    }

    pub fn finish(self) -> Result<(), Failure> {
        let failed = self.outcomes.iter().filter(|outcome| !outcome.passed).count();
        let passed = self.outcomes.len() - failed;
        if self.json {
            println!("{}", serde_json::json!({ "passed": passed, "failed": failed, "checks": self.outcomes }));
        } else {
            println!("通过 {passed} 项");
        }
        ensure(failed == 0, ProbeError::new(format!("没有通过 {failed} 项")))
    }
}
