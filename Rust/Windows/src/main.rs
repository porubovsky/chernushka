#![windows_subsystem = "windows"]
#![allow(unexpected_cfgs)]
mod auto;
mod balances;
mod codex_image;
mod diagnostics;
mod effort;
mod engines;
mod gateway;
mod limits;
mod login;
mod meter;
mod migration;
pub mod passwords;
mod pricing;
mod projects;
mod search;
mod setup;
mod terminal;
mod ui;
mod winvoice;
mod workspace;
mod security_framework {
    pub use crate::passwords;
}
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    process::Command,
    thread,
};
type R<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;
#[cfg(feature = "dictation")]
mod asr;
mod state;
use state::*;
mod runner;
use runner::*;
mod agy;
mod api;
mod desktop;
mod tools;
use std::sync::mpsc::{Receiver, Sender};
mod draft;
mod images;
mod import;
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::{Duration, Instant};
const SERVICE: &str = "local.chernushka.rust";
fn md(src: &str) -> String {
    use pulldown_cmark::{html, Event as E, Options, Parser, Tag, TagEnd};
    let mut buf = String::new();
    html::push_html(
        &mut buf,
        Parser::new_ext(
            src,
            Options::ENABLE_TABLES | Options::ENABLE_STRIKETHROUGH | Options::ENABLE_TASKLISTS,
        )
        .filter_map(|e| match e {
            E::Html(x) | E::InlineHtml(x) => Some(E::Text(x)),
            E::Start(Tag::Image { .. } | Tag::Link { .. })
            | E::End(TagEnd::Image | TagEnd::Link) => None,
            _ => Some(e),
        }),
    );
    buf.replace("<table>", "<div class='table-scroll'><table>")
        .replace("</table>", "</table></div>")
}
fn info(c: &Chat) -> Value {
    json!({"id":c.id,"title":c.title,"root":c.root,"hidden":c.hidden,"native":c.native,"updated":c.updated})
}
fn path() -> PathBuf {
    data().join("profile.json")
}
struct App {
    web: desktop::Obj,
    win: desktop::Obj,
    st: Store,
    tx: Sender<Event>,
    rx: Receiver<Event>,
    meter_deadline: std::cell::Cell<Option<u64>>,
    quotas: HashMap<String, Value>,
    loading: HashMap<String, Arc<AtomicBool>>,
    busy: bool,
    stop: Arc<AtomicBool>,
    draft_time: Option<Instant>,
    imports: Vec<Chat>,
    indexing: Option<Arc<AtomicBool>>,
    indexed: bool,
    review: Option<Reply>,
    dictating: bool,
    voice: Option<winvoice::Voice>,
    next_replay: Option<workspace::Replay>,
    dirty: bool,
    editor: Option<(String, Vec<u8>)>,
    pending: String,
    started: Option<Instant>,
    logs: Vec<String>,
    preview: String,
}
impl App {
    fn new(
        web: desktop::Obj,
        win: desktop::Obj,
        st: Store,
        tx: Sender<Event>,
        rx: Receiver<Event>,
    ) -> Self {
        Self {
            web,
            win,
            st,
            tx,
            rx,
            meter_deadline: std::cell::Cell::new(None),
            quotas: HashMap::new(),
            loading: HashMap::new(),
            busy: false,
            stop: Arc::new(AtomicBool::new(false)),
            draft_time: None,
            imports: vec![],
            indexing: None,
            indexed: false,
            review: None,
            dictating: false,
            voice: None,
            next_replay: None,
            dirty: false,
            editor: None,
            pending: String::new(),
            started: None,
            logs: vec![],
            preview: String::new(),
        }
    }
    fn emit(&self, k: &str, v: Value) {
        match k {
            "data" if v["auth"].is_string() => desktop::eval(self.web, "auth", v["auth"].clone()),
            "data" if v["models"].is_array() => desktop::eval(
                self.web,
                "notice",
                if v["partial"] == true {
                    "Gateway вернул неполный каталог моделей"
                } else {
                    "Каталог обновлён"
                }
                .into(),
            ),
            "data" if v["page"].is_string() => desktop::eval(self.web, "speech", v["page"].clone()),
            "data" if v["files"].is_array() || v["file"].is_string() || v["diff"].is_string() => {
                desktop::eval(
                    self.web,
                    "desk",
                    ui::localized_extra(&v, self.st.prefs.english).into(),
                )
            }
            "imports" => desktop::eval(
                self.web,
                "extra",
                ui::localized_extra(&json!({"groups":v}), self.st.prefs.english).into(),
            ),
            "data" | "photo" => desktop::eval(
                self.web,
                "extra",
                ui::localized_extra(&v, self.st.prefs.english).into(),
            ),
            _ => desktop::eval(self.web, k, v),
        }
    }
    fn render(&self) {
        desktop::dark(self.win, self.st.prefs.dark);
        self.emit("state",json!({"html":ui::screen(&self.st),"english":self.st.prefs.english,"active":self.st.active,"count":self.st.current().turns.len(),"dark":self.st.prefs.dark,"theme":self.st.prefs.theme,"accent":self.st.prefs.accent,"busy":self.busy}));
        self.emit(
            "repeatable",
            (self
                .st
                .current()
                .replay
                .as_ref()
                .is_some_and(|r| r.available(&self.st)))
            .into(),
        );
        self.index_count();
        self.draw_meter()
    }
    fn index_count(&self) {
        if self.indexed {
            self.emit("indexCount", self.imports.len().into())
        }
    }
    fn background_index(&mut self) {
        if let Some(old) = self.indexing.take() {
            old.store(true, Ordering::Relaxed)
        }
        self.indexed = false;
        self.imports.clear();
        if self.st.prefs.disable_index {
            return;
        }
        let mut j = self.job();
        j.stop = Arc::new(AtomicBool::new(false));
        self.indexing = Some(j.stop.clone());
        thread::spawn(move || {
            let rows = import::index(&j, false).ok();
            let _ = j.tx.send(Event::Indexed(j.stop, rows));
        });
    }
    fn job(&self) -> Job {
        Job {
            root: PathBuf::from(&self.st.current().root),
            c: self.st.conn().clone(),
            p: self.st.prefs.clone(),
            tx: self.tx.clone(),
            stop: self.stop.clone(),
            start: Instant::now(),
            helper: false,
        }
    }
    fn save(&mut self) -> R<()> {
        self.draft_time = None;
        self.st.save(&path())
    }
    fn close(&mut self) {
        if let Some(old) = self.indexing.take() {
            old.store(true, Ordering::Relaxed)
        }
        for token in self.loading.values() {
            token.store(true, Ordering::Relaxed)
        }
        self.stop.store(true, Ordering::Relaxed);
        self.voice.take();
        if self.draft_time.is_some() {
            let _ = self.save();
        }
        if self.busy {
            thread::sleep(Duration::from_millis(130))
        }
    }
    fn start(&mut self) -> Job {
        self.busy = true;
        self.started = Some(Instant::now());
        self.stop = Arc::new(AtomicBool::new(false));
        self.logs.clear();
        self.preview.clear();
        self.emit("busy", true.into());
        self.job()
    }
    fn finish(&mut self) {
        self.busy = false;
        self.dictating = false;
        self.stop.store(true, Ordering::Relaxed);
        self.started = None;
        self.voice.take();
        self.review.take();
        self.pending.clear();
        self.emit("busy", false.into())
    }
    fn async_work(&mut self, work: impl FnOnce(Job) -> R<Event> + Send + 'static) {
        let j = self.start();
        let tx = j.tx.clone();
        thread::spawn(move || {
            let _ = tx.send(work(j).unwrap_or_else(|e| Event::Error(e.to_string())));
        });
    }
    fn tick(&mut self) {
        if self.meter_deadline.get().is_some_and(|at| at <= now()) {
            self.load_meter(false)
        }
        for _ in 0..32 {
            let Ok(event) = self.rx.try_recv() else { break };
            if let Err(e) = self.handle(event) {
                self.emit("error", e.to_string().into())
            }
        }
        if self
            .draft_time
            .is_some_and(|t| t.elapsed() > Duration::from_millis(750))
        {
            if let Err(e) = self.save() {
                self.emit("error", e.to_string().into())
            }
        }
        if self
            .voice
            .as_ref()
            .is_some_and(|v| v.recording && v.start.elapsed().as_secs() >= 55)
        {
            let j = self.job();
            self.emit("record", false.into());
            if let Err(e) = self.voice.as_mut().unwrap().finish(j) {
                self.finish();
                self.emit("error", e.to_string().into())
            }
        }
        if self.dictating && self.started.is_some_and(|t| t.elapsed().as_secs() > 180) {
            self.finish();
            self.emit("error", "Истекло время диктовки".into())
        }
    }
    fn handle(&mut self, event: Event) -> R<()> {
        match event {
            Event::Quota(key, value, token) => {
                if let Some(t) = token {
                    if !self
                        .loading
                        .get(&key)
                        .is_some_and(|current| Arc::ptr_eq(current, &t))
                    {
                        return Ok(());
                    }
                    self.loading.remove(&key);
                }
                self.quotas.insert(key, value);
                self.draw_meter()
            }
            Event::Ui(v) => return self.action(v),
            Event::Voice(token, event) => {
                if self.dictating
                    && Arc::ptr_eq(&token, &self.stop)
                    && !token.load(Ordering::Relaxed)
                {
                    return self.handle(*event);
                }
            }
            Event::Ready => {
                if self.dictating && self.voice.is_none() {
                    match winvoice::Voice::start() {
                        Ok(v) => {
                            self.voice = Some(v);
                            self.emit("record", true.into())
                        }
                        Err(e) => {
                            self.finish();
                            return Err(e);
                        }
                    }
                }
            }
            Event::Review(msg, tx) => {
                if self.stop.load(Ordering::Relaxed) {
                    let _ = tx.send(false);
                } else {
                    self.emit("review", json!({"text":msg,"repeatable":tx.repeatable}));
                    self.review = Some(tx)
                }
            }
            Event::Progress(msg) => {
                if self.logs.len() < 200 {
                    self.logs.push(msg.clone())
                }
                self.emit("progress", msg.into())
            }
            Event::Preview(t) => {
                self.preview = t.clone();
                self.emit("preview", t.into())
            }
            Event::Speech(t) => {
                self.finish();
                if t.trim().is_empty() {
                    return fail("Речь не распознана. Попробуйте ещё раз.");
                }
                self.emit("speech", t.into())
            }
            Event::Indexed(token, rows) => {
                if self
                    .indexing
                    .as_ref()
                    .is_some_and(|t| Arc::ptr_eq(t, &token))
                {
                    self.indexing = None;
                    if let Some(rows) = rows {
                        self.imports = rows;
                        self.indexed = true;
                        self.index_count()
                    }
                }
            }
            Event::Restored(c) => {
                self.finish();
                if self.st.current().root != c.root {
                    self.clear_editor()
                }
                if self.st.is_archived(&c.root) {
                    self.st.restore_project(&c.root)?;
                }
                if !self.st.projects.contains(&c.root) {
                    self.st.projects.push(c.root.clone())
                }
                if self.st.connections.iter().any(|k| k.id == c.native) {
                    self.st.activate(&c.native)?
                }
                self.st.active = c.id.clone();
                self.st.chats.insert(0, c);
                self.st.reset_access();
                self.save()?;
                self.render();
                self.load_meter(false);
            }
            Event::Import(rows) => {
                self.indexed = true;
                self.finish();
                self.imports = rows;
                self.index_count();
                self.emit(
                    "imports",
                    projects::grouped(self.imports.iter().map(|c| c.root.as_str()), &self.imports),
                )
            }
            Event::Data(v) => {
                self.finish();
                if v["auth"].is_string() {
                    self.load_meter(false)
                }
                if let Some(models) = v["models"].as_array() {
                    let name = v["provider"]
                        .as_str()
                        .unwrap_or(&self.st.selected)
                        .to_owned();
                    let c = self
                        .st
                        .connections
                        .iter_mut()
                        .find(|c| c.id == name)
                        .ok_or("Нет подключения")?;
                    c.models = models.iter().map(|x| s(x).to_string()).collect();
                    if matches!(c.protocol.as_str(), "codex" | "openai") && v["efforts"].is_object()
                    {
                        c.efforts = serde_json::from_value(v["efforts"].clone())?;
                        c.effort = effort::select(c, &c.model, &c.effort);
                    }
                    if c.protocol == "agy" {
                        (c.model, c.effort) = agy::selection(c, &c.model, &c.effort)
                    }
                    self.save()?;
                    self.render()
                }
                self.emit("data", v)
            }
            Event::Error(e) => {
                if !self.pending.is_empty() {
                    let t = Turn {
                        prompt: self.pending.clone(),
                        answer: self.preview.clone(),
                        log: self.logs.clone(),
                        error: e.clone(),
                        engine: self.st.conn().name.clone(),
                        model: self.st.conn().model.clone(),
                        time: now(),
                        ..Default::default()
                    };
                    self.finish();
                    self.append(t)?;
                } else {
                    self.finish()
                }
                self.emit("error", e.into())
            }
            Event::Finished(t) => {
                self.finish();
                self.append(t)?;
                self.load_meter(false);
            }
        }
        Ok(())
    }
    fn append(&mut self, t: Turn) -> R<()> {
        let c = self.st.chat();
        c.replay = self.next_replay.take();
        if c.title.is_empty() {
            c.title = short(&t.prompt, 70)
        }
        c.updated = now();
        c.turns.push(t);
        if c.turns.len() > 150 {
            c.turns.remove(0);
        }
        self.render();
        self.save()
    }
    fn send(&mut self, prompt: &str, edited: bool) -> R<()> {
        if prompt.trim().is_empty() {
            return fail("Введите запрос");
        }
        if !Path::new(&self.st.current().root).is_dir() {
            return fail("Откройте папку проекта");
        }
        if !self.st.prefs.image_mode
            && self.st.conn().protocol == "ds-claude"
            && !diagnostics::installed(self.st.conn())
        {
            if desktop::alert("Claude Code не найден","Открыть настройки DeepSeek API? Черновик останется в чате. Для API нужен отдельный ключ.","Открыть API"){
                self.st.chat().draft=prompt.to_string();
                self.st.activate("deepseek")?;
                self.save()?;self.render();self.emit("panel","configure".into());
            }
            return Ok(());
        }
        let helpers = self.st.roster();
        let prefs = &self.st.prefs;
        let image = if prefs.image_mode {
            let mut c = self
                .st
                .connections
                .iter()
                .find(|x| x.id == prefs.image_provider)
                .cloned()
                .ok_or("Нет профиля для изображений")?;
            if c.id == "codex" {
                if c.use_key {
                    return fail("В настройках Codex выберите вход через аккаунт ChatGPT");
                }
                c.model = "ChatGPT".into();
            } else {
                c.model = images::selected(&c.id, &prefs.image_model)?;
            }
            Some(c)
        } else {
            None
        };
        let chat = if prefs.fresh_request {
            Chat::default()
        } else {
            self.st.current().clone()
        };
        let text = prompt.to_string();
        self.next_replay = workspace::Replay::capture(
            prefs,
            image.as_ref().unwrap_or(self.st.conn()),
            edited,
            &helpers,
        );
        let original = self.st.chat().original_draft.take();
        let draft = std::mem::take(&mut self.st.chat().draft);
        if let Err(err) = self.save() {
            self.st.chat().original_draft = original;
            self.st.chat().draft = draft;
            return Err(err);
        }
        self.emit("sent", if edited { draft } else { text.clone() }.into());
        self.pending = text.clone();
        self.emit("pending", text.clone().into());
        let fallback = gateway::target(&self.st);
        self.async_work(move |mut j| {
            if edited {
                j.p.template.clear();
                j.p.scope.clear()
            } else if j.p.build {
                if let Some(t) = j.p.build_template.take() {
                    j.p.template = t
                }
            }
            if let Some(c) = image {
                j.c = c
            }
            Ok(Event::Finished(gateway::run(
                j, &chat, helpers, &text, fallback,
            )?))
        });
        Ok(())
    }
    fn action(&mut self, v: Value) -> R<()> {
        let a = s(&v["a"]);
        let x = s(&v["x"]);
        let root = self.st.current().root.clone();
        if matches!(
            a,
            "open"
                | "files"
                | "git"
                | "deskClose"
                | "folder"
                | "runAt"
                | "select"
                | "new"
                | "hide"
                | "delete"
                | "restore"
                | "archiveProject"
        ) && !self.can_leave_editor()
        {
            return Ok(());
        }
        match a {
            "dirty" => {
                self.dirty = self.editor.is_some() && v["value"] == true;
                return Ok(());
            }
            "deskClose" => {
                self.clear_editor();
                return Ok(());
            }
            "historyQuery" => {
                self.emit("historyRows", ui::runs(&self.st, x).into());
                return Ok(());
            }
            "filterImports" => {
                let term = x.trim().to_lowercase();
                let rows: Vec<_> = self
                    .imports
                    .iter()
                    .filter(|c| {
                        [&c.native, &c.root, &c.title]
                            .iter()
                            .any(|field| field.to_lowercase().contains(&term))
                    })
                    .cloned()
                    .collect();
                let groups = projects::grouped(rows.iter().map(|r| r.root.as_str()), &rows);
                let body = if rows.is_empty() {
                    "Ничего не найдено".into()
                } else {
                    ui::localized_folders(
                        &groups,
                        if term.is_empty() { "" } else { "@filtered" },
                        "",
                        true,
                        self.st.prefs.english,
                    )
                };
                self.emit("filtered", body.into());
                return Ok(());
            }
            "global" => {
                self.emit("matches", ui::global(&self.st, x).into());
                return Ok(());
            }
            "find" => {
                let mut remaining = 2000usize;
                let mut result = vec![];
                for (n, item) in v["texts"].as_array().into_iter().flatten().enumerate() {
                    if remaining == 0 {
                        break;
                    }
                    for (start, end) in search::matches(s(item), x).into_iter().take(remaining) {
                        result.push((n, start, end));
                        remaining -= 1
                    }
                }
                self.emit("ranges", json!({"query":x,"ranges":result}));
                return Ok(());
            }
            "copy" | "retry" => {
                if let Some(t) = self.st.current().turns.get(x.parse::<usize>()?) {
                    if a == "retry" {
                        self.emit("insert", t.prompt.clone().into())
                    } else {
                        desktop::copy(&t.answer);
                        self.emit("notice", "Скопировано".into())
                    }
                }
                return Ok(());
            }
            "limits" | "refreshLimits" => {
                self.load_meter(a == "refreshLimits");
                return Ok(());
            }
            "ready" => {
                self.background_index();
                if self.st.conn().protocol == "codex"
                    && (self.st.conn().models.is_empty() || self.st.conn().efforts.is_empty())
                {
                    if let Ok((models, levels)) = api::codex_catalog() {
                        if let Some(c) = self
                            .st
                            .connections
                            .iter_mut()
                            .find(|c| c.id == self.st.selected)
                        {
                            c.models = models;
                            c.efforts = levels;
                            c.effort = effort::select(c, &c.model, &c.effort);
                        }
                    }
                }
                self.render();
                self.load_meter(false);
                return Ok(());
            }
            "draft" => {
                self.st.chat().draft = short(x, 200000);
                self.draft_time = Some(Instant::now());
                return Ok(());
            }
            "stop" => {
                self.stop.store(true, Ordering::Relaxed);
                if self.dictating {
                    self.finish()
                }
                if let Some(tx) = self.review.take() {
                    let _ = tx.send(false);
                }
                return Ok(());
            }
            "review" => {
                if let Some(tx) = self.review.take() {
                    if x == "repeat" {
                        tx.repeat()
                    } else {
                        let _ = tx.send(x == "yes");
                    }
                }
                return Ok(());
            }
            "recordStop" => {
                let j = self.job();
                if let Some(rec) = self.voice.as_mut() {
                    if let Err(e) = rec.finish(j) {
                        self.finish();
                        return Err(e);
                    }
                    self.emit("record", false.into());
                }
                return Ok(());
            }
            "reveal" => {
                if let Some(t) = self
                    .st
                    .current()
                    .turns
                    .iter()
                    .find(|t| t.image == x && !x.is_empty())
                {
                    desktop::reveal(&t.image)
                }
                return Ok(());
            }
            "previewImage" => {
                if self
                    .st
                    .current()
                    .turns
                    .iter()
                    .any(|t| t.image == x && !x.is_empty())
                {
                    let bytes = read(Path::new(x), 24 << 20)?;
                    self.emit("photo",json!({"path":x,"url":format!("data:image/{};base64,{}",api::format(&bytes)?,B64.encode(bytes))}))
                }
                return Ok(());
            }
            _ if self.busy => return fail("Сначала завершите текущую задачу"),
            "terminal" => {
                let mut j = self.job();
                if self.st.current().original_draft.is_some() {
                    j.p.template.clear();
                    j.p.build_template = None;
                    j.p.scope.clear();
                }
                if j.c.protocol != "codex"
                    || j.c.use_key
                    || j.p.team_on
                    || j.p.image_mode
                    || !j.root.is_dir()
                    || x.trim().is_empty()
                {
                    return fail("Нужны проект, текст запроса и одиночный режим Codex с аккаунтом");
                }
                let model = if j.c.model.is_empty() {
                    "по умолчанию"
                } else {
                    &j.c.model
                };
                if !desktop::alert("Открыть отдельную сессию Codex?", &format!("{} · {} · {}\n{}\n\nТекст запроса заменит содержимое буфера обмена. Дождитесь запуска Codex, проверьте аккаунт и вставьте запрос через Ctrl+V. Подтверждения и ответ останутся в Терминале.",j.c.name,model,if j.p.build{"Правки"}else{"План"},j.root.display()),"Открыть Терминал"){return Ok(())}
                self.st.chat().draft = x.into();
                self.save()?;
                terminal::launch(&j, x)?;
                self.emit("notice", "Вставьте запрос в Codex через Ctrl+V".into());
                return Ok(());
            }
            "repeatLast" => {
                let saved = self
                    .st
                    .current()
                    .replay
                    .as_ref()
                    .and_then(|r| r.restore(&self.st));
                let r = saved.ok_or("Изменился режим запуска или состав команды")?;
                let dest = self
                    .st
                    .connections
                    .iter()
                    .find(|c| c.id == r.connection)
                    .cloned()
                    .ok_or("Нет подключения")?;
                let en = self.st.prefs.english;
                let warning = if en {
                    "Current permissions apply. Actions and charges may repeat."
                } else {
                    "Действуют текущие разрешения. Действия и расходы могут повториться."
                };
                let warning = if r.prefs.team_on {
                    let names = r
                        .helpers
                        .iter()
                        .map(|h| format!("{} · {}", h.name, h.model))
                        .collect::<Vec<_>>()
                        .join(", ");
                    format!(
                        "{} · {}\n{}",
                        if en { "Team" } else { "Команда" },
                        short(&names, 300),
                        warning
                    )
                } else {
                    warning.to_string()
                };
                if !desktop::alert(
                    if en {
                        "Repeat last run?"
                    } else {
                        "Повторить последний запуск?"
                    },
                    &format!(
                        "{} · {}\n{}\n\n{}",
                        dest.name,
                        r.model,
                        short(&r.text, 200),
                        warning
                    ),
                    if en { "Repeat" } else { "Повторить" },
                ) {
                    return Ok(());
                }
                self.next_replay = self.st.current().replay.clone();
                // Replay::restore starts from current permissions and checks the roster.
                let mut prefs = r.prefs;
                let chat = if prefs.fresh_request {
                    Chat::default()
                } else {
                    self.st.current().clone()
                };
                if r.edited {
                    prefs.template.clear();
                    prefs.scope.clear()
                } else if prefs.build {
                    if let Some(t) = prefs.build_template.take() {
                        prefs.template = t
                    }
                }
                let (model, effort, text, helpers) = (r.model, r.effort, r.text, r.helpers);
                self.pending = text.clone();
                self.emit("pending", text.clone().into());
                let fallback = gateway::target(&self.st);
                self.async_work(move |mut j| {
                    j.p = prefs;
                    j.c = dest;
                    j.c.model = model;
                    j.c.effort = effort;
                    Ok(Event::Finished(gateway::run(
                        j, &chat, helpers, &text, fallback,
                    )?))
                });
                return Ok(());
            }
            "solo" => {
                self.st.prefs.team_on = false;
                self.st.prefs.image_mode = false
            }
            "lead" => {
                self.st.choose_lead(x)?;
                self.save()?;
                self.render();
                self.load_meter(false);
                return Ok(());
            }
            "helper" => {
                let team = &mut self.st.prefs.team;
                if team.iter().any(|id| id == x) {
                    team.retain(|id| id != x)
                } else if team.len() < 6 {
                    team.push(x.into());
                    self.st.prefs.image_mode = false;
                    self.st.prefs.auto_team = false;
                    self.st.prefs.team_on = true;
                } else {
                    return fail("До шести помощников");
                }
            }
            "reviewPrompt" => {
                self.emit(
                    "outgoing",
                    self.st.current().outgoing(&self.st.prefs).into(),
                );
                return Ok(());
            }
            "overridePrompt" => {
                self.st.chat().override_prompt(x)?;
                self.emit("dismiss", Value::Null);
            }
            "resetPrompt" => self.st.chat().reset_prompt(),
            "send" | "edited" => {
                return self.send(
                    x,
                    a == "edited" || self.st.current().original_draft.is_some(),
                )
            }
            "templates" => {
                let d = &v["x"];
                self.st.prefs.template = s(&d["plan"]).into();
                self.st.prefs.build_template = Some(s(&d["build"]).into());
                self.st.prefs.scope = s(&d["scope"]).into();
                self.emit("dismiss", Value::Null)
            }
            "new" => {
                let folder = if self.st.projects.iter().any(|p| p == x) {
                    x
                } else {
                    &root
                };
                self.st.new_chat(folder)
            }
            "folder" => {
                let Some(p) = desktop::choose(true, None) else {
                    return Ok(());
                };
                let path = Path::new(&p).canonicalize()?;
                if path.parent().is_none() {
                    return fail("Выберите подпапку");
                }
                self.st.new_chat(&path.to_string_lossy())
            }
            "archiveProject" => self.st.archive_project(x)?,
            "restoreProject" => self.st.restore_project(x)?,
            "runAt" => {
                let i = v["index"].as_u64().ok_or("Нет запуска")? as usize;
                if !self.st.chats.iter().any(|c| c.id == x && i < c.turns.len()) {
                    return fail("Нет запуска");
                }
                if x != self.st.active {
                    self.st.active = x.into();
                    self.st.reset_access();
                    if self.st.current().root != root {
                        self.clear_editor()
                    }
                    self.save()?;
                    self.render()
                }
                self.emit("scrollRun", i.into());
                return Ok(());
            }
            "select" => {
                if self.st.chats.iter().any(|c| c.id == x) {
                    self.st.active = x.into();
                    self.st.reset_access()
                }
            }
            "hide" => {
                if let Some(c) = self.st.chats.iter_mut().find(|c| c.id == x) {
                    c.hidden = true
                }
                if self.st.active == x {
                    self.st.new_chat(&root)
                }
            }
            "showHidden" => {
                for c in &mut self.st.chats {
                    c.hidden = false
                }
            }
            "rename" => {
                if !x.trim().is_empty() {
                    self.st.chat().title = short(x, 100)
                }
            }
            "delete" => {
                if desktop::alert(
                    "Удалить беседу из Чернушки?",
                    "Файлы проекта и сессии CLI останутся на диске.",
                    "Удалить",
                ) {
                    let k = self.st.active.clone();
                    self.st.chats.retain(|c| c.id != k);
                    self.st.new_chat(&root)
                }
            }
            "export" => {
                if let Some(path) = desktop::choose(false, Some("Чернушка.md")) {
                    let c = self.st.current();
                    let mut out = format!("# {}\n", c.title);
                    for t in &c.turns {
                        out += &format!(
                            "\n## Вы\n\n{}\n\n## {} · {}\n\n{}\n\n{}\n",
                            t.prompt, t.engine, t.model, t.answer, t.error
                        )
                    }
                    let file = Path::new(&path);
                    let old = if file.exists() {
                        Some(read(file, 128 << 20)?)
                    } else {
                        None
                    };
                    write(file, out.as_bytes(), old.as_deref())?;
                    desktop::reveal(&path)
                }
                return Ok(());
            }
            "checkMacAX" => {
                self.emit("data", json!({"report":diagnostics::macax(&self.st)}));
                return Ok(());
            }
            "diagnostics" => {
                self.emit("data", json!({"report":diagnostics::report(&self.st)}));
                return Ok(());
            }
            "legacyPrefs" => {
                let (next, details) = migration::preferences(&self.st.prefs)?;
                if !desktop::alert("Перенести настройки 4.2.4?", &details, "Применить")
                {
                    return Ok(());
                }
                let old = std::mem::replace(&mut self.st.prefs, next);
                if let Err(e) = self.save() {
                    self.st.prefs = old;
                    return Err(e);
                }
                self.render();
                self.emit("notice", "Настройки перенесены".into());
                return Ok(());
            }
            "migrate" => {
                if !desktop::alert("Перенести подключения 4.2.4?","Будут добавлены копии поддерживаемых профилей без ключей, путей CLI и прав доступа. Включите нужные профили в меню «Мои движки».","Перенести"){return Ok(())}
                let before = self.st.connections.len();
                let n = migration::import(&mut self.st)?;
                if n > 0 {
                    if let Err(err) = self.save() {
                        self.st.connections.truncate(before);
                        return Err(err);
                    }
                    self.render()
                }
                self.emit(
                    "notice",
                    if n == 0 {
                        "Нет новых совместимых подключений".into()
                    } else {
                        format!("Добавлено {n} · Мои движки → Добавить движок").into()
                    },
                );
                return Ok(());
            }
            "import" if self.indexed => {
                self.emit(
                    "imports",
                    projects::grouped(self.imports.iter().map(|c| c.root.as_str()), &self.imports),
                );
                return Ok(());
            }
            "import" | "refreshImports" => {
                if let Some(old) = self.indexing.take() {
                    old.store(true, Ordering::Relaxed)
                }
                self.async_work(|j| Ok(Event::Import(import::index(&j, true)?)));
                return Ok(());
            }
            "restore" => {
                let c = self
                    .imports
                    .iter()
                    .find(|r| r.id == x)
                    .ok_or("Нет сессии")?
                    .clone();
                if let Some(ex) =
                    self.st.chats.iter().find(|r| {
                        r.native == c.native && r.imported == c.imported && r.root == c.root
                    })
                {
                    let id = ex.id.clone();
                    if self.st.is_archived(&c.root) {
                        self.st.restore_project(&c.root)?;
                    }
                    self.st.active = id;
                    self.st.chat().hidden = false
                } else {
                    let codex = self
                        .st
                        .connections
                        .iter()
                        .find(|c| c.id == "codex")
                        .cloned()
                        .ok_or("Нет профиля Codex")?;
                    self.async_work(move |mut j| {
                        j.root = data();
                        j.c = codex;
                        Ok(Event::Restored(import::restore_with_cli(c, &j)?))
                    });
                    return Ok(());
                }
                self.st.reset_access()
            }
            "connection" | "editEngine" => {
                self.st.activate(x)?;
                self.save()?;
                self.render();
                self.load_meter(false);
                if a == "editEngine" {
                    self.emit("panel", "configure".into())
                }
                return Ok(());
            }
            "hideEngine" | "removeEngine" => {
                let delete = a == "removeEngine";
                let c = self
                    .st
                    .connections
                    .iter()
                    .find(|c| c.id == x)
                    .ok_or("Нет подключения")?;
                if delete&&(!c.custom()||!desktop::alert("Удалить подключение?", &format!("{} и его собственный ключ будут удалены. Переписки, аккаунт CLI и внешние записи Диспетчера учётных данных сохранятся.",c.name),"Удалить")){return Ok(())}
                self.st.exclude(x, delete)?;
                self.clear_meter(x);
                self.save()?;
                self.render();
                self.load_meter(false);
                self.emit("panel", "engines".into());
                if delete {
                    if let Err(e) =
                        security_framework::passwords::delete_generic_password(SERVICE, x)
                    {
                        if e.code() != -25300 {
                            return fail("Подключение удалено. Не удалось удалить его ключ из Диспетчера учётных данных.");
                        }
                    }
                }
                return Ok(());
            }
            "clone" => {
                self.st.duplicate()?;
                self.emit("notice", "Создана копия без ключа".into())
            }
            "passwords" => return passwords::open(self.st.prefs.english),
            "setupGuide" => {
                self.emit(
                    "data",
                    json!({"report":setup::guide(&self.st),"setup":true}),
                );
                return Ok(());
            }
            "copyInstaller" => {
                let url = setup::command(self.st.conn()).ok_or("Нет адреса установщика")?;
                desktop::copy(url);
                self.emit(
                    "notice",
                    if self.st.prefs.english {
                        "URL copied"
                    } else {
                        "Ссылка скопирована"
                    }
                    .into(),
                );
                return Ok(());
            }
            "oldBinding" | "legacyKey" => {
                let mut c = self.st.conn().clone();
                if c.linked() || c.cli() || (a == "oldBinding" && !c.custom()) {
                    return fail("Выберите импортированное API-подключение без привязки");
                }
                let (service, account) = if a == "legacyKey" {
                    let (service, account) = migration::legacy_key(&c)
                        .ok_or("Профиль не соответствует старому подключению")?;
                    (service.to_string(), account.to_string())
                } else {
                    migration::binding(&c)?
                };
                if !desktop::alert("Использовать ключ из 4.2.4?", &format!("{} / {}\nПолучатель · {} ({})\n\nСохранится только ссылка на запись Диспетчера учётных данных.",service,account,c.name,c.url),"Привязать"){return Ok(())}
                if !c.key()?.is_empty() {
                    return fail("У подключения уже есть собственный ключ");
                }
                c.use_key = true;
                c.key_service = service;
                c.key_account = account;
                if c.key()?.trim().is_empty() {
                    return fail("Запись не содержит ключа");
                }
                let i = self
                    .st
                    .connections
                    .iter()
                    .position(|k| k.id == c.id)
                    .ok_or("Нет подключения")?;
                let old = std::mem::replace(&mut self.st.connections[i], c);
                if let Err(e) = self.save() {
                    self.st.connections[i] = old;
                    return Err(e);
                }
                self.clear_meter(&self.st.selected.clone());
                self.render();
                self.emit("notice", "Привязка сохранена".into());
                return Ok(());
            }
            "unlink" => {
                self.clear_meter(&self.st.selected.clone());
                let c = self
                    .st
                    .connections
                    .iter_mut()
                    .find(|c| c.id == self.st.selected)
                    .unwrap();
                c.unlink();
                self.emit("notice", "Привязка снята. Внешняя запись сохранена.".into())
            }
            "forget" => {
                if desktop::alert("Удалить сохранённый ключ?", &self.st.conn().name, "Удалить")
                {
                    if let Err(e) = security_framework::passwords::delete_generic_password(
                        SERVICE,
                        &self.st.selected,
                    ) {
                        if e.code() != -25300 {
                            return Err(e.into());
                        }
                    }
                    self.clear_meter(&self.st.selected.clone());
                    self.draw_meter();
                    self.emit("notice", "Сохранённого ключа больше нет".into())
                }
                return Ok(());
            }
            "configure" | "chooseKey" | "linkKey" | "login" | "status" => {
                let mut c = self.st.conn().clone();
                let d = &v["x"];
                if d["connection"] != c.id {
                    return fail("Выберите подключение ещё раз");
                }
                c.name = s(&d["name"]).trim().into();
                if c.name.is_empty() {
                    return fail("Введите название");
                }
                if c.cli() {
                    let exe = s(&d["executable"]).trim();
                    if !exe.is_empty() && !Path::new(exe).is_absolute() {
                        return fail("Укажите полный путь CLI");
                    }
                    c.executable = exe.into();
                    c.use_key = !c.account_supported() || d["use_key"] == true;
                    if c.protocol == "agy" {
                        c.fallback = s(&d["fallback"]).into();
                        if !c.fallback.is_empty()
                            && !self
                                .st
                                .connections
                                .iter()
                                .any(|k| k.id == c.fallback && gateway::ready(k))
                        {
                            return fail("Проверьте подключение Gateway");
                        }
                    }
                } else {
                    let url = s(&d["baseURL"]).trim().trim_end_matches('/');
                    if !api::endpoint(url) {
                        return fail("Нужен HTTPS или локальный HTTP-адрес");
                    }
                    if c.url != url {
                        if matches!(c.id.as_str(), "google" | "openai") {
                            return fail("Для другого адреса создайте копию подключения");
                        }
                        if c.linked() || !c.key()?.is_empty() {
                            return fail("Для нового адреса создайте копию без ключа");
                        }
                        c.models.clear();
                        c.efforts.clear();
                        c.model.clear();
                    }
                    c.url = url.into();
                    if matches!(s(&d["protocol"]), "openai" | "anthropic" | "gateway") {
                        c.protocol = s(&d["protocol"]).into()
                    }
                    c.device = s(&d["device"]).trim().into();
                    c.json_mode = d["json_mode"] == "true";
                    c.input_rate = d["input_rate"].as_f64().unwrap_or_default();
                    c.output_rate = d["output_rate"].as_f64().unwrap_or_default();
                    c.cache_rate = d["cache_rate"].as_f64();
                    if c.input_rate < 0.
                        || c.output_rate < 0.
                        || c.cache_rate.is_some_and(|v| v < 0.)
                    {
                        return fail("Цена не может быть отрицательной");
                    }
                }
                if a == "chooseKey" {
                    if !passwords::choose(&c, s(&d["apiKey"]))? {
                        return Ok(());
                    }
                    c.use_key = true;
                    c.unlink();
                } else if a == "linkKey" {
                    c.key_service = s(&d["service"]).trim().into();
                    c.key_account = s(&d["account"]).trim().into();
                    c.use_key = true;
                    if !c.linked() {
                        return fail("Введите службу и учётную запись");
                    }
                    let dest = if c.cli() {
                        if c.executable.is_empty() {
                            &c.protocol
                        } else {
                            &c.executable
                        }
                    } else {
                        &c.url
                    };
                    if !desktop::alert(
                        "Использовать эту запись как API-ключ?",
                        &format!(
                            "{} / {}\nПолучатель ключа · {} ({})",
                            c.key_service, c.key_account, c.name, dest
                        ),
                        "Привязать",
                    ) {
                        return Ok(());
                    }
                    if c.key()?.trim().is_empty() {
                        return fail("В записи нет ключа");
                    }
                }
                if c.use_key != self.st.conn().use_key {
                    c.models.clear();
                    c.efforts.clear();
                    if !c.model.is_empty() {
                        c.models.push(c.model.clone())
                    }
                }
                self.clear_meter(&c.id);
                *self
                    .st
                    .connections
                    .iter_mut()
                    .find(|r| r.id == self.st.selected)
                    .unwrap() = c;
                self.st.reset_access();
                self.save()?;
                self.render();
                if matches!(a, "login" | "status") {
                    let signin = a == "login";
                    self.emit(
                        "auth",
                        if signin {
                            "Завершите вход в браузере…"
                        } else {
                            "Проверяю вход…"
                        }
                        .into(),
                    );
                    self.async_work(move |j| {
                        let result = if signin {
                            login::login(&j.c, j.stop)
                        } else {
                            login::status(&j.c, j.stop)
                        };
                        Ok(Event::Data(
                            json!({"auth":result.unwrap_or_else(|e|e.to_string())}),
                        ))
                    })
                } else {
                    self.load_meter(false);
                    self.emit("notice", "Подключение сохранено".into())
                }
                return Ok(());
            }
            "models" => {
                self.async_work(|mut j| {
                    j.root = data();
                    j.p.timeout = 35;
                    if j.c.protocol == "codex" {
                        let (models, levels) = api::codex_catalog()?;
                        return Ok(Event::Data(json!({"models":models,"efforts":levels})));
                    }

                    if j.c.protocol == "gateway" {
                        return Ok(Event::Data(gateway::catalog(&j)?));
                    }
                    let (models, levels) = api::catalog(&j)?;
                    Ok(Event::Data(json!({"models":models,"efforts":levels})))
                });
                return Ok(());
            }
            "model" => {
                let name = s(&v["x"]["model"]).trim();
                if name.is_empty() && !self.st.conn().cli() {
                    return fail("Введите ID модели");
                }
                if name.starts_with('-') || name.contains(['\n', '\r']) {
                    return fail("Проверьте ID модели");
                }
                let k = self.st.selected.clone();
                let c = self.st.connections.iter_mut().find(|r| r.id == k).unwrap();
                if c.protocol == "agy" {
                    (c.model, c.effort) = agy::selection(c, name, s(&v["x"]["effort"]));
                } else {
                    c.model = name.into();
                    c.effort = effort::select(c, name, s(&v["x"]["effort"]));
                    if !name.is_empty() && !c.models.contains(&c.model) {
                        c.models.push(c.model.clone())
                    }
                }
                self.emit("dismiss", Value::Null);
            }
            "grantCommands" | "grantFolder" | "revokeFolder" => {
                if !self.st.prefs.build
                    || self.st.conn().protocol != "agy"
                    || !Path::new(&root).is_dir()
                {
                    return fail("Откройте проект в режиме «Правки» с Antigravity");
                }
                let grants = &mut self.st.prefs.grants;
                match a {
                    "grantCommands" => {
                        let lines = agy::Grants::parse(x)?;
                        if !lines.is_empty()&&!desktop::alert("Разрешить команды Antigravity?",&format!("CLI сможет выполнять команды по этим правилам без отдельных запросов в режиме «Правки». Команды могут менять файлы и обращаться к сети.\n{}",lines.join("\n")),"Разрешить"){return Ok(())}
                        grants.commands = lines;
                    }
                    "grantFolder" => {
                        if grants.folders.len() >= 5 {
                            return fail("До пяти дополнительных папок");
                        }
                        let Some(path) = desktop::choose(true, None) else {
                            return Ok(());
                        };
                        let dir = Path::new(&path).canonicalize()?;
                        if !dir.is_dir() || dir.parent().is_none() || dir == home() {
                            return fail("Выберите отдельную рабочую папку");
                        }
                        if grants.folders.contains(&dir) {
                            return Ok(());
                        }
                        if !desktop::alert("Дать Antigravity доступ к папке?",&format!("В режиме «Правки» агент сможет читать и изменять файлы в {} и передавать их содержимое провайдеру.",dir.display()),"Разрешить"){return Ok(())}
                        grants.folders.push(dir);
                    }
                    _ => grants.folders.retain(|d| d != Path::new(x)),
                }
                self.render();
                self.emit("notice", "Доступ обновлён".into());
                return Ok(());
            }
            "access" => {
                if root.is_empty() && x == "full" {
                    return fail("Сначала выберите проект");
                }
                if !matches!(x, "ask" | "auto" | "full") {
                    return fail("Неизвестный режим");
                }
                if x=="full"&&!desktop::alert("Разрешить полный доступ?", &format!("{} · {}\nВ режиме «Правки» агент сможет выполнять команды без подтверждения, изменять и удалять файлы вне проекта и передавать данные в сеть. Доступ действует до смены проекта, подключения или перезапуска.",self.st.conn().name,root),"Разрешить полный доступ"){return Ok(())}
                self.st.prefs.access = x.into();
                self.st.rights.insert(
                    format!("{}:{}", self.st.selected, root),
                    if x == "full" { "ask" } else { x }.into(),
                );
            }
            "pref" => {
                validate_limit(x, &v["value"])?;
                let mut p = json!(self.st.prefs);
                if p.get(x).is_none() || matches!(x, "access" | "reference" | "whisper_model") {
                    return fail("Недопустимый параметр");
                }
                if matches!(x, "auto_team" | "helper_files") && v["value"] == true {
                    let msg = if x == "auto_team" {
                        "Codex сможет предложить до двух внешних помощников из включённых движков. Они получат подзадачи. В режиме «Правки» можно сохранить их модули в проект. Вызовы могут оплачиваться отдельно."
                    } else {
                        "Помощники ручного состава смогут читать файлы проекта. Их содержимое может передаваться выбранным провайдерам."
                    };
                    if !desktop::alert("Разрешить помощь других моделей?", msg, "Разрешить")
                    {
                        return Ok(());
                    }
                    if x == "auto_team" {
                        p["team_on"] = true.into();
                        p["team"] = json!([])
                    }
                }
                if x == "macax"
                    && v["value"] == true
                    && !desktop::alert(
                        "Разрешить управление Mac?",
                        "Только в режиме «Правки». Используется установленный отдельно MCP-сервер MacAX.",
                        "Разрешить",
                    )
                {
                    return Ok(());
                }
                if matches!(x, "team_on" | "auto_team") && v["value"] == true {
                    p["image_mode"] = false.into();
                }
                p[x] = v["value"].clone();
                let mut p: Prefs = serde_json::from_value(p)?;
                if x == "dark" {
                    p.theme.clear()
                }
                if !p.build {
                    p.macax = false
                }
                if x == "image_provider" && p.image_provider != self.st.prefs.image_provider {
                    p.reference.clear();
                    p.image_model.clear()
                }
                if p.build {
                    p.grants = self.st.prefs.grants.clone()
                }
                self.st.prefs = p;
                if matches!(x, "test_chats" | "disable_index") {
                    self.background_index()
                }
            }
            "imageModel" => {
                self.st.prefs.image_model = images::selected(&self.st.prefs.image_provider, x)?;
            }
            "imageModels" => {
                let c = self
                    .st
                    .connections
                    .iter()
                    .find(|c| {
                        c.id == self.st.prefs.image_provider
                            && matches!(c.id.as_str(), "openai" | "google")
                    })
                    .cloned()
                    .ok_or("Нет профиля для изображений")?;
                self.async_work(move |mut j| {
                    j.c = c;
                    j.root = data();
                    let (models, levels) = api::catalog(&j)?;
                    Ok(Event::Data(
                        json!({"models":models,"efforts":levels,"provider":j.c.id}),
                    ))
                });
                return Ok(());
            }
            "sample" => {
                if let Some(p) = desktop::choose(false, None) {
                    api::format(&read(Path::new(&p), 10 << 20)?)?;
                    self.st.prefs.reference = p
                }
            }
            "unsample" => self.st.prefs.reference.clear(),
            "whisper" => {
                if let Some(p) = desktop::choose(false, None) {
                    self.st.prefs.whisper_model = p
                }
            }
            "record" => {
                if self.st.current().original_draft.is_some() {
                    return fail(if self.st.prefs.english {
                        "Reset the custom prompt before dictating"
                    } else {
                        "Перед диктовкой сбросьте замену запроса"
                    });
                }
                if self.st.prefs.voice == "windows" {
                    return winvoice::system_dictation(self.st.prefs.english);
                }
                if self.st.prefs.voice == "whisper" {
                    winvoice::whisper_exe()?;
                    if !Path::new(&self.st.prefs.whisper_model).is_file() {
                        return fail("Выберите модель Whisper в настройках");
                    }
                }
                let j = self.start();
                self.dictating = true;
                self.handle(Event::Voice(j.stop, Box::new(Event::Ready)))?;
                return Ok(());
            }
            "git" => {
                if root.is_empty() {
                    return fail("Откройте проект");
                }
                self.clear_editor();
                self.async_work(move |j| {
                    Ok(Event::Data(
                        json!({"diff":tools::git(&j,v["x"]=="staged")?}),
                    ))
                });
                return Ok(());
            }
            "files" => {
                if root.is_empty() {
                    return fail("Откройте проект");
                }
                let names = tools::list(Path::new(&root), x)?;
                self.dirty = false;
                self.editor = None;
                self.emit("data", json!({"files":names,"dir":x}));
                return Ok(());
            }
            "open" => {
                let file = checked(Path::new(&root), x, false)?;
                let b = read(&file, 2 << 20)?;
                let content = std::str::from_utf8(&b)?;
                self.emit("data", json!({"file":x,"content":content}));
                self.dirty = false;
                self.editor = Some((x.into(), b));
                return Ok(());
            }
            "write" => {
                let (name, b) = self.editor.as_ref().ok_or("Сначала откройте файл")?;
                if s(&v["name"]) != name {
                    return fail("Файл изменился");
                }
                let file = checked(Path::new(&root), name, false)?;
                if desktop::alert(
                    "Сохранить правки?",
                    &file.display().to_string(),
                    "Сохранить",
                ) {
                    write(&file, x.as_bytes(), Some(b))?;
                    self.editor = Some((name.clone(), x.as_bytes().to_vec()));
                    self.dirty = false;
                    self.emit("saved", Value::Null);
                    self.emit("notice", "Сохранено".into())
                }
                return Ok(());
            }
            "page" => {
                let url = x.to_owned();
                if !self.st.prefs.web {
                    return fail("Сначала включите веб");
                }
                self.async_work(move |j| {
                    Ok(Event::Data(
                        json!({"page":short(&tools::page(&j,&url)?,8000)}),
                    ))
                });
                return Ok(());
            }
            _ => return Ok(()),
        }
        if self.st.current().root != root {
            self.clear_editor()
        }
        self.save()?;
        self.render();
        Ok(())
    }
}
fn main() {
    if let Err(e) = launch() {
        rfd::MessageDialog::new()
            .set_title("Чернушка · Windows")
            .set_description(format!(
                "{e}\nДля окна приложения нужен Microsoft Edge WebView2 Runtime."
            ))
            .show();
    }
}
fn launch() -> R<()> {
    if std::env::args().nth(1).as_deref() == Some("--version") {
        println!("Chernushka Rust {}", env!("CARGO_PKG_VERSION"));
        return Ok(());
    }
    private(&data())?;
    use std::os::windows::fs::OpenOptionsExt;
    let _lock = fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(false)
        .share_mode(0)
        .open(data().join(".lock"))?;
    let mut st = Store::open_or_restore(&path(), desktop::recover)?;
    if !matches!(st.prefs.voice.as_str(), "windows" | "whisper" | "tinyasr") {
        st.prefs.voice = DEFAULT_VOICE.into();
    }
    st.reset_access();
    desktop::run(st)
}

fn validate_limit(key: &str, value: &Value) -> R<()> {
    let range = match key {
        "timeout" => 0..=7200,
        "max_tokens" => 256..=16384,
        _ => return Ok(()),
    };
    if !value.as_u64().is_some_and(|n| range.contains(&n)) {
        return fail(&format!(
            "Недопустимое значение {key}. Допустимы целые числа от {} до {}",
            range.start(),
            range.end()
        ));
    }
    Ok(())
}

#[cfg(test)]
mod interface_tests {
    use super::*;
    #[test]
    fn numeric_preferences_respect_input_bounds() {
        for (key, min, max) in [("timeout", 0, 7200), ("max_tokens", 256, 16384)] {
            for n in [min, max] {
                assert!(validate_limit(key, &json!(n)).is_ok());
            }
            for invalid in [
                json!(min - 1),
                json!(max + 1),
                json!(300.5),
                json!(""),
                Value::Null,
            ] {
                assert!(validate_limit(key, &invalid).is_err());
            }
        }
        assert!(validate_limit("dark", &json!(true)).is_ok());
    }
    #[test]
    fn agy_picker_and_scoped_access() -> R<()> {
        let mut st = Store::default();
        st.activate("agy")?;
        let c = st.connections.iter_mut().find(|c| c.id == "agy").unwrap();
        c.models = agy::catalog("flash-low\tGemini Flash (Low)\nflash-high\tGemini Flash (High)")?;
        c.model = "flash-high".into();
        let html = ui::screen(&st);
        assert!(html.contains("data-levels='low,high'"));
        assert_eq!(html.matches("data-a='family'").count(), 1);
        assert!(!html.contains("data-a='grantFolder'"));
        st.prefs.build = true;
        st.prefs.grants.commands.push("cargo test".into());
        assert!(ui::screen(&st).contains("data-a='grantFolder'"));
        st.activate("codex")?;
        assert!(st.prefs.grants.commands.is_empty());
        Ok(())
    }
    #[test]
    fn shield_and_mode_stay_separate() {
        let mut st = Store::default();
        for provider in ["deepseek", "codex", "google"] {
            st.selected = provider.into();
            for build in [false, true] {
                st.prefs.build = build;
                for access in ["ask", "auto", "full"] {
                    st.prefs.access = access.into();
                    let view = ui::screen(&st);
                    let panel = view
                        .split("<dialog id='access'")
                        .nth(1)
                        .unwrap()
                        .split("</dialog>")
                        .next()
                        .unwrap();
                    assert_eq!(panel.matches("data-a='access'").count(), 3);
                    assert_eq!(panel.matches("aria-pressed='true'").count(), 1);
                    assert!(panel.contains("Полный доступ"));
                    let mode = view
                        .split("<dialog id='mode'")
                        .nth(1)
                        .unwrap()
                        .split("</dialog>")
                        .next()
                        .unwrap();
                    assert_eq!(mode.matches("data-k='build'").count(), 2);
                    assert!(!mode.contains("access") && !mode.contains("checkbox"));
                    assert!(view.contains("id='mic' data-a='record'"));
                    assert!(view.contains("С чего начнём?"));
                }
            }
        }
    }
    #[test]
    fn imported_text_cannot_supply_buttons() {
        let mut st = Store::default();
        st.chat().turns.push(Turn {
            prompt: "🐈 ЗАПРОС".into(),
            answer: "</div><button data-a='send'> **слово**".into(),
            ..Default::default()
        });
        assert!(ui::global(&st, "запрос").contains("data-a='select'"));
        assert!(ui::global(&st, "СЛОВО").contains("data-a='select'"));
        let html = ui::screen(&st);
        assert!(html.contains("&lt;button"));
        assert!(!html.contains("<button data-a='send'>"));
        assert_eq!(html.matches("id='send' data-a='send'").count(), 1);
        assert_eq!(ui::global(&st, "абракадабра"), "Ничего не найдено");
    }
    #[test]
    fn cancelled_dictation_does_not_replace_next_job() {
        let (tx, rx) = std::sync::mpsc::channel();
        let mut app = App::new((), (), Store::default(), tx, rx);
        app.dictating = true;
        let old = Arc::new(AtomicBool::new(false));
        app.handle(Event::Voice(
            old,
            Box::new(Event::Speech("прошлая запись".into())),
        ))
        .unwrap();
        assert!(app.dictating);
        assert_eq!(app.st.prefs.voice, DEFAULT_VOICE);
    }
    #[test]
    #[ignore = "requires local whisper-cli and a WAV fixture"]
    fn local_whisper() -> R<()> {
        let (tx, rx) = std::sync::mpsc::channel();
        let app = App::new((), (), Store::default(), tx, rx);
        let mut app = app;
        app.st.prefs.voice = "whisper".into();
        let file = std::env::var("TEST_WAV")?;
        let text = winvoice::transcribe(&app.job(), &file)?;
        assert!(text.to_lowercase().contains("код"));
        Ok(())
    }
}
