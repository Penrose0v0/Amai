//! 脱敏规则的行为：认得出什么、不误伤什么、耗时怎样增长。样本都是合成的，形态与真实凭据一致但不是有效凭据。

use std::time::{Duration, Instant};

use amai_node_core::rules::{
    ExactSecrets, PLACEHOLDER, lines_to_mask, recognized_lines_to_mask, redact, redact_recognized,
};

fn redacted(text: &str) -> String {
    redact(text).text.into_owned()
}

/// 整段都是凭据：什么都不留下。
#[test]
fn credentials_with_a_fixed_shape_are_removed() {
    // Stripe 与 Slack 的样本拆成两段拼接，避免仓库的密钥扫描把它们当成泄露的凭据。
    let samples = [
        "sk-ant-api03-abcdefghijklmnopqrstuv",
        "sk-proj-abcdefghijklmnopqrstuvwxyz0123",
        &["sk_", "live_51HqLyjWDarjtT1zdp7dcXyZabcdefGHIJ"].concat(),
        &["rk_", "live_51HqLyjWDarjtT1zdp7dcXyZabcdefGHIJ"].concat(),
        "ghp_abcdefghijklmnopqrstuvwxyz0123",
        "github_pat_11ABCDEFG0aBcDeFgHiJkL_mNoPqRsTuVwXyZ",
        "glpat-aBcDeFgHiJkLmNoPqRsT",
        "hf_aBcDeFgHiJkLmNoPqRsTuVwXyZ01234567",
        "npm_aBcDeFgHiJkLmNoPqRsTuVwXyZ0123456789",
        "AKIAABCDEFGHIJKLMNOP",
        "xoxb-1234567890-abcdefghij",
        &["hooks.slack.com", "/services/T00000000/B00000000/XXXXXXXXXXXXXXXXXXXXXXXX"].concat(),
        &format!("AIza{}x", "Ab1_".repeat(9).split_at(34).0),
        "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
        "-----BEGIN RSA PRIVATE KEY-----",
        "4111 1111 1111 1111",
        "4111-1111-1111-1111",
        "４１１１１１１１１１１１１１１１",
    ];
    for sample in samples {
        // 紧跟在中日文后面时没有单词边界，同样要认出来。
        for (before, after) in [("KEY=", "\nPORT=8080"), ("数据库", " 已绑定"), ("カード番号", "です")] {
            let text = format!("{before}{sample}{after}");
            let result = redact(&text);
            assert_eq!(result.text, format!("{before}{PLACEHOLDER}{after}"), "{sample}");
            assert_eq!(result.count, 1, "{sample}");
        }
    }
}

/// 识别把首字母认成大写、把连字符认成别的横线、认错形近字符、丢掉末尾几个字符。
#[test]
fn recognition_mistakes_do_not_let_a_key_through() {
    let samples = [
        "Sk-ant-abcdefghijkmnpqrstuv",
        "SK-ANT-API03-ABCDEFGHIJKLMNOPQRSTUV",
        "sk–ant–api03–abcdefghijklmnopqrstuv",
        "sk—ant-api03-abcdefghijklmnopqrstuv",
        "5k-ant-api03-abcdefghijklmnopqrstuv",
        "sk-@nt-api03-abcdefghijklmnopqrstuv",
        "Sk-proj-abcdefghijklmnopqrstuvwxyz0123",
        "Ghp_abcdefghijklmnopqrstuvwxyz0123",
        "AKlAABCDEFGHIJKLMNOP",
        "AK1AABCDEFGHIJKLMNOP",
        "Xoxb-1234567890-abcdefghij",
        "-----begin openssh private key-----",
    ];
    for sample in samples {
        assert_eq!(
            redacted(&format!("key: {sample}\nREGION=ap-northeast-1")),
            format!("key: {PLACEHOLDER}\nREGION=ap-northeast-1")
        );
    }
}

#[test]
fn context_around_a_secret_is_kept() {
    for (text, expected) in [
        // 只换密码：连的是哪台主机、用哪个账号仍有用。
        (
            "DATABASE_URL=postgres://admin:S3cr3tP4ssw0rd@db.example.com:5432/app",
            "DATABASE_URL=postgres://admin:[已脱敏]@db.example.com:5432/app",
        ),
        ("数据库postgres://admin:s3cretPass@db.internal/app", "数据库postgres://admin:[已脱敏]@db.internal/app"),
        ("redis://a:b:c@h redis://a:b@h", "redis://a:[已脱敏]@h redis://a:[已脱敏]@h"),
        (
            "aws_access_key_id = AKIAABCDEFGHIJKLMNOP\naws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            "aws_access_key_id = [已脱敏]\naws_secret_access_key = [已脱敏]",
        ),
        // 键名与取值之间可以是任何空白，包括不常见的控制字符。
        (
            "secretAccessKey\u{b}:\u{85}'wJalrXUtnFEMIK7MDENGbPxRfiCYEXAMPLEKEYab'",
            "secretAccessKey\u{b}:\u{85}'[已脱敏]'",
        ),
        ("redis://a\u{85}b:pw@h", "redis://a\u{85}b:pw@h"),
        ("4111 1111 1111 1111 到期 12/28", "[已脱敏] 到期 12/28"),
        (
            "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n-----END PRIVATE KEY-----\nnext line stays",
            "[已脱敏]\nnext line stays",
        ),
        // 只露出一部分的私钥：没有结束行时正文同样要去掉。
        (
            "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\n\nMIIEowIBAAKCAQEAu1SU1LfVLPHCozMx\n普通文字",
            "[已脱敏]\n普通文字",
        ),
    ] {
        assert_eq!(redacted(text), expected);
    }
}

#[test]
fn ordinary_text_is_left_alone() {
    let texts = [
        "在 Xcode 中编辑 ScreenFrameSource.swift，第 120 行",
        "desk-organization-tools-list-2026",
        "task-ant-colony-simulation-v2-final",
        "5k-race-results-2026-spring-edition",
        "pip install scikit-learn; Sk-learn tutorial",
        "Ask-anything-about-the-project-roadmap",
        "AKIRA KUROSAWA RETROSPECTIVE 2026",
        "Alzheimer research summary for the 2026 review meeting",
        "the ghp mirror is at gh-pages_branch",
        "from huggingface_hub import hf_hub_download",
        "npm_config_registry=https://registry.npmjs.org/",
        "ssh://git@github.com/owner/repo.git",
        "https://user@example.com/path",
        "secret_access_key = <set me>",
        "sk_live mode is enabled for the dashboard",
        "-----END RSA PRIVATE KEY-----",
        "glpat- prefix is documented in the GitLab manual",
        // 没有通过校验的数字、夹在字母中间的数字不是卡号。
        "订单号 1234 5678 9012 3456",
        "id=a4111111111111111b",
        PLACEHOLDER,
    ];
    for text in texts {
        let result = redact(text);
        assert_eq!((result.text.as_ref(), result.count), (text, 0));
    }
}

/// `sk-` 之后的数字只在有界的范围内找：不能漏掉真实长度的密钥，也不能把没有数字的长串当成密钥。
#[test]
fn sk_keys_are_found_wherever_their_digit_is() {
    let letters = "abcdefghijkmnpqrstuvwxyz".repeat(12);
    let bodies = [
        format!("proj-{}7", &letters[..155]),
        format!("svcacct-{}3", &letters[..150]),
        // 数字正好在范围的边界上。
        format!("{}1", &letters[..256]),
    ];
    for body in &bodies {
        for prefix in ["sk-", "Sk-", "sk–"] {
            assert_eq!(redacted(&format!("KEY={prefix}{body}\nREGION=x")), format!("KEY={PLACEHOLDER}\nREGION=x"));
        }
    }
    for text in [format!("sk-{}1", "a".repeat(257)), "sk-".repeat(2_000), format!("sk-{}", "word-".repeat(400))] {
        assert_eq!(redact(&text).count, 0);
    }
    // 识别把一长串连字符单词与后面的密钥连成一段时，密钥仍从它自己的 `sk-` 处被找到。
    let run = format!("sk-{}sk-proj-{}42xyz", "lorem-".repeat(60), "abcdefgh".repeat(6));
    assert!(!redacted(&run).contains("abcdefghabcdefgh"));
}

#[test]
fn connection_strings_allow_every_common_scheme() {
    let longest = format!("x{}", "y".repeat(31));
    for scheme in ["postgres", "postgresql", "mongodb+srv", "rediss", "amqps", "x-custom.v2+tls", &longest] {
        assert_eq!(
            redacted(&format!("URL={scheme}://admin:hunter2pass@db.example.test:5432/app")),
            format!("URL={scheme}://admin:{PLACEHOLDER}@db.example.test:5432/app")
        );
    }
    assert_eq!(redact(&format!("{longest}y://admin:hunter2pass@host")).count, 0);
}

#[test]
fn lines_to_mask_cover_hits_wrapped_tails_and_random_strings() {
    let mask = |lines: &[&str]| lines_to_mask(lines).into_iter().collect::<Vec<_>>();
    let lines = [
        "# 配置",
        "ANTHROPIC_API_KEY=sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWx",
        "Yz0123456789continued",
        "普通的一行说明文字",
        // 前缀被认错，规则认不出，但主体仍像随机串。
        "token: 5k-ant-apiO3 QwErTy12AsDf34ZxCv56UiOp78",
        "commit 9fceb02d0ae598e95dc970b74767f19372d61af8",
        "let captureFrameIntervalSeconds = 10",
    ];
    assert_eq!(mask(&lines), [1, 2, 4, 5]);
    let key = "KEY=sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWx";
    assert_eq!(mask(&[key, "然后重启服务", "restart the service"]), [0]);
    assert_eq!(mask(&[&format!("{key} 已失效"), "Yz0123456789continued"]), [0]);
}

/// 屏幕上可以有任何内容。每个输入约 100 KB：耗时若随长度平方增长，会从毫秒变成几十秒。
#[test]
fn redaction_time_grows_linearly_with_length() {
    let repeated = |unit: &str| unit.repeat(100_000 / unit.len());
    let mut inputs = vec![
        format!("sk-{}", "a".repeat(100_000)),
        format!("{}9", repeated("sk-abcdefghij-")),
        format!("-----BEGIN PRIVATE KEY-----{}", "\n".repeat(100_000)),
        format!("secretkey{}", " ".repeat(100_000)),
        format!("eyJ{}", "a".repeat(100_000)),
    ];
    inputs.extend(
        [
            "sk-",
            "Sk–",
            "0sk-ant-",
            "-sk-proj-",
            "sk-abcdefghij",
            "lorem-",
            "a.",
            "x+",
            "a://",
            "a://b:",
            "a://b:c@",
            "://",
            "-eyJ-",
            "eyJaaaaaaaaaa.",
            "-----BEGIN ",
            "-----BEGIN PRIVATE KEY-----",
            "secretkey",
            "aws_secret_key=",
            "hooks.slack.com/services/T",
            "ghp_",
            "xoxb-",
            "1 ",
            "12 3",
            "4111 1111 1111 1112 ",
            "密码",
            "9",
            "-",
            "٣",
            // 读错的凭据：开头很多而没有一个成立、每一段都差一点、一条接着一条。
            "sk ",
            "sk_a1B2 ",
            "skskskant",
            "5k-A1b2C3d4E5f6G7h8 ",
            "ghp_A1b2C3d4E5 f6G7h8I9\n",
            "sk-A1b2C3d4E5f6G7h8 xx1 ",
            "npm-A1b2 yy1 zz1 ",
            "AlzaA1b2C3d4E5f6",
            "redis://a:",
            "mysql://a:b ",
            "ftp:〃a:A1b2C3 ",
            "BEGIN PRIVATE KEY\n",
            "END PRIVATE KEY\nMIIEowIBAAKCAQEA1b2C3d4\n",
            "END PRIVATE KEY A1b2C3d4E5f6 ",
            "A1b2C3 ",
        ]
        .map(repeated),
    );
    for text in &inputs {
        let started = Instant::now();
        redact(text);
        lines_to_mask(&[text]);
        // 控件树的文字也可以是任何内容，与画面上的相同时每一段都对得上。
        let exact = ExactSecrets::of(&[text]);
        redact_recognized(text, &exact);
        recognized_lines_to_mask(&[text], &exact);
        let elapsed = started.elapsed();
        let head: String = text.chars().take(24).collect();
        assert!(elapsed < Duration::from_secs(2), "{head}…: {elapsed:?}");
    }
}
