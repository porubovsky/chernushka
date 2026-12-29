use super::*;
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use hmac::{Hmac, Mac};
use sha2::Sha256;
use std::collections::{BTreeMap, HashSet};
pub fn envelope(q: &Value, key: &str, device: &str) -> R<Value> {
    if key.len() < 32 {
        return fail("Ключ Gateway короче 32 символов");
    }
    let body = B64.encode(serde_json::to_vec(q)?);
    let nonce = id().replace('-', "");
    let ts = now();
    let mut mac = Hmac::<Sha256>::new_from_slice(key.as_bytes())?;
    mac.update(format!("{ts}.{nonce}.{body}").as_bytes());
    Ok(
        json!({"ts":ts,"nonce":nonce,"body":body,"id":if device.is_empty(){"default"}else{device},"sig":B64.encode(mac.finalize().into_bytes())}),
    )
}
pub fn endpoint(url: &str) -> bool {
    if url.len() > 8192
        || url.chars().any(|c| c.is_control() || c.is_whitespace())
        || url.contains(['@', '\\', '#'])
    {
        return false;
    }
    let Some((scheme, rest)) = url.split_once("://") else {
        return false;
    };
    let authority = rest.split(['/', '?']).next().unwrap_or_default();
    let (host, port) = if authority.starts_with('[') {
        let Some((ip, tail)) = authority.split_once(']') else {
            return false;
        };
        if ip[1..].parse::<std::net::Ipv6Addr>().is_err() {
            return false;
        }
        (&authority[..ip.len() + 1], tail)
    } else {
        authority.split_at(authority.find(':').unwrap_or(authority.len()))
    };
    if !port.is_empty()
        && !port.strip_prefix(':').is_some_and(|p| {
            p.bytes().all(|b| b.is_ascii_digit()) && p.parse::<u16>().is_ok_and(|n| n > 0)
        })
    {
        return false;
    }
    if scheme == "http" {
        return matches!(host, "localhost" | "127.0.0.1" | "[::1]");
    }
    scheme == "https"
        && (host.starts_with('[')
            || host.len() <= 253
                && host.split('.').all(|label| {
                    !label.is_empty()
                        && label.len() <= 63
                        && !label.starts_with('-')
                        && !label.ends_with('-')
                        && label
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
                }))
}
#[derive(Default)]
pub struct Stream {
    anth: bool,
    started: bool,
    active: Option<usize>,
    blocks: BTreeMap<usize, Value>,
    args: BTreeMap<usize, String>,
    text: String,
    finish: String,
    ended: bool,
    usage: Value,
    summary: String,
}
fn add(a: &mut Value, b: &Value) {
    if let Some(part) = b.as_str() {
        if let Value::String(t) = a {
            t.push_str(part)
        } else {
            *a = part.into()
        }
    }
}
impl Stream {
    pub fn event(&mut self, v: Value) -> R<()> {
        if self.ended || !v.is_object() || !v["error"].is_null() || v["type"] == "error" {
            return fail("Ошибка потока");
        }
        if let Some(usage) = v["usage"].as_object() {
            if !self.usage.is_object() {
                self.usage = json!({})
            }
            for (k, x) in usage {
                self.usage[k] = x.clone()
            }
        }
        let delta = &v["delta"];
        if self.anth {
            let i = if s(&v["type"]).starts_with("content_block_") {
                v["index"].as_u64().ok_or("Нет индекса блока")? as usize
            } else {
                0
            };
            if !self.started && !matches!(s(&v["type"]), "message_start" | "ping") {
                return fail("Нет начала сообщения");
            }
            match s(&v["type"]) {
                "message_start" => {
                    if self.started {
                        return fail("Повтор начала сообщения");
                    }
                    self.started = true;
                    self.usage = v["message"]["usage"].clone()
                }
                "content_block_start" => {
                    let b = v["content_block"].clone();
                    if !b["type"].is_string()
                        || self.active.is_some()
                        || i != self.blocks.len()
                        || !self.finish.is_empty()
                    {
                        return fail("Нарушена последовательность блоков");
                    }
                    self.active = Some(i);
                    if b["type"] == "text" {
                        self.text += s(&b["text"])
                    }
                    self.blocks.insert(i, b);
                }
                "content_block_delta" => {
                    if self.active != Some(i) {
                        return fail("Неверный индекс блока");
                    }
                    let b = self.blocks.get_mut(&i).ok_or("Пропущен блок")?;
                    match s(&delta["type"]) {
                        "text_delta" if b["type"] == "text" => {
                            self.text += delta["text"].as_str().ok_or("Ошибка текста")?;
                            add(&mut b["text"], &delta["text"])
                        }
                        "input_json_delta"
                            if matches!(s(&b["type"]), "tool_use" | "server_tool_use") =>
                        {
                            self.args.entry(i).or_default().push_str(
                                delta["partial_json"].as_str().ok_or("Ошибка аргументов")?,
                            )
                        }
                        "signature_delta" if b["type"] == "thinking" => {
                            add(&mut b["signature"], &delta["signature"])
                        }
                        "thinking_delta" if b["type"] == "thinking" => {
                            add(&mut b["thinking"], &delta["thinking"])
                        }
                        "text_delta" | "input_json_delta" | "signature_delta"
                        | "thinking_delta" => return fail("Тип фрагмента не совпадает с блоком"),
                        _ => {}
                    }
                }
                "content_block_stop" => {
                    if self.active.take() != Some(i) {
                        return fail("Неожиданный конец блока");
                    }
                }
                "message_delta" => {
                    if self.active.is_some() || !self.finish.is_empty() {
                        return fail("Нарушен порядок завершения");
                    }
                    self.finish = s(&delta["stop_reason"]).into()
                }
                "message_stop" => {
                    if self.active.is_some() || self.finish.is_empty() {
                        return fail("Незавершённое сообщение");
                    }
                    self.ended = true
                }
                _ => {}
            }
        } else {
            for choice in v["choices"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|x| x["index"].as_u64().unwrap_or(0) == 0)
            {
                if !self.finish.is_empty() {
                    return fail("Лишний фрагмент после завершения");
                }
                let d = &choice["delta"];
                self.text += s(&d["content"]);
                self.summary += s(&d["reasoning_summary"]);
                for call in d["tool_calls"].as_array().into_iter().flatten() {
                    let i = call["index"].as_u64().ok_or("Нет индекса инструмента")? as usize;
                    let b = self
                        .blocks
                        .entry(i)
                        .or_insert_with(|| json!({"type":"function","function":{}}));
                    for k in [
                        "id",
                        "type",
                        "extra_content",
                        "signature",
                        "thought_signature",
                    ] {
                        if !call[k].is_null() {
                            if k == "id" && !b[k].is_null() && b[k] != call[k] {
                                return fail("ID инструмента изменён");
                            }
                            b[k] = call[k].clone()
                        }
                    }
                    for k in ["name", "arguments"] {
                        add(&mut b["function"][k], &call["function"][k])
                    }
                }
                if let Some(reason) = choice["finish_reason"].as_str() {
                    self.finish = reason.into()
                }
            }
        }
        self.summary += s(&v["thought_summary"]);
        Ok(())
    }
    pub fn finish(mut self) -> R<Value> {
        if self.finish.is_empty() || self.anth && !self.ended {
            return fail("Поток прерван до завершения");
        }
        for (i, s) in self.args {
            if !s.is_empty() {
                self.blocks.get_mut(&i).ok_or("Блок отсутствует")?["input"] =
                    serde_json::from_str(&s)?
            }
        }
        if self.blocks.keys().copied().ne(0..self.blocks.len()) {
            return fail("Пропущен фрагмент ответа");
        }
        let blocks = self.blocks.into_values().collect::<Vec<_>>();
        Ok(if self.anth {
            json!({"content":blocks,"usage":self.usage,"stop_reason":self.finish,"thought_summary":self.summary})
        } else {
            json!({"choices":[{"message":{"role":"assistant","content":self.text,"tool_calls":blocks},"finish_reason":self.finish}],"usage":self.usage,"thought_summary":self.summary})
        })
    }
}
struct Scratch(PathBuf);
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}
pub(crate) fn http(
    j: &Job,
    url: &str,
    key: &str,
    body: Option<Vec<u8>>,
    mime: &str,
    google: bool,
    previous: &str,
) -> R<Value> {
    if !endpoint(url) || key.chars().any(char::is_control) {
        return fail("Проверьте адрес сервера и формат ключа");
    }
    let anth = j.c.protocol == "anthropic";
    let gateway = j.c.protocol == "gateway";
    let mut cmd = command("/usr/bin/curl", &j.root);
    cmd.args([
        "-q",
        "--globoff",
        "--no-buffer",
        "--silent",
        "--show-error",
        "--fail-with-body",
        "--connect-timeout",
        "20",
        "--max-time",
        "240",
        "--url",
        url,
        "--header",
        "@-",
    ]);
    if url.starts_with("http://") {
        cmd.args(["--noproxy", "*"]);
    }
    let mut headers = format!("Content-Type: {mime}\n");
    if gateway {
        cmd.args(["--location", "--max-redirs", "3", "--proto-redir", "=https"]);
    } else if !key.is_empty() {
        if google {
            headers += &format!("x-goog-api-key: {key}\n")
        } else if anth && url.starts_with("https://openrouter.ai/api/v1/") {
            headers += &format!("Authorization: Bearer {key}\nanthropic-version: 2023-06-01\n")
        } else if anth {
            headers += &format!("x-api-key: {key}\nanthropic-version: 2023-06-01\n")
        } else {
            headers += &format!("Authorization: Bearer {key}\n")
        }
    }
    let scratch = Scratch(data().join(format!(".post-{}", id())));
    if let Some(b) = body {
        write(&scratch.0, &b, None)?;
        cmd.args(["--data-binary", &format!("@{}", scratch.0.display())]);
    }
    let mut buf = vec![];
    let mut stream = Stream {
        anth,
        ..Default::default()
    };
    let mut streaming = false;
    let mut last = std::time::Instant::now();
    let mut shown = 0;
    let result = process(j, cmd, headers.into_bytes(), false, 48 << 20, |line, _| {
        if let Some(data) = line.strip_prefix(b"data:") {
            streaming = true;
            let text = std::str::from_utf8(data)?.trim();
            if text == "[DONE]" {
                if !anth {
                    stream.ended = true
                }
            } else if !text.is_empty() {
                stream.event(serde_json::from_str(text)?)?;
                if shown != stream.text.len() && (shown == 0 || last.elapsed().as_millis() > 90) {
                    j.preview(&clean(&format!("{previous}{}", stream.text), key));
                    shown = stream.text.len();
                    last = std::time::Instant::now()
                }
            }
        } else if !streaming {
            buf.extend_from_slice(line);
            buf.push(10)
        }
        Ok(())
    });
    if streaming {
        if shown != stream.text.len() {
            j.preview(&clean(&format!("{previous}{}", stream.text), key))
        }
        result?;
        return stream.finish();
    }
    let v: Value = serde_json::from_slice(&buf).unwrap_or_default();
    if let Some(e) = v["error"]["message"]
        .as_str()
        .or(v["error"].as_str())
        .or(v["gateway_error"].as_str())
    {
        return fail(&clean(&short(e, 1000), key));
    }
    result?;
    if v.is_null() {
        return fail("Сервер не вернул JSON");
    }
    Ok(v)
}
pub fn request(j: &Job, key: &str, q: Option<Value>) -> R<Value> {
    request_after(j, key, q, "")
}
fn request_after(j: &Job, key: &str, q: Option<Value>, previous: &str) -> R<Value> {
    let c = &j.c;
    let gateway = c.protocol == "gateway";
    let base = c.url.trim_end_matches('/');
    let base = if c.protocol == "anthropic" && base == "https://openrouter.ai/api" {
        "https://openrouter.ai/api/v1"
    } else {
        base
    };
    let url = if gateway {
        base.into()
    } else {
        format!(
            "{base}/{}",
            if q.is_none() {
                "models"
            } else if c.protocol == "anthropic" {
                "messages"
            } else {
                "chat/completions"
            }
        )
    };
    let q = if gateway {
        Some(envelope(
            &q.unwrap_or_else(|| json!({"action":"models"})),
            key,
            &c.device,
        )?)
    } else {
        q
    };
    http(
        j,
        &url,
        key,
        q.map(|v| v.to_string().into_bytes()),
        "application/json",
        false,
        previous,
    )
}
pub fn codex_catalog() -> R<effort::Catalog> {
    let root = std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| home().join(".codex"));
    let bytes = read(&root.join("models_cache.json"), 12 << 20)?;
    effort::parse(&serde_json::from_slice(&bytes)?)
}
pub fn catalog(j: &Job) -> R<effort::Catalog> {
    let c = &j.c;
    let v = if c.protocol == "codex" {
        return codex_catalog();
    } else if c.protocol == "agy" {
        let mut cmd = command(
            if c.executable.is_empty() {
                "agy"
            } else {
                &c.executable
            },
            &j.root,
        );
        if c.use_key {
            let key = c.key()?;
            if key.is_empty() {
                return fail("Сначала сохраните API-ключ");
            }
            cmd.env("GEMINI_API_KEY", key);
        }
        cmd.args([
            "--settings",
            &json!({"modelProvider":if c.use_key{"gemini"}else{""}}).to_string(),
            "models",
        ]);
        let text = capture(j, cmd, 2 << 20)?;
        return Ok((agy::catalog(&text)?, HashMap::new()));
    } else if c.cli() {
        return Ok((c.models.clone(), c.efforts.clone()));
    } else {
        request(j, &c.key()?, None)?
    };
    let mut names: Vec<_> = v["data"]
        .as_array()
        .or(v["models"].as_array())
        .into_iter()
        .flatten()
        .filter_map(|x| {
            x.as_str()
                .or(x["id"].as_str())
                .or(x["slug"].as_str())
                .or_else(|| {
                    if c.id == "google" {
                        x["name"].as_str()?.strip_prefix("models/")
                    } else {
                        None
                    }
                })
        })
        .map(String::from)
        .collect();
    names.sort();
    names.dedup();
    if names.is_empty() {
        return fail("Каталог пуст");
    }
    Ok((names, effort::reported(&v)))
}
pub fn reasoning_tokens(u: &Value) -> Option<u64> {
    [
        &u["reasoning_tokens"],
        &u["reasoning_output_tokens"],
        &u["completion_tokens_details"]["reasoning_tokens"],
        &u["output_tokens_details"]["reasoning_tokens"],
    ]
    .into_iter()
    .find_map(Value::as_u64)
}
fn validate_calls(
    calls: &[(&str, &str, Value)],
    seen: &mut HashSet<String>,
    anth: bool,
    finish: &str,
) -> R<()> {
    if calls.is_empty() {
        if matches!(finish, "tool_calls" | "tool_use" | "function_call") {
            return fail("Сервер пропустил вызов инструмента");
        }
        return Ok(());
    }
    if finish != if anth { "tool_use" } else { "tool_calls" } || calls.len() > 32 {
        return fail("Ответ с вызовом инструмента прерван");
    }
    for &(id, name, ref args) in calls {
        if id.trim().is_empty()
            || name.trim().is_empty()
            || id.len() > 1024
            || name.len() > 256
            || !args.is_object()
            || !seen.insert(id.to_owned())
        {
            return fail("Некорректный или повторный вызов");
        }
    }
    Ok(())
}
pub fn chat(j: &Job, key: &str, prompt: &str) -> R<Turn> {
    let c = &j.c;
    if c.model.is_empty() {
        return fail("Введите ID модели");
    }
    let anth = c.protocol == "anthropic";
    let gateway = c.protocol == "gateway";
    let mut tools = tools::Tools::default();
    let mut t = Turn::default();
    let mut messages = vec![];
    if !anth {
        messages.push(json!({"role":"system","content":j.mode_instruction()}));
    }
    messages.push(json!({"role":"user","content":prompt}));
    let schemas: Vec<Value> = tools::schema(j)
        .into_iter()
        .map(|x| {
            if anth {
                x
            } else {
                json!({"type":"function","function":{
                    "name":x["name"],"description":x["description"],"parameters":x["input_schema"]
                }})
            }
        })
        .collect();
    let mut seen = HashSet::new();
    let mut reasoning = 0u64;
    let (mut input, mut output, mut cached) = (0u64, 0u64, 0u64);
    for _ in 0..24 {
        j.check()?;
        let mut q = json!({"model":c.model,"messages":messages,"max_tokens":j.p.max_tokens.clamp(256,16384)});
        if anth {
            q["system"] = j.mode_instruction().into();
        }
        if !gateway {
            q["stream"] = true.into();
            if !anth {
                q["stream_options"] = json!({"include_usage":true})
            }
        } else {
            q["protocol"] = "openai".into()
        }
        if !schemas.is_empty() {
            q["tools"] = json!(schemas)
        }
        if !anth && !gateway && c.json_mode {
            q["response_format"] = json!({"type":"json_object"});
        }
        if !anth && !gateway && !effort::select(c, &c.model, &c.effort).is_empty() {
            q["reasoning_effort"] = json!(c.effort);
        }
        let v = request_after(j, key, Some(q), &t.answer)?;
        let previous_len = t.answer.len();
        let u = &v["usage"];
        let number = |a: &str, b: &str| u[a].as_u64().or(u[b].as_u64()).unwrap_or_default();
        input = input.saturating_add(number("input_tokens", "prompt_tokens"));
        if anth {
            input = input
                .saturating_add(number("cache_read_input_tokens", "cached_tokens"))
                .saturating_add(
                    u["cache_creation_input_tokens"]
                        .as_u64()
                        .unwrap_or_default(),
                );
        }
        output = output.saturating_add(number("output_tokens", "completion_tokens"));
        cached = cached.saturating_add(
            u["prompt_tokens_details"]["cached_tokens"]
                .as_u64()
                .or_else(|| u["prompt_cache_hit_tokens"].as_u64())
                .unwrap_or_else(|| number("cache_read_input_tokens", "cached_tokens")),
        );
        reasoning = reasoning.saturating_add(reasoning_tokens(u).unwrap_or_default());
        t.usage = json!({"input_tokens":input,"output_tokens":output,"cached_tokens":cached,"reasoning_tokens":reasoning});
        t.cost = c.price(input, output, cached.min(input));
        let msg = &v["choices"][0]["message"];
        let mut calls = vec![];
        let finish = if anth {
            s(&v["stop_reason"])
        } else {
            s(&v["choices"][0]["finish_reason"])
        };
        t.summary += s(&v["thought_summary"]);
        t.summary += s(&msg["reasoning_summary"]);
        if anth {
            for b in v["content"].as_array().into_iter().flatten() {
                match s(&b["type"]) {
                    "text" => t.answer += s(&b["text"]),
                    "tool_use" => calls.push((s(&b["id"]), s(&b["name"]), b["input"].clone())),
                    _ => {}
                }
            }
        } else {
            t.answer += s(&msg["content"]);
            for b in msg["tool_calls"].as_array().into_iter().flatten() {
                if !b["type"].is_null() && b["type"] != "function" {
                    return fail("Неизвестный тип вызова");
                }
                calls.push((
                    s(&b["id"]),
                    s(&b["function"]["name"]),
                    serde_json::from_str(s(&b["function"]["arguments"]))?,
                ))
            }
        }
        if !t.answer.is_empty() {
            j.preview(&clean(&t.answer, key))
        }
        if (gateway && v["incomplete"] == true)
            || matches!(
                finish,
                "length" | "max_tokens" | "model_context_window_exceeded"
            )
        {
            return fail("Достигнут лимит токенов. Ответ неполный.");
        }
        validate_calls(&calls, &mut seen, anth, finish)?;
        if calls.is_empty() {
            if t.answer.len() == previous_len {
                return fail("Пустой ответ API");
            }
            if let Some(report) = tools.review(j)? {
                j.progress(&report);
                t.answer += &format!("\n\n{}", report);
                t.log.push(report);
            }
            return Ok(t);
        }
        messages.push(if anth {
            json!({"role":"assistant","content":v["content"]})
        } else {
            msg.clone()
        });
        let mut blocks = vec![];
        for (id, name, args) in calls {
            let log = clean(&format!("{name} {}", s(&args["path"])), key);
            j.progress(&log);
            if matches!(name, "git_status" | "run_tests" | "run_command") {
                if let Some(report) = tools.review(j)? {
                    j.progress(&report);
                    t.log.push(report);
                }
            }
            let (output, failed) = match tools.perform(j, name, &args) {
                Ok(r) => {
                    t.log.push(format!("✓ {log}"));
                    (r, false)
                }
                Err(e) => {
                    j.check()?;
                    let e = clean(&e.to_string(), key);
                    t.log.push(format!("× {log} · {}", short(&e, 500)));
                    (format!("error: {e}"), true)
                }
            };
            let output = clean(&output, key);
            if anth {
                blocks.push(json!({"type":"tool_result","tool_use_id":id,"content":output,"is_error":failed}))
            } else {
                messages.push(json!({"role":"tool","tool_call_id":id,"content":output}))
            }
        }
        if anth {
            messages.push(json!({"role":"user","content":blocks}))
        }
    }
    fail("Достигнут лимит вызовов инструментов")
}
pub fn format(b: &[u8]) -> R<&'static str> {
    if b.starts_with(b"\x89PNG\r\n\x1a\n") {
        Ok("png")
    } else if b.starts_with(b"\xff\xd8\xff") {
        Ok("jpeg")
    } else if b.starts_with(b"RIFF") && b.get(8..12) == Some(b"WEBP") {
        Ok("webp")
    } else {
        fail("Нужен PNG, JPEG или WebP")
    }
}
pub fn image(j: &Job, key: &str, prompt: &str) -> R<Turn> {
    if key.is_empty() {
        return fail("Добавьте API-ключ для изображений");
    }
    let google = j.c.id == "google";
    if !google && j.c.id != "openai" {
        return fail("Нужен профиль OpenAI или Google");
    }
    let model = &j.c.model;
    let sample = if j.p.reference.is_empty() {
        None
    } else {
        let bytes = read(Path::new(&j.p.reference), 10 << 20)?;
        Some((format(&bytes)?, bytes))
    };
    let mut mime = "application/json".to_string();
    let (url, b) = if google {
        let mut parts = vec![json!({"type":"text","text":prompt})];
        if let Some((ext, bytes)) = sample {
            parts.push(
                json!({"type":"image","mime_type":format!("image/{ext}"),"data":B64.encode(bytes)}),
            )
        }
        (
            "https://generativelanguage.googleapis.com/v1beta/interactions",
            json!({"model":model,"store":false,"input":parts})
                .to_string()
                .into_bytes(),
        )
    } else if let Some((ext, bytes)) = sample {
        let bd = id();
        mime = format!("multipart/form-data; boundary={bd}");
        let mut b = vec![];
        for (k, x) in [
            ("prompt", prompt),
            ("model", model.as_str()),
            ("output_format", "png"),
        ] {
            write!(
                b,
                "--{bd}\r\nContent-Disposition: form-data; name=\"{k}\"\r\n\r\n{x}\r\n"
            )?
        }
        write!(b,"--{bd}\r\nContent-Disposition: form-data; name=\"image\"; filename=\"ref.{ext}\"\r\nContent-Type: image/{ext}\r\n\r\n")?;
        b.extend(bytes);
        write!(b, "\r\n--{bd}--\r\n")?;
        ("https://api.openai.com/v1/images/edits", b)
    } else {
        (
            "https://api.openai.com/v1/images/generations",
            json!({"prompt":prompt,"model":model,"n":1,"output_format":"png"})
                .to_string()
                .into_bytes(),
        )
    };
    let v = http(j, url, key, Some(b), &mime, google, "")?;
    let encoded = if google {
        v["output_image"]["data"].as_str().or_else(|| {
            v["steps"]
                .as_array()?
                .iter()
                .rev()
                .flat_map(|x| x["content"].as_array().into_iter().flatten())
                .find(|x| x["type"] == "image")?["data"]
                .as_str()
        })
    } else {
        v["data"][0]["b64_json"].as_str()
    }
    .ok_or("Нет изображения в ответе")?;
    let bytes = B64.decode(encoded)?;
    let ext = format(&bytes)?;
    let path = j.root.join(format!("Chernushka-{}.{ext}", id()));
    write(&path, &bytes, None)?;
    Ok(Turn {
        answer: format!("Сохранено · {}", path.display()),
        image: path.display().to_string(),
        ..Default::default()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn endpoints_require_an_authority_and_valid_port() {
        for url in [
            "https://api.example.org/v1",
            "http://127.0.0.1:8000",
            "http://localhost/v1",
            "http://[::1]:8008/v1",
            "https://[::1]",
        ] {
            assert!(endpoint(url), "{url}")
        }
        for url in [
            "https://",
            "https:///v1",
            "http://localhost.example.com",
            "http://localhost@evil.com",
            "https://:443",
            "https://host:65536",
            "https://host:",
            "https://host:+12",
            "https://[::1]domain",
            "https://host\n",
            "http://localhost#abc",
            "https://a..b",
            "file:///tmp/x",
        ] {
            assert!(!endpoint(url), "{url}")
        }
    }
    #[test]
    fn openai_reassembles_interleaved_calls_and_late_usage() -> R<()> {
        let mut st = Stream::default();
        st.event(json!({"choices":[{"index":0,"delta":{"content":"Сейчас","reasoning_summary":"Ищу","reasoning_content":"private","tool_calls":[
 {"index":1,"id":"b","function":{"name":"list_files","arguments":"{}"}},
 {"index":0,"id":"a","function":{"name":"read_","arguments":"{\"path\":\""}}]}}]}))?;
        st.event(json!({"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"file","arguments":"тест\"}"}}]},"finish_reason":"tool_calls"}]}))?;
        st.event(json!({"choices":[],"usage":{"completion_tokens":12}}))?;
        let r = st.finish()?;
        let msg = &r["choices"][0]["message"];
        assert_eq!(
            msg["tool_calls"][0]["function"],
            json!({"name":"read_file","arguments":"{\"path\":\"тест\"}"})
        );
        assert_eq!(msg["tool_calls"][1]["id"], "b");
        assert_eq!(r["usage"]["completion_tokens"], 12);
        assert_eq!(r["thought_summary"], "Ищу");
        assert!(!r.to_string().contains("private"));
        Ok(())
    }
    #[test]
    fn openai_rejects_truncation_late_deltas_and_id_changes() -> R<()> {
        let mut st = Stream::default();
        st.event(json!({"choices":[{"delta":{"content":"partial"}}]}))?;
        assert!(st.finish().is_err());
        let mut st = Stream::default();
        st.event(json!({"choices":[{"finish_reason":"stop","delta":{}}]}))?;
        assert!(st
            .event(json!({"choices":[{"delta":{"content":"late"}}]}))
            .is_err());
        let mut st = Stream::default();
        let part = |id: &str| json!({"choices":[{"delta":{"tool_calls":[{"index":0,"id":id}]}}]});
        st.event(part("a"))?;
        assert!(st.event(part("b")).is_err());
        Ok(())
    }
    fn anthropic_call() -> R<Stream> {
        let mut st = Stream {
            anth: true,
            ..Default::default()
        };
        st.event(json!({"type":"message_start","message":{"usage":{"input_tokens":9}}}))?;
        st.event(json!({"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"a","name":"read_file","input":{}}}))?;
        for part in ["{\"path\":", "\"тест\"}"] {
            st.event(json!({"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":part}}))?;
        }
        Ok(st)
    }
    #[test]
    fn anthropic_requires_block_and_message_completion() -> R<()> {
        let stop = json!({"type":"message_stop"});
        let mut st = anthropic_call()?;
        assert!(st.event(stop.clone()).is_err());
        assert!(st.event(json!({"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"late"}})).is_err());
        st.event(json!({"type":"content_block_stop","index":0}))?;
        st.event(json!({"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}))?;
        st.event(stop)?;
        let v = st.finish()?;
        assert_eq!(v["content"][0]["input"], json!({"path":"тест"}));
        assert_eq!(v["usage"], json!({"input_tokens":9,"output_tokens":5}));
        Ok(())
    }
    #[test]
    fn batch_validation_precedes_side_effects() {
        let a = ("id", "run_tests", json!({}));
        let valid = std::slice::from_ref(&a);
        let mut seen = HashSet::new();
        assert!(validate_calls(valid, &mut seen, false, "length").is_err());
        assert!(validate_calls(valid, &mut seen, false, "tool_calls").is_ok());
        assert!(validate_calls(valid, &mut seen, false, "tool_calls").is_err());
        assert!(validate_calls(&[a.clone(), a], &mut HashSet::new(), true, "tool_use").is_err());
        assert!(validate_calls(&[], &mut seen, true, "tool_use").is_err());
    }
}
