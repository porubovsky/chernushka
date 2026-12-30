use super::*;
use std::io::{BufRead, BufReader, Seek, SeekFrom, Take};

const CLAUDE_TAIL: u64 = 32 << 20;

fn transcript(path: &Path) -> R<fs::File> {
    let file = crate::state::open_regular(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() {
        return fail("Файл сессии недоступен");
    }
    Ok(file)
}

// Claude stores the session ID and working directory on individual events.
// Codex requires session_meta at the beginning, so its reader starts at zero.
fn history_reader(mut file: fs::File, who: &str) -> R<(BufReader<Take<fs::File>>, bool)> {
    let len = file.metadata()?.len();
    if who != "claude" || len <= CLAUDE_TAIL {
        return Ok((BufReader::new(file.take(len)), false));
    }
    // Include one preceding byte: if it's a newline, the very first record
    // in the window is intact. Otherwise discard the fragment without buffering it.
    file.seek(SeekFrom::Start(len - CLAUDE_TAIL - 1))?;
    let mut reader = BufReader::new(file.take(CLAUDE_TAIL + 1));
    reader.skip_until(b'\n')?;
    Ok((reader, true))
}
fn valid(id: &str) -> bool {
    uuid::Uuid::parse_str(id).is_ok()
}
fn sql(query: &str) -> Vec<Value> {
    let db = home().join(".gemini/antigravity-cli/conversation_summaries.db");
    if !db.is_file() {
        return vec![];
    }
    let Some(sqlite) = crate::runner::resolve_program("sqlite3.exe") else {
        return vec![];
    };
    use std::os::windows::process::CommandExt;
    Command::new(sqlite)
        .creation_flags(0x08000000)
        .args(["-readonly", "-json"])
        .arg(db)
        .arg(query)
        .output()
        .ok()
        .and_then(|v| serde_json::from_slice(&v.stdout).ok())
        .unwrap_or_default()
}
fn workspace(uri: &str) -> Option<PathBuf> {
    let mut bytes = uri.strip_prefix("file://")?.bytes();
    let mut path = Vec::new();
    while let Some(b) = bytes.next() {
        if b == b'%' {
            let high = (bytes.next()? as char).to_digit(16)?;
            let low = (bytes.next()? as char).to_digit(16)?;
            path.push((16 * high + low) as u8)
        } else {
            path.push(b)
        }
    }
    let local = String::from_utf8(path).ok()?;
    let local = local.strip_prefix('/').unwrap_or(&local);
    if local.as_bytes().get(1) != Some(&b':') {
        return None;
    }
    let path = PathBuf::from(local);
    if !path.is_absolute() || !path.is_dir() {
        return None;
    }
    path.canonicalize().ok()
}
fn scan(root: &Path, who: &str, j: &Job, out: &mut Vec<Chat>) -> R<()> {
    let mut dirs = vec![root.to_owned()];
    while let Some(dir) = dirs.pop() {
        if !crate::state::plain_dir(&dir) {
            continue;
        }
        let Ok(files) = dir.read_dir() else { continue };
        for f in files.flatten() {
            j.check()?;
            let path = f.path();
            let Ok(kind) = f.file_type() else { continue };
            if kind.is_dir() && (who == "codex" || dir == root) {
                dirs.push(path);
                continue;
            }
            if !kind.is_file() || path.extension().is_none_or(|x| x != "jsonl") {
                continue;
            }
            let Ok(file) = transcript(&path) else {
                continue;
            };
            let mut n = 0;
            let _ = rows(BufReader::new(file.take(2_000_000)), 2_000_000, |line| {
                n += 1;
                if n > 100 {
                    return false;
                }
                let Ok(v) = serde_json::from_slice::<Value>(line) else {
                    return true;
                };
                let (key, meta) = if who == "codex" {
                    if v["type"] != "session_meta" {
                        return true;
                    }
                    if v["payload"]["source"].is_object() {
                        return false;
                    }
                    ("id", &v["payload"])
                } else {
                    if v["isSidechain"] == true {
                        return false;
                    }
                    ("sessionId", &v)
                };
                let sid = s(&meta[key]);
                let wd = Path::new(s(&meta["cwd"]));
                if !valid(sid) || !wd.is_absolute() || !wd.is_dir() {
                    return true;
                }
                let root = wd
                    .canonicalize()
                    .unwrap_or_else(|_| wd.to_owned())
                    .display()
                    .to_string();
                let modified = f
                    .metadata()
                    .ok()
                    .and_then(|x| x.modified().ok())
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_secs())
                    .unwrap_or_default();
                out.push(Chat {
                    id: id(),
                    title: format!("{} · {}", who, short(sid, 8)),
                    native: who.into(),
                    imported: sid.into(),
                    source: path.display().to_string(),
                    root,
                    updated: modified,
                    ..Default::default()
                });
                false
            });
        }
    }
    Ok(())
}
pub fn index(j: &Job, full: bool) -> R<Vec<Chat>> {
    let mut entries = vec![];
    for (env, base, suffix, kind) in [
        ("CODEX_HOME", ".codex", "sessions", "codex"),
        ("CLAUDE_CONFIG_DIR", ".claude", "projects", "claude"),
    ] {
        if !full && kind == "claude" {
            continue;
        }
        let path = std::env::var_os(env)
            .map(PathBuf::from)
            .unwrap_or_else(|| home().join(base))
            .join(suffix);
        scan(&path, kind, j, &mut entries)?;
    }
    let query="SELECT conversation_id, substr(coalesce(nullif(trim(title),''),preview),1,160) title,
                     workspace_uris FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 200";
    for row in sql(query) {
        j.check()?;
        let sid = s(&row["conversation_id"]);
        if !valid(sid) {
            continue;
        }
        let uris =
            serde_json::from_str::<Vec<String>>(s(&row["workspace_uris"])).unwrap_or_default();
        for path in uris.iter().filter_map(|uri| workspace(uri)) {
            entries.push(Chat {
                id: id(),
                root: path.display().to_string(),
                title: s(&row["title"]).into(),
                native: "agy".into(),
                imported: sid.into(),
                ..Default::default()
            })
        }
    }
    if full {
        for folder in ["Chernushka", "Chernushka RS"] {
            let path = crate::state::appdata().join(folder).join("history.json");
            let Ok(b) = read(&path, 96 << 20) else {
                continue;
            };
            let Ok(v) = serde_json::from_slice::<Vec<Value>>(&b) else {
                continue;
            };
            drop(b);
            j.check()?;
            entries.extend(legacy_chats(v, folder));
        }
    }
    entries.sort_by_key(|x| std::cmp::Reverse(x.updated));
    let mut seen = std::collections::HashSet::new();
    entries.retain(|c| {
        (j.p.test_chats || !projects::test_workspace(&c.root))
            && seen.insert((c.root.clone(), c.native.clone(), c.imported.clone()))
    });
    Ok(entries)
}
fn legacy_chats(v: Vec<Value>, folder: &str) -> Vec<Chat> {
    let mut map: HashMap<(String, String), Chat> = HashMap::new();
    let mut resolved = HashMap::<String, String>::new();
    for mut r in v.into_iter().rev() {
        let root = s(&r["folder"]);
        if !Path::new(root).is_absolute() {
            continue;
        }
        let root = resolved.entry(root.into()).or_insert_with(|| {
            Path::new(root)
                .canonicalize()
                .unwrap_or_else(|_| root.into())
                .display()
                .to_string()
        });
        let Some(group) = [
            &r["conversationID"],
            &r["routingTask"]["id"],
            &r["sessionID"],
            &r["id"],
        ]
        .into_iter()
        .map(|value| s(value).trim())
        .find(|k| !k.is_empty())
        else {
            continue;
        };
        let chat = map
            .entry((root.clone(), group.into()))
            .or_insert_with(|| Chat {
                id: id(),
                root: root.clone(),
                native: folder.into(),
                imported: group.into(),
                title: short(s(&r["prompt"]), 72),
                ..Default::default()
            });
        chat.updated = (r["timestamp"].as_f64().unwrap_or(0.) as u64).saturating_add(978307200);
        let mut field = |key: &str| match r[key].take() {
            Value::String(text) => text,
            _ => String::new(),
        };
        chat.turns.push(Turn {
            prompt: field("prompt"),
            answer: field("response"),
            summary: field("thinking"),
            engine: field("engine"),
            model: field("model"),
            time: chat.updated,
            ..Default::default()
        });
    }
    map.into_values().collect()
}
/// Session rollouts may serialize one message at several protocol layers.
/// Higher priority records contain richer phase and display information.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd)]
enum Layer {
    Completion,
    Response,
    Event,
    Item,
}

struct Message<'a> {
    layer: Layer,
    user: bool,
    content: &'a Value,
    phase: &'a str,
    id: &'a str,
}
fn codex_message(row: &Value) -> Option<Message<'_>> {
    let p = &row["payload"];
    let (layer, user, item, content) = match (s(&row["type"]), s(&p["type"])) {
        ("event_msg", "item_completed") => {
            let item = &p["item"];
            let user = match s(&item["type"]) {
                "UserMessage" | "userMessage" | "user_message" => true,
                "AgentMessage" | "agentMessage" | "agent_message" => false,
                _ => return None,
            };
            (
                Layer::Item,
                user,
                item,
                item.get("content").unwrap_or(&item["text"]),
            )
        }
        ("event_msg", "user_message" | "agent_message") => {
            (Layer::Event, p["type"] == "user_message", p, &p["message"])
        }
        ("event_msg", "task_complete" | "turn_complete") => {
            (Layer::Completion, false, p, &p["last_agent_message"])
        }
        ("response_item", "message") => {
            let user = match s(&p["role"]) {
                "user" => true,
                "assistant" if !matches!(s(&p["channel"]), "analysis" | "commentary") => false,
                _ => return None,
            };
            (Layer::Response, user, p, &p["content"])
        }
        _ => return None,
    };
    Some(Message {
        layer,
        user,
        content,
        phase: s(&item["phase"]),
        id: s(&item["id"]),
    })
}
fn message_text(m: &Message<'_>) -> String {
    let mut text = if let Some(value) = m.content.as_str() {
        value.to_owned()
    } else {
        let parts = m.content.as_array().map(Vec::as_slice).unwrap_or_default();
        let text = parts
            .iter()
            .filter(|x| {
                let kind = s(&x["type"]);
                kind.eq_ignore_ascii_case("text")
                    || (m.layer == Layer::Response
                        && kind == if m.user { "input_text" } else { "output_text" })
            })
            .filter_map(|x| x["text"].as_str())
            .collect::<Vec<_>>()
            .join("\n");
        if m.user
            && text.is_empty()
            && parts.iter().any(|x| {
                matches!(
                    s(&x["type"]).to_ascii_lowercase().as_str(),
                    "image" | "input_image" | "local_image"
                )
            })
        {
            "Изображение".into()
        } else {
            text
        }
    };
    // These are runtime context records in old response_item logs, not questions.
    if m.layer == Layer::Response
        && m.user
        && [
            "<environment_context>",
            "<user_instructions>",
            "# AGENTS.md instructions for ",
            "<turn_aborted>",
            "<subagent_notification>",
            "<collaboration_mode>",
            "<skill>",
        ]
        .iter()
        .any(|prefix| text.trim_start().starts_with(*prefix))
    {
        text.clear()
    }
    short(&text, 128000)
}

// Preserve examples in fenced code while turning actual question replies into
// visible prompts. A truncated envelope must never expose its internal fields.
fn visible_prompts(text: &str) -> Vec<String> {
    const OPEN: &str = "<send_user_message_question_reply>";
    const CLOSE: &str = "</send_user_message_question_reply>";
    if !text.contains(OPEN) {
        return vec![text.into()];
    }
    fn flush(buffer: &mut String, out: &mut Vec<String>) {
        let t = buffer.trim_matches(['\n', '\r']);
        if !t.trim().is_empty() {
            out.push(t.into())
        }
        buffer.clear()
    }
    let mut out = vec![];
    let mut buffer = String::new();
    let (mut inside, mut fenced) = (false, false);
    for line in text.split_inclusive('\n') {
        if !inside && line.trim_start().starts_with("```") {
            fenced = !fenced
        }
        let mut rest = line;
        while !fenced {
            let Some((before, after)) = rest.split_once(if inside { CLOSE } else { OPEN }) else {
                break;
            };
            buffer.push_str(before);
            if inside {
                if let Ok(rows) = serde_json::from_str::<Vec<Value>>(&buffer) {
                    for row in rows {
                        let (q, a) = (s(&row["question"]), s(&row["answer"]));
                        if !a.is_empty() {
                            out.push(if q.is_empty() {
                                a.into()
                            } else {
                                format!("{q}\n\n{a}")
                            })
                        }
                    }
                }
                buffer.clear();
            } else {
                flush(&mut buffer, &mut out)
            }
            inside = !inside;
            rest = after;
        }
        buffer.push_str(rest)
    }
    if !inside {
        flush(&mut buffer, &mut out)
    }
    out
}

#[derive(Default)]
struct Rollout {
    question: String,
    question_layers: u8,
    answer_rank: Option<(bool, Layer)>,
    last_id: Option<(Layer, String)>,
}

fn trim_history(turns: &mut Vec<Turn>, budget: &mut usize) {
    while (turns.len() > 150 || *budget > 16 << 20) && turns.len() > 1 {
        let old = turns.remove(0);
        *budget = budget.saturating_sub(old.answer.len() + old.prompt.len())
    }
}
#[path = "codex_read.rs"]
mod codex_read;

pub fn restore_with_cli(chat: Chat, j: &Job) -> R<Chat> {
    j.check()?;
    let chat = restore_inner(chat, Some(j))?;
    j.check()?;
    // Only a verified session_meta can reach this branch. Missing or
    // mismatched transcripts must never trigger the CLI.
    if chat.native == "codex" && chat.turns.is_empty() {
        codex_read::read_thread(chat, j)
    } else {
        Ok(chat)
    }
}

#[cfg(test)]
fn restore(chat: Chat) -> R<Chat> {
    restore_inner(chat, None)
}

fn restore_inner(mut chat: Chat, job: Option<&Job>) -> R<Chat> {
    if !chat.turns.is_empty() {
        return Ok(chat);
    }
    if !valid(&chat.imported) {
        return fail("Неверный ID");
    }
    if chat.native == "agy" {
        let query = format!(
            "SELECT substr(user_body,1,2000) AS user,substr(agent_body,1,5000) AS agent
                           FROM conversations_fts WHERE conversation_id='{}'
                           ORDER BY CAST(chunk_index AS INTEGER) DESC LIMIT 5",
            chat.imported
        );
        for row in sql(&query).into_iter().rev() {
            chat.turns.push(Turn {
                prompt: s(&row["user"]).into(),
                answer: s(&row["agent"]).into(),
                engine: "Antigravity".into(),
                session: chat.imported.clone(),
                route: "agy|agy||false".into(),
                ..Default::default()
            })
        }
        return Ok(chat);
    }
    let file = transcript(Path::new(&chat.source))?;
    let (reader, truncated) = history_reader(file, &chat.native)?;
    let mut verified = false;
    let mut budget = 0;
    let mut rollout = Rollout::default();
    rows(reader, 4 << 20, |line| {
        if job.is_some_and(|j| j.check().is_err()) {
            return false;
        }
        let Ok(v) = serde_json::from_slice::<Value>(line) else {
            return true;
        };
        let payload = &v["payload"];
        let message = if chat.native == "codex" {
            if v["type"] == "session_meta" {
                verified = !payload["source"].is_object()
                    && payload["id"] == chat.imported
                    && Path::new(s(&payload["cwd"])).canonicalize().ok().as_deref()
                        == Some(Path::new(&chat.root));
                return verified;
            }
            if !verified {
                return true;
            }
            let item = &payload["item"];
            if v["type"] == "event_msg"
                && payload["type"] == "item_completed"
                && item["type"] == "Reasoning"
            {
                if let Some(t) = chat.turns.last_mut() {
                    t.summary = short(
                        &item["summary"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .map(s)
                            .collect::<Vec<_>>()
                            .join("\n"),
                        8192,
                    )
                }
                return true;
            }
            let Some(message) = codex_message(&v) else {
                return true;
            };
            if !message.id.is_empty() {
                if rollout
                    .last_id
                    .as_ref()
                    .is_some_and(|(layer, id)| *layer == message.layer && id == message.id)
                {
                    return true;
                }
                rollout.last_id = Some((message.layer, message.id.into()))
            }
            message
        } else {
            if v["sessionId"] != chat.imported
                || v["isSidechain"] == true
                || Path::new(s(&v["cwd"])).canonicalize().ok().as_deref()
                    != Some(Path::new(&chat.root))
            {
                return true;
            }
            if !matches!(s(&v["message"]["role"]), "user" | "assistant") {
                return true;
            }
            verified = true;
            Message {
                layer: Layer::Item,
                user: v["message"]["role"] == "user",
                content: &v["message"]["content"],
                phase: "",
                id: "",
            }
        };
        if matches!(message.phase, "commentary" | "analysis") {
            return true;
        }
        let text = message_text(&message);
        if text.trim().is_empty() {
            return true;
        }
        if message.user {
            let prompts = if chat.native == "codex" {
                let mask = 1u8 << (message.layer as u8);
                // A mirror is only eligible within this question, before its
                // answer. Identical prompts in successive turns are legitimate.
                if rollout.answer_rank.is_none()
                    && rollout.question.trim() == text.trim()
                    && rollout.question_layers & mask == 0
                {
                    rollout.question_layers |= mask;
                    return true;
                }
                let prompts = visible_prompts(&text);
                if prompts.is_empty() {
                    return true;
                }
                rollout.question = text;
                rollout.question_layers = mask;
                rollout.answer_rank = None;
                prompts
            } else {
                vec![text]
            };
            for prompt in prompts {
                budget += prompt.len();
                chat.turns.push(Turn {
                    prompt,
                    engine: chat.native.clone(),
                    session: chat.imported.clone(),
                    route: if chat.native == "claude" {
                        "claude|claude|sonnet|false"
                    } else {
                        "codex|codex||false"
                    }
                    .into(),
                    ..Default::default()
                });
                trim_history(&mut chat.turns, &mut budget);
            }
        } else if let Some(t) = chat.turns.last_mut() {
            if chat.native == "codex" {
                let rank = (message.phase == "final_answer", message.layer);
                if rollout.answer_rank.is_some_and(|prev| prev > rank) {
                    return true;
                }
                if rollout.answer_rank != Some(rank) {
                    budget -= t.answer.len();
                    t.answer.clear();
                    rollout.answer_rank = Some(rank);
                } else if t.answer == text {
                    return true;
                }
            }
            let previous = t.answer.len();
            if previous < 512000 {
                if previous > 0 {
                    t.answer.push('\n')
                }
                t.answer.push_str(&text);
                budget += t.answer.len() - previous;
            }
            trim_history(&mut chat.turns, &mut budget);
        }
        true
    })?;
    if let Some(j) = job {
        j.check()?;
    }
    if truncated && chat.turns.is_empty() {
        return fail("В последних 32 МиБ журнала нет полных запросов этой сессии Claude Code");
    }
    if !verified {
        return fail("Папка сессии не совпадает");
    }
    if let Some(t) = chat.turns.first() {
        chat.title = short(&t.prompt, 68)
    }
    Ok(chat)
}
#[cfg(test)]
mod tests {
    use super::*;
    fn restore_lines(native: &str, sid: &str, root: &Path, lines: &[Value]) -> R<Chat> {
        let file = root.join("sample.jsonl");
        fs::write(
            &file,
            lines
                .iter()
                .map(Value::to_string)
                .collect::<Vec<_>>()
                .join("\n"),
        )?;
        restore(Chat {
            root: root.display().to_string(),
            source: file.display().to_string(),
            imported: sid.into(),
            native: native.into(),
            ..Default::default()
        })
    }
    #[test]
    fn legacy_routing_groups_sessions_unless_conversation_is_explicit() {
        let root = std::env::temp_dir().join("routing-fixture");
        let task = id();
        let other = id();
        let rows = vec![
            json!({"folder":root,"conversationID":other,"routingTask":{"id":task},"prompt":"3"}),
            json!({"folder":root,"sessionID":id(),"routingTask":{"id":task},"prompt":"2"}),
            json!({"folder":root,"sessionID":id(),"routingTask":{"id":task},"prompt":"1"}),
        ];
        let chats = legacy_chats(rows, "Chernushka");
        assert_eq!(chats.len(), 2);
        let chat = chats.iter().find(|c| c.imported == task).unwrap();
        assert_eq!(chat.turns.len(), 2);
        assert_eq!(chat.turns[0].prompt, "1");
        assert_eq!(chat.turns[1].prompt, "2");
        assert!(chats.iter().any(|c| c.imported == other));
    }
    #[test]
    fn legacy_conversation_key_includes_project() {
        let rows = json!([
 {"folder":"C:/fixture/a/app","conversationID":"same","prompt":"2","timestamp":2},
 {"folder":"C:/fixture/b/app","conversationID":"same","prompt":"other","timestamp":1},
 {"folder":"C:/fixture/a/app","sessionID":"same","prompt":"1","timestamp":1}]);
        let chats = legacy_chats(rows.as_array().unwrap().clone(), "Chernushka");
        assert_eq!(chats.len(), 2);
        let c = chats.iter().find(|c| c.root == "C:/fixture/a/app").unwrap();
        assert_eq!(c.turns.len(), 2);
        assert_eq!(c.turns[0].prompt, "1");
        assert_eq!(c.turns[1].prompt, "2");
    }
    #[test]
    fn codex_requires_matching_metadata() -> R<()> {
        let tmp = Fixture::create();
        let sid = id();
        let record = |kind: &str, text: &str, phase: &str| json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":kind,"content":[{"type":"Text","text":text}],"phase":phase}}});
        let lines = [
            json!({"type":"session_meta","payload":{"cwd":tmp.0,"id":sid}}),
            record("UserMessage", "вопрос", ""),
            record("AgentMessage", "прогресс", "commentary"),
            record("AgentMessage", "ответ", "final_answer"),
        ];
        let c = restore_lines("codex", &sid, &tmp.0, &lines)?;
        assert_eq!(c.turns.len(), 1);
        assert_eq!(c.turns[0].answer, "ответ");
        assert!(restore_lines("codex", &id(), &tmp.0, &lines).is_err());
        Ok(())
    }
    #[test]
    fn claude_ignores_sidechains_and_other_roots() -> R<()> {
        let tmp = Fixture::create();
        let sid = id();
        let record = |cwd: &Path, role: &str, text: &str, child: bool| json!({"sessionId":sid,"cwd":cwd,"isSidechain":child,"message":{"role":role,"content":[{"type":"text","text":text}]}});
        let c = restore_lines(
            "claude",
            &sid,
            &tmp.0,
            &[
                record(&tmp.0, "user", "question", false),
                record(Path::new("/"), "assistant", "foreign", false),
                record(&tmp.0, "assistant", "child", true),
                record(&tmp.0, "system", "irrelevant", false),
                record(&tmp.0, "assistant", "answer", false),
            ],
        )?;
        assert_eq!(c.turns.len(), 1);
        assert_eq!(c.turns[0].answer, "answer");
        let mut conn = Store::default()
            .connections
            .into_iter()
            .find(|c| c.id == "claude")
            .unwrap();
        assert_eq!(c.context(&conn, "continue", true).0, sid);
        conn.id = id();
        assert_eq!(c.context(&conn, "continue", true).0, "");
        Ok(())
    }

    #[test]
    fn claude_tail_respects_exact_record_boundaries() -> R<()> {
        let tmp = Fixture::create();
        let path = tmp.0.join("boundary.jsonl");
        for (prefix, expected) in [(b'\n', "first\n"), (b'x', "second\n")] {
            let mut f = fs::File::create(&path)?;
            f.write_all(&[prefix])?;
            f.write_all(b"first\nsecond\n")?;
            f.set_len(CLAUDE_TAIL + 1)?;
            drop(f);
            let (mut reader, truncated) = history_reader(transcript(&path)?, "claude")?;
            assert!(truncated);
            let mut line = String::new();
            reader.read_line(&mut line)?;
            assert_eq!(line, expected);
        }
        Ok(())
    }

    #[test]
    fn claude_indexes_large_file_and_restores_only_verified_tail() -> R<()> {
        let tmp = Fixture::create();
        let sid = id();
        let path = tmp.0.join("large.jsonl");
        let record = |session: &str, role: &str, text: &str| json!({"sessionId":session,"cwd":tmp.0,"message":{"role":role,"content":text}});
        let mut f = fs::File::create(&path)?;
        writeln!(f, "{}", record(&sid, "user", "old"))?;
        // A sparse, oversized event crossing the window boundary.
        f.seek(SeekFrom::Start(CLAUDE_TAIL * 3))?;
        writeln!(f)?;
        writeln!(f, "{}", record(&sid, "assistant", "orphan"))?;
        writeln!(f, "{}", record(&sid, "user", "вопрос"))?;
        writeln!(f, "{}", record(&id(), "assistant", "foreign"))?;
        write!(f, "{}", record(&sid, "assistant", "ответ"))?;
        drop(f);
        let mut indexed = vec![];
        scan(&tmp.0, "claude", &scan_job(&tmp.0), &mut indexed)?;
        assert_eq!(indexed.len(), 1);
        let c = restore(indexed.pop().unwrap())?;
        assert_eq!(c.turns.len(), 1);
        assert_eq!(c.turns[0].prompt, "вопрос");
        assert_eq!(c.turns[0].answer, "ответ");
        Ok(())
    }

    fn scan_job(root: &Path) -> Job {
        Job {
            root: root.to_owned(),
            c: Connection::default(),
            p: Prefs::default(),
            tx: std::sync::mpsc::channel().0,
            stop: Arc::new(AtomicBool::new(false)),
            start: Instant::now(),
            helper: false,
        }
    }

    #[test]
    fn scan_nested_sessions_skips_subagents_and_links() -> R<()> {
        let tmp = Fixture::create();
        let base = tmp.0.join("Codex/2026-12-28");
        let project = base.join("new-chat-7");
        fs::create_dir_all(&project)?;
        let sid = id();
        let meta = |source: Value| {
            json!({"type":"session_meta","payload":{"cwd":project,"id":sid,"source":source}})
                .to_string()
        };
        let path = base.join("rollout.jsonl");
        fs::write(&path, meta(json!("cli")))?;
        fs::write(base.join("child.jsonl"), meta(json!({"subagent":"test"})))?;
        let _ = std::os::windows::fs::symlink_file(&path, base.join("copy.jsonl"));
        let job = scan_job(&tmp.0);
        let mut results = vec![];
        scan(&tmp.0, "codex", &job, &mut results)?;
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].root, project.to_str().unwrap());
        assert_eq!(results[0].imported, sid);
        assert!(projects::codex(&results[0].root));
        job.stop.store(true, Ordering::Relaxed);
        assert!(scan(&tmp.0, "codex", &job, &mut results).is_err());
        Ok(())
    }

    fn codex_fixture(records: &[Value]) -> R<Chat> {
        let tmp = Fixture::create();
        let sid = id();
        let mut lines = vec![json!({"type":"session_meta","payload":{"cwd":tmp.0,"id":sid}})];
        lines.extend_from_slice(records);
        restore_lines("codex", &sid, &tmp.0, &lines)
    }
    fn event(kind: &str, text: &str) -> Value {
        json!({"type":"event_msg","payload":{"type":kind,"message":text}})
    }
    fn response(role: &str, text: &str) -> Value {
        let kind = if role == "user" {
            "input_text"
        } else {
            "output_text"
        };
        json!({"type":"response_item","payload":{"type":"message","role":role,"content":[{"type":kind,"text":text}]}})
    }
    #[test]
    fn codex_legacy_event_messages_without_items() -> R<()> {
        let c = codex_fixture(&[
            event("user_message", "первый"),
            event("agent_message", "ответ"),
            json!({"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"ответ"}}),
            event("user_message", "второй"),
            json!({"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"результат"}}),
        ])?;
        assert_eq!(c.turns.len(), 2);
        assert_eq!(c.turns[0].answer, "ответ");
        assert_eq!(c.turns[1].answer, "результат");
        Ok(())
    }
    #[test]
    fn codex_response_only_skips_internal_messages() -> R<()> {
        let c = codex_fixture(&[
            response(
                "user",
                "<environment_context>metadata</environment_context>",
            ),
            response("user", "# AGENTS.md instructions for /fixture"),
            response("user", "видимый вопрос"),
            response("developer", "rules"),
            response("system", "hidden"),
            json!({"type":"response_item","payload":{"type":"message","role":"assistant","channel":"analysis","content":"hidden"}}),
            json!({"type":"response_item","payload":{"type":"reasoning","encrypted_content":"hidden"}}),
            json!({"type":"response_item","payload":{"type":"function_call_output","output":"hidden"}}),
            response("assistant", "видимый ответ"),
        ])?;
        assert_eq!(c.turns.len(), 1);
        assert_eq!(c.turns[0].prompt, "видимый вопрос");
        assert_eq!(c.turns[0].answer, "видимый ответ");
        assert!(c.turns[0].summary.is_empty());
        Ok(())
    }
    #[test]
    fn codex_deduplicates_mirrors_but_preserves_repeated_turns() -> R<()> {
        let item = |kind: &str, text: &str, phase: &str| json!({"type":"event_msg","payload":{"type":"item_completed","item":{"type":kind,"content":[{"type":"Text","text":text}],"phase":phase}}});
        let c = codex_fixture(&[
            response("user", "повтор"),
            item("UserMessage", "повтор", ""),
            event("user_message", "повтор"),
            response("assistant", "ранний ответ"),
            event("agent_message", "прогресс"),
            item("AgentMessage", "готово", "final_answer"),
            event("agent_message", "готово"),
            response("assistant", "готово"),
            event("user_message", "повтор"),
            response("user", "повтор"),
            response("assistant", "готово"),
            event("agent_message", "готово"),
        ])?;
        assert_eq!(c.turns.len(), 2);
        assert!(c
            .turns
            .iter()
            .all(|t| t.prompt == "повтор" && t.answer == "готово"));
        Ok(())
    }
    #[test]
    fn codex_structured_replies_preserve_examples() {
        let reply = r#"<send_user_message_question_reply>[{"questionItemId":"internal","question":"Продолжить?","answer":"Да"}]</send_user_message_question_reply>"#;
        assert_eq!(
            visible_prompts(&format!("До{reply}{reply}После")),
            ["До", "Продолжить?\n\nДа", "Продолжить?\n\nДа", "После"]
        );
        assert_eq!(
            visible_prompts("До\n<send_user_message_question_reply>\n[broken"),
            ["До"]
        );
        let example = format!("```\n{reply}\n```");
        assert_eq!(visible_prompts(&example), [example]);
    }
}
