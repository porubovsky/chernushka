//! Interactive Codex account session. Only CLI options enter the launcher.
//! The user pastes the assembled request after inspecting the actual login.
use super::*;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

fn quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\"'\"'"))
}
fn executable(c: &Connection) -> R<PathBuf> {
    let valid = |p: &Path| {
        p.is_absolute()
            && p.is_file()
            && p.metadata()
                .is_ok_and(|m| m.permissions().mode() & 0o111 != 0)
    };
    if !c.executable.is_empty() {
        let path = PathBuf::from(&c.executable);
        if valid(&path) {
            return Ok(path);
        }
        return fail("Проверьте полный путь к Codex CLI");
    }
    let base = command("codex", Path::new("/"));
    let paths = base
        .get_envs()
        .find_map(|(k, v)| if k == "PATH" { v } else { None })
        .ok_or("Нет пути поиска CLI")?;
    std::env::split_paths(paths)
        .map(|p| p.join("codex"))
        .find(|p| valid(p))
        .ok_or_else(|| "Не найден Codex CLI".into())
}
fn line(c: &Connection, p: &Prefs, root: &Path, exe: &Path) -> R<String> {
    if c.protocol != "codex" || c.use_key || p.team_on || p.image_mode {
        return fail("Выберите одиночный режим Codex с входом через ChatGPT");
    }
    if !root.is_absolute() || root.parent().is_none() {
        return fail("Откройте папку проекта");
    }
    let project = root.to_str().ok_or("Проверьте название папки проекта")?;
    let executable = exe.to_str().ok_or("Проверьте путь Codex CLI")?;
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
        executable,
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
        r#"mcp_servers.macax={command="/usr/bin/false",enabled=false}"#,
    ];
    if !c.model.is_empty() {
        args.extend(["--model", &c.model])
    }
    if !c.effort.is_empty() {
        args.extend(["-c", &effort])
    }
    Ok(args.into_iter().map(quote).collect::<Vec<_>>().join(" "))
}

pub fn launch(j: &Job, prompt: &str) -> R<()> {
    if j.helper || prompt.trim().is_empty() {
        return fail("Введите запрос для Codex");
    }
    if !j.root.is_absolute() || !j.root.is_dir() {
        return fail("Откройте папку проекта");
    }
    let cmd = line(&j.c, &j.p, &j.root.canonicalize()?, &executable(&j.c)?)?;
    let text = j.p.assembled(prompt);
    if text.contains('\0') {
        return fail("В запросе есть нулевой символ");
    }
    let script = PathBuf::from(format!("/private/tmp/Chernushka-{}.command", id()));
    let mut file = fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o700)
        .open(&script)?;
    let result = (|| -> R<()> {
        writeln!(
            file,
            "#!/bin/sh\n/bin/rm -f {}\nunset OPENAI_API_KEY CODEX_API_KEY\nexec {cmd}",
            quote(script.to_str().unwrap())
        )?;
        file.sync_all()?;
        drop(file);
        let status = Command::new("/usr/bin/open")
            .args(["-b", "com.apple.Terminal"])
            .arg(&script)
            .status()?;
        if !status.success() {
            return fail("Не удалось открыть Терминал");
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(script);
    }
    result?;
    mac::copy(&text);
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn manual_never_inherits_full() {
        let mut c = Connection {
            protocol: "codex".into(),
            model: "test model".into(),
            ..Default::default()
        };
        let mut p = Prefs {
            access: "full".into(),
            ..Default::default()
        };
        for build in [false, true] {
            p.build = build;
            let cmd = line(&c, &p, Path::new("/mock/project"), Path::new("/bin/codex")).unwrap();
            assert!(cmd.contains(if build {
                "workspace-write"
            } else {
                "read-only"
            }));
            assert!(cmd.contains("on-request") && cmd.contains("approvals_reviewer=\"user\""));
            assert!(!cmd.contains("danger-full-access"));
        }
        c.use_key = true;
        assert!(line(&c, &p, Path::new("/mock"), Path::new("/bin/codex")).is_err());
    }
    #[test]
    fn shell_literals() {
        assert_eq!(quote("a'b $(echo x)"), r#"'a'"'"'b $(echo x)'"#);
        let c = Connection {
            protocol: "codex".into(),
            model: "-c".into(),
            ..Default::default()
        };
        assert!(line(
            &c,
            &Prefs::default(),
            Path::new("/mock"),
            Path::new("/mock/codex")
        )
        .is_err());
    }
}
