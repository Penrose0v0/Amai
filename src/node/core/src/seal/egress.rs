//! 外发检查：不经过主数据库、直接交给模型的内容（助手实时读到的屏幕文字、选中的文字、截图）离开设备前的最后一步。
//!
//! 入库的内容在封装时已经脱敏并标了 L4，读取时再按访问主体过滤；这里的内容没有那一步，所以两件事都要当场做完：
//! 凭据换掉，L4 的行不交出去。检查做不成就不发，不会退回原文或原图。

use std::fmt;
use std::time::Duration;

use bytes::Bytes;

use super::image::Picture;
use super::pixels;
use crate::capture::OcrResult;
use crate::geometry::Rect;
use crate::platform::TextRecognizer;
use crate::rules::{ExactSecrets, PrivacyRules, guarded};

/// 拦下的行原位留下的说明，与 Hub 用的相同：模型知道这里有内容但没有给它，不会去猜。
pub const WITHHELD_LINE: &str = "[withheld by Amai's privacy rules]";

/// 截图上的文字识别最多等这么久。助手的一条消息在等它。
const RECOGNITION_TIMEOUT: Duration = Duration::from_secs(10);

const JPEG_QUALITY: u8 = 80;

/// 内容来自哪里。不知道的留空。应用的判定只看 `app_id`：名字可以随便起。
#[derive(Clone, Copy, Default)]
pub struct EgressContext<'a> {
    pub app_name: Option<&'a str>,
    pub app_id: Option<&'a str>,
    pub window_title: Option<&'a str>,
}

/// 不带标题：它是用户屏幕上的内容。
impl fmt::Debug for EgressContext<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EgressContext").field("app_id", &self.app_id).finish_non_exhaustive()
    }
}

/// 文字的外发检查。
#[derive(Clone, Default)]
pub struct EgressGate {
    rules: PrivacyRules,
}

impl EgressGate {
    pub fn new(rules: PrivacyRules) -> Self {
        Self { rules }
    }

    /// 做这些检查的 L4 规则的版本，随内容一起交给 Hub。
    pub fn rules_version(&self) -> &str {
        self.rules.l4_version()
    }

    /// 可以交出去的文字：凭据换掉，L4 的行换成 [`WITHHELD_LINE`]（相邻的几行合成一行）。其余的行原样、原位保留。
    /// 来自密码管理器的内容整段换掉；检查本身做不成时也是。
    ///
    /// 从屏幕上识别出的文字在读取时（`perception::live`）已经按读错的可能脱敏过一次，这里按准确的文字检查，与 Hub 相同。
    pub fn screened(&self, text: &str, context: &EgressContext<'_>) -> String {
        if text.is_empty() {
            return String::new();
        }
        let Some(redacted) = self.rules.redact(text) else {
            return WITHHELD_LINE.to_owned();
        };
        let mut kept = Vec::new();
        let mut last_was_withheld = false;
        for line in lines(&redacted.text) {
            let withheld = self.rules.is_prohibited(line, context.app_id);
            if !withheld {
                kept.push(line);
            } else if !last_was_withheld {
                kept.push(WITHHELD_LINE);
            }
            last_was_withheld = withheld;
        }
        kept.join("\n")
    }
}

/// 按 `\n` 切行，但不在 `\r\n` 处切开：与 Hub 的外发闸门切法相同，两边的结论才一致。
fn lines(text: &str) -> impl Iterator<Item = &str> {
    let mut previous = '\0';
    text.split(move |c| {
        let at_break = c == '\n' && previous != '\r';
        previous = c;
        at_break
    })
}

/// 截图的外发检查：识别上面的文字，凭据与 L4 的行涂黑。返回可以发的 JPEG（没有要遮的就是原来的那份）；不能发时为 `None`。
///
/// `apps`：截图前后在前台的应用，其中有密码管理器时整张不发。截图解不开、识别失败或超过 10 秒、要遮的行不知道位置，都不发。
/// 与文字一样，这是合理的本地保护，不是零漏检的保证：错得太多、或者看不到前缀的凭据遮不住（E5）。
pub async fn screen_image(
    gate: &EgressGate,
    jpeg: Bytes,
    recognizer: &dyn TextRecognizer,
    apps: &[Option<&str>],
) -> Option<Bytes> {
    let screened = async {
        // 没有文字时，只剩应用这一项依据。
        if apps.iter().any(|app_id| gate.rules.is_prohibited("", *app_id)) {
            return Err("the app is never shown to a model".to_owned());
        }
        let text = tokio::time::timeout(RECOGNITION_TIMEOUT, recognizer.recognize(jpeg.clone()))
            .await
            .map_err(|_| "text recognition timed out")?
            .map_err(|error| error.to_string())?;
        let rules = gate.rules.clone();
        // 解码、涂黑、编码要十几毫秒，不占用异步线程。
        let checked = tokio::task::spawn_blocking(move || guarded(|| hide_secrets(&rules, jpeg, &text)));
        Ok(checked.await.ok().flatten().ok_or("the check itself failed")??)
    };
    screened.await.inspect_err(|reason| tracing::info!(target: "seal.egress", reason, "a screenshot was withheld")).ok()
}

fn hide_secrets(rules: &PrivacyRules, jpeg: Bytes, text: &OcrResult) -> Result<Bytes, &'static str> {
    let pixels = pixels::decode_jpeg(&jpeg).ok_or("the screenshot cannot be decoded")?;
    let lines: Vec<&str> = text.lines.iter().map(|line| line.text.as_str()).collect();
    // 截图可能是整块屏幕，没有哪一个窗口的控件树可以对照。
    let exact = ExactSecrets::default();
    let mut secrets = rules.lines_to_mask(&lines, &exact).ok_or("the text could not be checked")?;
    // 只看文字本身：截图上的文字可能来自别的窗口，不套用前台应用的依据。
    secrets.extend((0..lines.len()).filter(|&index| rules.is_prohibited(lines[index], None)));
    if secrets.is_empty() {
        return Ok(jpeg);
    }
    let whole = Rect::new(0.0, 0.0, pixels.width().into(), pixels.height().into());
    let mut picture = Picture { pixels, coverage: whole, frame: whole, text, exact: &exact, hidden_elements: &[] };
    picture.black_out(&secrets).map_err(|_| "a line to hide has no usable position")?;
    pixels::encode_jpeg(&picture.pixels, JPEG_QUALITY).ok_or("the screenshot could not be encoded")
}
