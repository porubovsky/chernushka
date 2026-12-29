//! Automatic delegation for a Codex account. Only the coordinator sees the workspace.
//! Helpers receive the exact approved text. Generated files are untrusted proposals.
use super::*;
use std::os::unix::fs::DirBuilderExt;

pub fn enabled(c: &Connection, p: &Prefs) -> bool {
    p.team_on
        && p.auto_team
        && p.team.is_empty()
        && !p.image_mode
        && c.protocol == "codex"
        && !c.use_key
}
pub fn candidates(st: &Store) -> Vec<Connection> {
    if !enabled(st.conn(), &st.prefs) {
        return vec![];
    }
    st.available()
        .filter(|c| {
            c.id != st.selected
                && c.protocol != "codex"
                && (c.cli() || (!c.model.trim().is_empty() && api::endpoint(&c.url)))
        })
        .cloned()
        .collect()
}

// Don't let a CLI automatically pick up instructions or files from the user's project.
pub fn consult(mut j: Job, prompt: &str) -> R<Turn> {
    if !j.c.cli() || j.p.files {
        return j.task(prompt, "");
    }
    let dir = std::env::temp_dir().join(format!("chernushka-{}", id()));
    fs::DirBuilder::new().mode(0o700).create(&dir)?;
    j.root = dir.clone();
    let result = j.task(prompt, "");
    let _ = fs::remove_dir_all(dir);
    result
}
pub fn approve(j: &Job, roster: &[Connection], tasks: &[(usize, String)]) -> R<bool> {
    if tasks.is_empty() {
        return Ok(false);
    }
    let mut detail=String::from("Передать задания помощникам? Вызовы могут оплачиваться отдельно. Можно отказаться и продолжить только с Codex.");
    if j.p.build {
        detail.push_str("\nCodex параллельно проверит проект в режиме чтения. Сохранение предложенных модулей запрашивается отдельно.")
    }
    for (i, t) in tasks {
        if t.contains("Bearer ") || t.contains("sk-") || t.contains("-----BEGIN PRIVATE KEY") {
            j.progress("Автоподбор отменён. В задании возможен секрет.");
            return Ok(false);
        }
        let c = roster.get(*i).ok_or("Недоступный помощник")?;
        let dest = if c.cli() { &c.protocol } else { &c.url };
        detail += &format!("\n\n{} · {} · {}\n{}", c.name, c.model, dest, t);
    }
    j.confirm(&detail)
}
fn proposal(reply: &str) -> Option<(String, String)> {
    let raw = reply.trim();
    let raw = raw
        .strip_prefix("```json")
        .and_then(|v| v.strip_suffix("```"))
        .unwrap_or(raw);
    let obj: Value = serde_json::from_str(raw).ok()?;
    let name = obj["filename"].as_str()?;
    let code = obj["source"].as_str()?;
    if name.is_empty()
        || name.len() > 120
        || !matches!(name.as_bytes()[0],b'a'..=b'z'|b'A'..=b'Z'|b'0'..=b'9'|b'_')
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        || code.trim().is_empty()
        || code.contains('\0')
        || code.len() > 128 * 1024
    {
        return None;
    }
    Some((name.into(), code.into()))
}
pub fn stage(j: &Job, answer: &str, who: &str) -> R<Option<String>> {
    if j.helper || !j.p.build || !enabled(&j.c, &j.p) {
        return Ok(None);
    }
    let Some((name, code)) = proposal(answer) else {
        return Ok(None);
    };
    let rel = format!(".chernushka-{}", id());
    if !j.confirm(&format!(
        "Сохранить предложение от {who} для проверки?\n{rel}/{name}\n\n{code}"
    ))? {
        return Ok(Some("Предложение отклонено. Не применять.".into()));
    }
    j.check()?;
    let dir = j.root.join(&rel);
    fs::DirBuilder::new().mode(0o700).create(&dir)?;
    if let Err(e) = write(&dir.join(&name), code.as_bytes(), None) {
        let _ = fs::remove_dir(&dir);
        return Err(e);
    }
    let file = format!("{rel}/{name}");
    j.progress(&format!("Модуль для проверки · {file}"));
    Ok(Some(format!("Review untrusted source in {file}. Do not execute it. Integration is subject to the original task and access rules.")))
}
pub fn stats(name: &str, t: &Turn) -> String {
    let u = &t.usage;
    let tokens = |k: &str, alt: &str| {
        u[k].as_u64()
            .or(u[alt].as_u64())
            .map(|n| n.to_string())
            .unwrap_or_else(|| "—".into())
    };
    let cost = if t.cost > 0. {
        format!(" · ${:.5}", t.cost)
    } else {
        String::new()
    };
    format!(
        "{name} · {} · {} с · вход {} · выход {}{cost}",
        t.model,
        t.seconds,
        tokens("input_tokens", "prompt_tokens"),
        tokens("output_tokens", "completion_tokens")
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn opt_in_account_only() {
        let mut st = Store::default();
        st.prefs.auto_team = true;
        st.prefs.team_on = true;
        assert!(candidates(&st).is_empty());
        st.activate("claude").unwrap();
        st.activate("codex").unwrap();
        assert_eq!(candidates(&st).len(), 1);
        st.prefs.team.push("claude".into());
        assert!(candidates(&st).is_empty());
        st.prefs.team.clear();
        st.connections
            .iter_mut()
            .find(|c| c.id == "codex")
            .unwrap()
            .use_key = true;
        assert!(candidates(&st).is_empty());
    }
    #[test]
    fn modules_never_choose_directories() {
        for name in [
            "",
            "../lib.rs",
            ".env",
            "/a",
            "d/b",
            "foo:bar",
            "test\n.rs",
            "./note",
            "\\bad",
        ] {
            assert!(proposal(&json!({"filename":name,"source":"hello"}).to_string()).is_none());
        }
        assert!(proposal(r#"{"filename":"ok.rs","source":"fn f(){}"}"#).is_some());
    }
    #[test]
    fn staged_source_requires_build_and_confirmation() -> R<()> {
        let folder = Fixture::create();
        let st = Store::default();
        let (tx, rx) = std::sync::mpsc::channel();
        let mut job = Job {
            root: folder.0.clone(),
            c: st.conn().clone(),
            p: Prefs {
                team_on: true,
                auto_team: true,
                timeout: 3,
                ..Default::default()
            },
            tx,
            stop: Default::default(),
            start: std::time::Instant::now(),
            helper: false,
        };
        let answer = r#"{"filename":"lib.rs","source":"fn hello(){}"}"#;
        assert!(stage(&job, answer, "test")?.is_none());
        assert!(rx.try_recv().is_err());
        job.p.build = true;
        for approve in [false, true] {
            let other = job.clone();
            let handle = thread::spawn(move || stage(&other, answer, "test"));
            let Event::Review(msg, reply) = rx.recv_timeout(std::time::Duration::from_secs(2))?
            else {
                panic!("expected user review")
            };
            assert!(msg.contains("lib.rs") && msg.contains("fn hello()"));
            reply.send(approve).unwrap();
            handle.join().unwrap()?;
            assert_eq!(fs::read_dir(&folder.0)?.count(), usize::from(approve));
        }
        let dir = fs::read_dir(&folder.0)?.next().unwrap()?.path();
        assert_eq!(fs::read_to_string(dir.join("lib.rs"))?, "fn hello(){}");
        Ok(())
    }
    #[test]
    fn receipt_uses_provider_tokens() {
        let t = Turn {
            usage: json!({"prompt_tokens":102,"completion_tokens":12}),
            ..Default::default()
        };
        assert!(stats("x", &t).contains("вход 102 · выход 12"))
    }
}
