//! 准确的文字里的凭据，用来认出同一条凭据残缺或读错的部分。
//!
//! 控件树给出的文字没有读错，也没有被窗口切断。识别出的文字里，同一条凭据可能只剩后半截：左边被别的窗口盖住、输入框
//! 滚到了末尾，看不到前缀，规则就无从认起。拿着准确的那一份，它的任何一段都认得出来。

use std::collections::HashSet;
use std::fmt;

use super::misread::Page;
use super::redact::secret_ranges;

/// 有这么多个字符相同，就是同一条凭据的一部分。
pub(super) const PIECE: usize = 8;

/// 算上以前见过的，至多这么多段：约六十条凭据。
const MAX_PIECES: usize = 2_000;

/// 一个窗口的控件树里的凭据。只在内存里，不会写到任何地方。
#[derive(Clone, Default, PartialEq, Eq)]
pub struct ExactSecrets {
    /// 每条凭据的每一段，形近的字符已经归成一个。
    pieces: HashSet<[u8; PIECE]>,
    holders: Vec<usize>,
}

impl ExactSecrets {
    /// `texts` 是各个元素的文字。与控件树的脱敏一样，逐个找一遍，再连起来找一遍：一条凭据可能被界面拆进几个元素。
    pub fn of<S: AsRef<str>>(texts: &[S]) -> Self {
        let texts: Vec<&str> = texts.iter().map(AsRef::as_ref).collect();
        let whole = texts.join("\n");
        let (mut pieces, mut holders) = (HashSet::new(), Vec::new());
        for (index, text) in texts.iter().copied().chain([whole.as_str()]).enumerate() {
            let secrets = secret_ranges(text);
            if index < texts.len() && !secrets.is_empty() {
                holders.push(index);
            }
            for secret in secrets {
                pieces.extend(Page::new(&text[secret]).distinctive_pieces());
            }
        }
        Self { pieces, holders }
    }

    /// 把以前见过的凭据也算上，到上限为止。[`Self::holders`] 仍是自己那份文字里的次序。
    pub fn include(&mut self, earlier: &Self) {
        let room = MAX_PIECES.saturating_sub(self.pieces.len());
        self.pieces.extend(earlier.pieces.iter().take(room));
    }

    /// 哪几个元素自己的文字里就有凭据：在 [`Self::of`] 的 `texts` 里的次序。
    pub fn holders(&self) -> &[usize] {
        &self.holders
    }

    pub fn is_empty(&self) -> bool {
        self.pieces.is_empty()
    }

    pub(super) fn contain(&self, piece: &[u8]) -> bool {
        self.pieces.contains(piece)
    }
}

/// 只给数量。
impl fmt::Debug for ExactSecrets {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "ExactSecrets({} pieces)", self.pieces.len())
    }
}
