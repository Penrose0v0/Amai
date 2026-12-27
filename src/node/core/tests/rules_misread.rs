//! 识别读错的凭据（`redact_recognized`、`recognized_lines_to_mask`）。错法取自两个系统的识别器在合成页面上的真实结果，
//! 凭据都是随机生成的。

use std::path::PathBuf;

use amai_node_core::rules::{PLACEHOLDER, lines_to_mask, recognized_lines_to_mask, redact, redact_recognized};

fn recognized(text: &str) -> String {
    redact_recognized(text).text.into_owned()
}

/// `text` 里还留着 `secret` 里连着的 8 个字符。
fn leaks(text: &str, secret: &str) -> bool {
    let secret: Vec<char> = secret.chars().collect();
    secret.windows(8).any(|piece| text.contains(&piece.iter().collect::<String>()))
}

/// 每一项是识别出的文字，与其中的秘密。
fn check(cases: &[(&str, &[&str])]) {
    for (text, secrets) in cases {
        let (before, after) = (redact(text).text, recognized(text));
        // 现有的规则已经认得的，不必放在这里。
        assert!(secrets.iter().any(|secret| leaks(&before, secret)), "the shared rules already cover {text:?}");
        for secret in *secrets {
            assert!(!leaks(&after, secret), "{secret:?} is still in {after:?}");
        }
    }
}

#[test]
fn a_misread_prefix_does_not_let_a_key_through() {
    check(&[
        ("5k-antapi03-gT7vQ2mXbL9wRz4KcY8nHd6JpF", &["gT7vQ2mXbL9wRz4KcY8nHd6JpF"]),
        ("token sk-pro]-Hv3nQ8xT2kWb7RmZ5cLd9YgP", &["Hv3nQ8xT2kWb7RmZ5cLd9YgP"]),
        ("把 rkLlive_ifjkUFfLpqG6JCWJVUyqAEFL 填到环境变量里就可以了。", &["ifjkUFfLpqG6JCWJVUyqAEFL"]),
        ("The old value was rk _live_hw4QIWKCfhbuBRqFafvgNKPE and it", &["hw4QIWKCfhbuBRqFafvgNKPE"]),
        (
            "密钥是github-pat-ttx11jVeghqftUAEoYf7ep_xM15Xf7Ht2F19k0Tp6v",
            &["ttx11jVeghqftUAEoYf7ep_xM15Xf7Ht2F19k0Tp6v"],
        ),
        ("9hp_Vq7Xn2LsRb9KtYc4WmZ8pHd3", &["Vq7Xn2LsRb9KtYc4WmZ8pHd3"]),
        ("新的凭据：g|pat-xT4nQ9wLz2VbKc7RmYp5", &["xT4nQ9wLz2VbKc7RmYp5"]),
        ("npm-Zr4Tq8Wn2Xb6Lm9Kc3Vd7Yh5PfJs", &["Zr4Tq8Wn2Xb6Lm9Kc3Vd7Yh5PfJs"]),
        ("xoxb·481920375516·903184726650·Kq7ZtR2wXn9LbVc4", &["481920375516", "903184726650", "Kq7ZtR2wXn9LbVc4"]),
        ("Al zaSyQ7nXv2TbLk9WmRc4ZdYp8HgJf3", &["SyQ7nXv2TbLk9WmRc4ZdYp8HgJf3"]),
        ("aws_secret_access_key ニ Wq8/Zt3+Rn7Xb2Lk9VmYc4Hd6Pf1Gs5Jw0Tq", &["Zt3+Rn7Xb2Lk9VmYc4Hd6Pf1Gs5Jw0Tq"]),
        (
            "https://hookss.lack.com/services/T4K9XQ2ZB/B7RN3VW8L/pQ4xZ7nWt2KcVb9LmRy5Hd3J",
            &["pQ4xZ7nWt2KcVb9LmRy5Hd3J"],
        ),
    ]);
}

#[test]
fn a_key_broken_into_pieces_is_followed_to_its_end() {
    check(&[
        // 多出的空格、读错的一两个字符。
        ("token sk-ant-api03-Lq7ZtR2wXn9L bVc4Hd8KmPy3GfJ5sWe6", &["bVc4Hd8KmPy3GfJ5sWe6"]),
        ("ghp_Vq7Xn2LsRb9KtYc4WmZ8pHd3•x5TgJk7Qe2", &["x5TgJk7Qe2"]),
        ("github_pat_ikFkt6cJKQCMlleZAAQXnd_BvXFWb4qRmtjhm13(*GmF9mWjzHdPULvtz", &["GmF9mWjzHdPULvtz"]),
        // 短的一段自己说明不了什么，后面又是随机串。
        ("ghp_Vq7Xn2LsRb9KtYc4WmZ8pHd3 1p Tx5TgJk7Qe2w", &["Tx5TgJk7Qe2w"]),
        // 窄窗口里折行；窗口的边框读成行尾的 `|`。
        ("npm_Zr4Tq8Wn2Xb6Lm9Kc3Vd7Yh5PfJs1Gt0Rw2 |\n  Bx8Nq4Kz6Tm2Vc9 用完即删", &["Bx8Nq4Kz6Tm2Vc9"]),
        ("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiI4NDIxNzMifQ.Tq7Zx2Wn9Lb4Kc8Vm\nR3Yd6Hp1Gf5Js0Tw", &["R3Yd6Hp1Gf5Js0Tw"]),
    ]);
    // 后面的文字、下一行另起的一项都留下。
    let kept = [
        ("sk-ant-api03-Lq7ZtR2wXn9LbVc4Hd8KmPy3 用完之后删掉", "用完之后删掉"),
        ("ghp_Vq7Xn2LsRb9KtYc4WmZ8pHd3 expires 2026-12-27T08:20:11", "expires 2026-12-27T08:20:11"),
        ("ghp_Vq7Xn2LsRb9KtYc4WmZ8pHd3\npk_live_Zr4Tq8Wn2Xb6Lm9Kc3Vd", "pk_live_Zr4Tq8Wn2Xb6Lm9Kc3Vd"),
        ("ghp_Vq7Xn2LsRb9KtYc4WmZ8pHd3\nREGION=apNorth1b2c3", "REGION=apNorth1b2c3"),
        ("ghp_Vq7Xn2LsRb9KtYc4WmZ8pHd3\nbuild: a7F3c9E2b8", "build: a7F3c9E2b8"),
    ];
    for (text, rest) in kept {
        let secret = text[..text.find(rest).unwrap()].trim_end();
        assert_eq!(recognized(text), text.replace(secret, PLACEHOLDER));
    }
}

#[test]
fn a_connection_string_loses_its_password_when_the_punctuation_is_misread() {
    check(&[
        ("mongodbtsrv://admin:11kDYNJyoy8NpfnwTedwedb-qolnjr.example.internal:5432/app", &["11kDYNJyoy8NpfnwTedw"]),
        (
            "mongodb+srv:l/deploy:OJFfbSLTa Vag5XDhizms@db-ografh.example.internal:5432/app",
            &["OJFfbSLTa", "Vag5XDhizms"],
        ),
        (
            "postgresql://svc_reader：ujQC4qCzQTEBzKgAtjP5edb-vphgmk.example.internal:5432/app",
            &["ujQC4qCzQTEBzKgAtjP5"],
        ),
        ("redis:〃cache:Rm8ZEmX79knLOBLz@db-tsrtym.example.internal:6379/0", &["Rm8ZEmX79knLOBLz"]),
    ]);
}

const KEY: [&str; 5] = [
    "MIIEowIBAAKCAQEAr3XvYq8Zt9Kq2LmN8vB4tRw7YpD3sFh6JcA1eGu0oIiUyTrE",
    "wQaSdFgHjKlZx9Kq2LmN8vB4tRw7YpD3sFh6JcA1eGu0oIiUyTrEwQaSdFgHjKlA",
    "bCd3fGh1jKlMn0pQr5tUvWx7zAbC9eFgH2jKlMnOp4rStUv6xYzAb8dEfGhIj0l",
    "Vb2Nm4Kj6Hg8Fd0Sa1Qw3Er5Ty7Ui9Op2As4Df6Gh8Jk0Lz1Xc3Vb5Nm7Qw9Er1T",
    "y3Ui5Op7As9Df1Gh3Jk5==",
];

/// 只露出一个标记，或者标记读错：规则要首尾都在才认得。
#[test]
fn a_private_key_is_removed_when_only_one_marker_is_readable() {
    let begin = "-----BEGIN RSA PRIVATE KEY-----";
    let misread = "—---BEGlN R5A PRlVATE KEY----";
    let end = "-----END RSA PRIVATE KEY-----";
    let body = KEY.join("\n");
    for text in [
        format!("$ cat id_rsa\n{body}\n{end}\n$ ls"),
        format!("$ cat id_rsa\n{misread}\n{body}\n$ ls"),
        format!("$ cat id_rsa\n{misread}\n{body}\n—--END R5A PRIVATE KEY---\n$ ls"),
        // 编辑器的行号，与读错的字符、多出的空格。
        format!("$ cat id_rsa\n{misread}\n{}\n$ ls", body.replace("Kq2", "Kq 2").replace("\nw", "\n2 w")),
        // 屏幕上并排的另一栏，识别时混在正文之间。
        format!("$ cat id_rsa\n{misread}\n{}\n$ ls", KEY.join("\n今天的安排\n")),
        format!("{begin}\n{body}\n$ ls"),
    ] {
        let after = recognized(&text);
        for line in KEY {
            assert!(!leaks(&after, line), "{line:?} is still in {after:?}");
        }
        assert!(after.ends_with("\n$ ls"), "{after:?}");
        assert_eq!(after.contains("今天的安排"), text.contains("今天的安排"));
        // 逐行换掉，其余的行仍与画面上的位置对得上。
        if redact(&text).text.lines().count() == text.lines().count() {
            assert_eq!(after.lines().count(), text.lines().count());
        }
    }
}

/// 放宽之后仍然不能改动正常的内容。
#[test]
fn ordinary_text_is_left_as_the_shared_rules_leave_it() {
    let ordinary = [
        "task-force-meeting-notes-for-the-quarterly-planning-review",
        "task-550e8400-e29b-41d4-a716-446655440000 finished",
        "disk-usage-report-2026-12-27T08:20:11Z.csv",
        "ask-me-anything-2026",
        "mask: [0xFF, 0xDF, 0xDF, 0xDF, 0xDF, 0xDF, 0xE1]",
        "Object SByte Single String Task TimeSpan UInt16 UInt32 UInt64 bool byte char",
        "sqlite3VdbeRecordUnpack(pTask->pSorter->pKeyInfo, nKey2, pKey2, r2);",
        "let mask = _mm_set_epi64x(0x0C0D_0E0F_0809_0A0B, 0x0405_0607_0001_0203);",
        "SecretAccessKey: aws.String(roleCreds.SecretAccessKey), registry.NPM.RewriteImportPathSuffix",
        "AllProxyEnv: \"ftp://example.com:8000\", noProxyEnv: \"localhost\"",
        "sk-learn 1.5.2、scikit-learn-1.5.2-cp312-macosx_12_0_arm64.whl",
        "sk-SK, sl-SI, sv-SE, th-TH",
        "npm install react-dom@19.0.0 @types/react@19.0.2 --save-dev",
        "npm_config_user_agent, npm-run-all2-7.0.1",
        "integrity: sha512-hFtqE2V8z7nXw4LbKc9RmYp5Td3GsJf6Hq1Zv0Wx==",
        "commit 3f2c9a1b7d5e4f60812a9b3c4d5e6f7081923a4b",
        "ghost-town-2026-12 / ghs 是 GitHub 令牌的前缀，glpat 是 GitLab 的",
        "hf-mirror.com/unsloth/Qwen3-30B-A3B-Instruct-GGUF:Q4_K_M",
        "xoxo-2026-12-27-party",
        "AKIA 开头的是访问密钥的编号，AIza 开头的是 Google 的",
        "eyJ 开头的一般是 JWT",
        "https://hooks.slack.com/services/ の URL を設定してください",
        "mysql://localhost:3306/app",
        "postgres://db.example.internal:5432/app",
        "redis://cache:6379/0、ftp://files.example.com/pub/2026/report.pdf",
        "BEGIN PRIVATE BETA\n2026-12-27\nPR #1234 已合并\nv0.5.0 发布说明",
        "Send private message to begin the conversation",
        "周三 14:30 和设计组对齐了首页改版的时间，预算 1200 元。",
    ];
    for text in ordinary {
        assert_eq!(recognized(text), redact(text).text, "{text:?}");
    }
}

fn vector_inputs() -> Vec<String> {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../proto/conformance/textrules/redaction.jsonl");
    let file = std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    let input = |line: &str| {
        let vector: serde_json::Value = serde_json::from_str(line).unwrap();
        vector["in"].as_str().unwrap().to_owned()
    };
    file.lines().map(input).collect()
}

/// Hub 用共享的规则复检收到的文字，再有发现就会当成设备漏了脱敏。
#[test]
fn the_hub_finds_nothing_more() {
    for text in vector_inputs() {
        let once = redact_recognized(&text);
        let again = redact(&once.text);
        assert_eq!(again.text, once.text, "{text:?}");
        assert!(once.count >= redact(&text).count.min(1), "{text:?}");
    }
}

/// 涂黑的只多不少，多出来的是读错的凭据与它折行之后的部分。
#[test]
fn the_picture_hides_at_least_what_the_shared_rules_hide() {
    for text in vector_inputs() {
        let lines: Vec<&str> = text.split('\n').collect();
        assert!(recognized_lines_to_mask(&lines).is_superset(&lines_to_mask(&lines)), "{text:?}");
    }
    let page = [
        "今天的安排",
        "npm_Zr4Tq8Wn2Xb6Lm9Kc3Vd7Yh5PfJs1Gt0Rw2",
        "Bx8Nq4Kz6",
        "rkLlive_ifjkUFfLpqG6JCWJVUyqAEFL",
        "下午三点开会",
    ];
    assert_eq!(recognized_lines_to_mask(&page).into_iter().collect::<Vec<_>>(), [1, 2, 3]);
}
