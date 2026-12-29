//! Interactive Codex account session. Only CLI options enter the launcher.
//! The user pastes the assembled request after inspecting the actual login.
use super::*;
use std::os::windows::process::CommandExt;

fn line(c: &Connection, p: &Prefs, root: &Path) -> R<Command> {
    if c.protocol != "codex" || c.use_key || p.team_on || p.image_mode {
        return fail("Выберите одиночный режим Codex с входом через ChatGPT");
    }
    if !root.is_absolute() || root.parent().is_none() {
        return fail("Откройте папку проекта");
    }
    let project = root.to_str().ok_or("Проверьте название папки проекта")?;
    let executable = if c.executable.is_empty() {
        "codex"
    } else {
        &c.executable
    };
    if runner::resolve_program(executable).is_none() {
        return fail("Не найден Codex CLI");
    }
    let mut cmd = command(executable, root);
    if [project, executable, &c.model, &c.effort]
        .iter()
        .any(|v| v.chars().any(char::is_control))
        || c.model.starts_with('-')
        || !c
            .effort
            .bytes()
            .all(|v| v.is_ascii_alphanumeric() || v == b'_')
    {
        return fail("Проверьте путь, модель и уровень рассуждений");
    }
    let effort = format!("model_reasoning_effort={:?}", c.effort);
    let mut args = vec![
        "--cd",
        project,
        "--sandbox",
        if p.build {
            "workspace-write"
        } else {
            "read-only"
        },
        "-c",
        r#"model_provider="openai""#,
        "-c",
        r#"forced_login_method="chatgpt""#,
        "-c",
        r#"approval_policy="on-request""#,
        "-c",
        r#"approvals_reviewer="user""#,
        "-c",
        if p.web {
            r#"web_search="live""#
        } else {
            r#"web_search="disabled""#
        },
        "--disable",
        "computer_use",
        "-c",
        r#"mcp_servers.macax={command="disabled",enabled=false}"#,
    ];
    if !c.model.is_empty() {
        args.extend(["--model", &c.model])
    }
    if !c.effort.is_empty() {
        args.extend(["-c", &effort])
    }
    cmd.args(args)
        .creation_flags(windows_sys::Win32::System::Threading::CREATE_NEW_CONSOLE);
    Ok(cmd)
}

pub fn launch(j: &Job, prompt: &str) -> R<()> {
    if j.helper || prompt.trim().is_empty() {
        return fail("Введите запрос для Codex");
    }
    if !j.root.is_absolute() || !j.root.is_dir() {
        return fail("Откройте папку проекта");
    }
    let mut cmd = line(&j.c, &j.p, &windows_path(&j.root.canonicalize()?))?;
    let text = j.p.assembled(prompt);
    if text.contains('\0') {
        return fail("В запросе есть нулевой символ");
    }
    cmd.spawn()?;
    desktop::copy(&text);
    Ok(())
}
