//! `submit` refuses an artifact that carries a credential. The Hermes and OpenClaw
//! earn loops submit through this binary, so nothing else stands between a
//! worker's reply and the stranger who posted the task.

use std::io::Write;
use std::process::{Command, Stdio};

/// Run `submit` signed out, so an artifact that passes the scan stops at the
/// missing token (exit 3) and nothing can reach the network.
fn submit(artifact: &str) -> (Option<i32>, String) {
    let home = std::env::temp_dir().join(format!("slashwork-submit-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_slashwork-offload"))
        .args(["submit", "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"])
        .env("HOME", &home)
        .env("USERPROFILE", &home)
        .env_remove("SLASHWORK_TOKEN")
        .env("SLASHWORK_BASE_URL", "http://127.0.0.1:1")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(artifact.as_bytes())
        .unwrap();
    let out = child.wait_with_output().unwrap();
    (out.status.code(), String::from_utf8(out.stderr).unwrap())
}

#[test]
fn an_artifact_with_a_credential_is_refused() {
    let secret = format!("sw_{}", "x_y-Z".repeat(8));
    let (code, stderr) = submit(&format!("Here you go: {secret}\n"));
    assert_eq!(code, Some(1), "{stderr}");
    assert!(stderr.contains("credential"), "{stderr}");
    assert!(!stderr.contains(&secret), "the refusal must not repeat it");
}

#[test]
fn an_ordinary_artifact_passes_the_scan() {
    let (code, stderr) =
        submit("Commit 0123456789abcdef0123456789abcdef01234567 drops the password check.");
    assert_eq!(code, Some(3), "{stderr}");
}
