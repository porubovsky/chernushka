//! Read a local thread with Codex CLI. No account keys, resume or turn RPC.
use super::*;

pub(super) fn read_thread(mut chat: Chat, job: &Job) -> R<Chat> {
    if job.c.protocol != "codex" || job.c.id != "codex" || job.helper {
        return fail("Для восстановления нужен Codex CLI");
    }
    let exe = if job.c.executable.is_empty() {
        "codex"
    } else {
        job.c.executable.as_str()
    };
    if exe != "codex" && !Path::new(exe).is_absolute() {
        return fail("Укажите полный путь Codex CLI");
    }
    let mut j = job.clone();
    j.p.timeout = match j.p.timeout {
        0 => 20,
        n => n.min(20),
    };
    j.progress("Нет сообщений в JSONL. Читаю локальную историю через Codex CLI");
    let mut cmd = command(exe, &j.root);
    cmd.args(["app-server", "-c", r#"model_provider="openai""#]);
    let init = json!({"id":1,"method":"initialize","params":{"clientInfo":{"name":"chernushka","title":"Chernushka","version":env!("CARGO_PKG_VERSION")},"capabilities":{"experimentalApi":false}}});
    let read = json!({"id":2,"method":"thread/read","params":{"threadId":chat.imported,"includeTurns":true}});
    let mut initialized = false;
    let mut done = false;
    process(
        &j,
        cmd,
        format!("{init}\n").into_bytes(),
        true,
        32 << 20,
        |line, stdin| {
            if done || line.is_empty() {
                return Ok(());
            }
            let v: Value = serde_json::from_slice(line)?;
            if v["id"].is_null() {
                return Ok(());
            }
            if !v["method"].is_null() || !v["error"].is_null() {
                return fail("Codex CLI не смог прочитать локальный диалог");
            }
            if !initialized && v["id"] == 1 && v["result"].is_object() {
                let w = stdin.as_mut().ok_or("Codex закрыл канал")?;
                writeln!(w, "{}\n{read}", json!({"method":"initialized"}))?;
                initialized = true;
            } else if initialized && v["id"] == 2 {
                extract(&mut chat, &v["result"]["thread"])?;
                done = true;
                stdin.take();
            } else {
                return fail("Неожиданный ответ Codex CLI");
            }
            Ok(())
        },
    )?;
    j.check()?;
    if !done || chat.turns.is_empty() {
        return fail("В сессии Codex нет доступных сообщений");
    }
    chat.title = short(&chat.turns[0].prompt, 68);
    Ok(chat)
}

fn extract(chat: &mut Chat, thread: &Value) -> R<()> {
    let cwd = Path::new(s(&thread["cwd"]));
    if thread["id"] != chat.imported
        || !cwd.is_absolute()
        || !cwd.is_dir()
        || cwd.canonicalize()? != Path::new(&chat.root)
        || thread["source"].get("subAgent").is_some()
        || thread["source"].get("subagent").is_some()
    {
        return fail("Codex вернул другую сессию или папку");
    }
    if !thread["path"].is_null() {
        let path = Path::new(s(&thread["path"]));
        if !path.is_absolute() || path.canonicalize()? != Path::new(&chat.source).canonicalize()? {
            return fail("Файл сессии Codex не совпадает");
        }
    }
    let turns = thread["turns"].as_array().ok_or("Нет истории Codex")?;
    let mut budget = 0;
    for turn in turns.iter().skip(turns.len().saturating_sub(5)) {
        let Some(items) = turn["items"].as_array() else {
            continue;
        };
        let mut prompts = vec![];
        let mut answer = String::new();
        let mut summary = String::new();
        let mut final_seen = false;
        for item in items {
            match s(&item["type"]) {
                "userMessage" => {
                    let text = message_text(&Message {
                        layer: Layer::Response,
                        user: true,
                        content: &item["content"],
                        phase: "",
                        id: "",
                    });
                    prompts.extend(
                        visible_prompts(&text)
                            .into_iter()
                            .filter(|t| !t.trim().is_empty()),
                    );
                }
                "agentMessage" => {
                    let text = s(&item["text"]);
                    let phase = s(&item["phase"]);
                    if text.trim().is_empty() || !matches!(phase, "" | "final_answer") {
                        continue;
                    }
                    if phase == "final_answer" && !final_seen {
                        answer.clear();
                        final_seen = true
                    }
                    if (!final_seen || phase == "final_answer") && answer.len() < 512000 {
                        if !answer.is_empty() {
                            answer.push_str("\n\n")
                        }
                        answer.push_str(&short(text, 128000));
                    }
                }
                "reasoning" => {
                    for text in item["summary"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                    {
                        if summary.len() >= 8192 {
                            break;
                        }
                        if !summary.is_empty() {
                            summary.push('\n')
                        }
                        summary.push_str(&short(text, 8192))
                    }
                }
                _ => {}
            }
        }
        if prompts.is_empty() {
            continue;
        }
        for prompt in prompts {
            budget += prompt.len();
            chat.turns.push(Turn {
                prompt,
                engine: "codex".into(),
                session: chat.imported.clone(),
                route: "codex|codex||false".into(),
                ..Default::default()
            });
            trim_history(&mut chat.turns, &mut budget);
        }
        if let Some(t) = chat.turns.last_mut() {
            budget += answer.len();
            t.answer = answer;
            t.summary = short(&summary, 8192);
            trim_history(&mut chat.turns, &mut budget);
        }
    }
    Ok(())
}
#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn read_only_fallback_after_verified_empty_rollout() -> R<()> {
        let tmp = Fixture::create();
        let sid = id();
        let src = tmp.0.join("rollout.jsonl");
        let meta = json!({"type":"session_meta","payload":{"cwd":tmp.0,"id":sid}});
        fs::write(&src, meta.to_string())?;
        let chat = Chat {
            root: tmp.0.display().to_string(),
            source: src.display().to_string(),
            native: "codex".into(),
            imported: sid.clone(),
            ..Default::default()
        };
        let exe = tmp.0.join("stub");
        fs::write(
            &exe,
            r#"#!/bin/sh
set -eu
test "$1" = app-server
touch called
read -r init
echo "$init" | grep -q '"method":"initialize"'
echo '{"id":1,"result":{}}'
read -r ready
echo "$ready" | grep -q '"method":"initialized"'
read -r req
echo "$req" | grep -q '"method":"thread/read"'
echo "$req" | grep -q '"includeTurns":true'
cat reply
if read -r extra; then exit 1; fi
"#,
        )?;
        fs::set_permissions(&exe, fs::Permissions::from_mode(0o700))?;
        let job = Job {
            root: tmp.0.clone(),
            c: Connection {
                id: "codex".into(),
                protocol: "codex".into(),
                executable: exe.display().to_string(),
                ..Default::default()
            },
            p: Prefs {
                timeout: 5,
                ..Default::default()
            },
            tx: std::sync::mpsc::channel().0,
            stop: Arc::default(),
            start: Instant::now(),
            helper: false,
        };
        let mut bad = chat.clone();
        bad.imported = id();
        assert!(restore_with_cli(bad, &job).is_err());
        assert!(!tmp.0.join("called").exists());
        let reply = json!({"id":2,"result":{"thread":{"id":sid,"cwd":tmp.0,"path":src,"turns":[{"items":[
            {"type":"userMessage","content":[{"type":"text","text":"<environment_context>secret"}]},
            {"type":"userMessage","content":[{"type":"text","text":"hello"}]},
            {"type":"commandExecution","text":"secret"},
            {"type":"agentMessage","phase":"commentary","text":"secret"},
            {"type":"agentMessage","text":"draft"},
            {"type":"reasoning","summary":["brief"],"content":["secret"]},
            {"type":"agentMessage","phase":"final_answer","text":"ok"}
        ]}]}}});
        fs::write(tmp.0.join("reply"), format!("{reply}\n"))?;
        let restored = restore_with_cli(chat, &job)?;
        assert_eq!(restored.turns.len(), 1);
        assert_eq!(restored.turns[0].prompt, "hello");
        assert_eq!(restored.turns[0].answer, "ok");
        assert_eq!(restored.turns[0].summary, "brief");
        assert_eq!(restored.turns[0].session, sid);
        Ok(())
    }
    #[test]
    fn cli_rejects_mismatched_metadata_and_keeps_five_turns() -> R<()> {
        let tmp = Fixture::create();
        let mut c = Chat {
            root: tmp.0.display().to_string(),
            imported: id(),
            ..Default::default()
        };
        for response in [
            json!({"cwd":tmp.0,"id":id(),"turns":[]}),
            json!({"cwd":"/","id":c.imported,"turns":[]}),
        ] {
            assert!(extract(&mut c, &response).is_err())
        }
        let turns:Vec<_>=(0..8).map(|i|json!({"items":[{"type":"userMessage","content":[{"type":"text","text":format!("q{i}")}]}]})).collect();
        let v = json!({"cwd":tmp.0,"id":c.imported,"turns":turns});
        extract(&mut c, &v)?;
        assert_eq!(c.turns.len(), 5);
        assert_eq!(c.turns[0].prompt, "q3");
        Ok(())
    }
}
