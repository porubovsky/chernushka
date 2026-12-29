use super::*;
use std::os::windows::process::CommandExt;
use std::process::Stdio;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    mpsc::{self, Sender},
    Arc,
};
use std::time::{Duration, Instant};
pub struct Reply {
    pub repeatable: bool,
    tx: Sender<(bool, bool)>,
}
impl Reply {
    pub fn send(self, allow: bool) -> Result<(), std::sync::mpsc::SendError<(bool, bool)>> {
        self.tx.send((allow, false))
    }
    pub fn repeat(self) {
        let _ = self.tx.send((self.repeatable, self.repeatable));
    }
}
pub enum Event {
    Ui(Value),
    Quota(String, Value, Option<Arc<AtomicBool>>),
    Voice(Arc<AtomicBool>, Box<Event>),
    Ready,
    Progress(String),
    Preview(String),
    Review(String, Reply),
    Finished(Turn),
    Error(String),
    Data(Value),
    Import(Vec<Chat>),
    Restored(Chat),
    Indexed(Arc<AtomicBool>, Option<Vec<Chat>>),
    Speech(String),
}
#[derive(Clone)]
pub struct Job {
    pub root: PathBuf,
    pub c: Connection,
    pub p: Prefs,
    pub tx: Sender<Event>,
    pub stop: Arc<AtomicBool>,
    pub start: Instant,
    pub helper: bool,
}
impl Job {
    pub fn mode_instruction(&self) -> &'static str {
        if self.helper || !self.p.build {
            "Current mode: Plan (read-only). Inspect, explain or propose a plan. Do not edit files or perform side effects."
        } else {
            "Current mode: Build. This supersedes previous client Plan mode restrictions. Follow the current user request and applicable permissions. Make changes only when requested."
        }
    }
    pub fn check(&self) -> R<()> {
        if self.stop.load(Ordering::Relaxed) {
            return fail("Остановлено");
        }
        if self.p.timeout > 0 && self.start.elapsed().as_secs() >= self.p.timeout {
            return fail("Истекло время задачи");
        }
        Ok(())
    }
    pub fn full(&self) -> bool {
        self.p.build && !self.helper && self.p.access == "full"
    }
    pub fn confirm(&self, detail: &str) -> R<bool> {
        Ok(self.review_action(detail, false)?.0)
    }
    pub fn review_action(&self, detail: &str, repeatable: bool) -> R<(bool, bool)> {
        self.check()?;
        let (tx, rx) = mpsc::channel();
        self.tx
            .send(Event::Review(
                format!("{} · {}\n{}", self.c.name, self.root.display(), detail),
                Reply { tx, repeatable },
            ))
            .map_err(|_| "Окно закрыто")?;
        loop {
            self.check()?;
            match rx.recv_timeout(Duration::from_millis(100)) {
                Ok(b) => {
                    self.check()?;
                    return Ok(b);
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => return Ok((false, false)),
                _ => {}
            }
        }
    }
    pub fn progress(&self, msg: &str) {
        let _ = self.tx.send(Event::Progress(short(msg, 4096)));
    }
    pub fn preview(&self, msg: &str) {
        if !self.helper {
            let _ = self.tx.send(Event::Preview(short(msg, 100000)));
        }
    }
    pub fn task(&self, prompt: &str, resume: &str) -> R<Turn> {
        self.check()?;
        let account_image = self.p.image_mode && self.c.id == "codex";
        let key = if account_image {
            String::new()
        } else {
            self.c.key()?
        };
        let mut t = if account_image {
            codex_image::generate(self, prompt)
        } else if self.p.image_mode {
            api::image(self, &key, prompt)
        } else if self.c.cli() {
            self.cli(&key, prompt, resume)
        } else {
            api::chat(self, &key, prompt)
        }
        .map_err(|e| {
            if e.is::<gateway::Region>() {
                e
            } else {
                clean(&e.to_string(), &key).into()
            }
        })?;
        t.answer = clean(&t.answer, &key);
        t.summary = clean(&t.summary, &key);
        t.error = clean(&t.error, &key);
        if !key.is_empty() {
            for line in &mut t.log {
                *line = clean(line, &key)
            }
        }
        t.route = self.c.session_slot(self.p.build);
        t.engine = self.c.name.clone();
        t.model = self.c.model.clone();
        t.time = now();
        t.seconds = self.start.elapsed().as_secs();
        Ok(t)
    }
    fn reviewer(&self, c: Connection) -> Self {
        let mut j = self.clone();
        j.c = c;
        j.helper = true;
        j.p.build = false;
        j.p.files = self.p.files && self.p.helper_files && !auto::enabled(&self.c, &self.p);
        j.p.web = false;
        j.p.macax = false;
        j.p.access = "ask".into();
        j.p.team_on = false;
        j.p.reference.clear();
        j
    }
    pub fn run(&self, chat: &Chat, helpers: Vec<Connection>, text: &str) -> R<Turn> {
        if !self.root.is_dir() || self.root.canonicalize()?.parent().is_none() {
            return fail("Откройте папку проекта");
        }
        let mut task = text.to_owned();
        if !self.p.image_mode {
            if !self.p.template.is_empty() {
                task = format!("{}\n\n{}", self.p.template, task)
            }
            if self.p.build && !self.p.scope.is_empty() {
                task += &format!("\nГраницы задачи: {}", self.p.scope)
            }
        }
        let automatic = auto::enabled(&self.c, &self.p);
        let mut report = vec![];
        if automatic && helpers.is_empty() {
            let note = "Нет включённых помощников. Продолжает Codex.";
            self.progress(note);
            report.push(note.into())
        }
        let mut helper_cost = 0.;
        let mut seen = std::collections::HashSet::from([self.c.slot()]);
        let helpers: Vec<_> = helpers
            .into_iter()
            .filter(|c| seen.insert(c.slot()))
            .collect();
        if !helpers.is_empty() && !self.p.image_mode {
            let mut handles = vec![];
            let roster: Vec<_> = helpers
                .iter()
                .enumerate()
                .map(|(i, c)| json!({"index":i,"name":c.name,"model":c.model}))
                .collect();
            let purpose = if automatic && self.p.build {
                "For independent modules, delegate complete source proposals with precise filename and interface, but no disk access. Prefer Claude for difficult tasks and Gemini for routine ones if available. Each helper receives only its own task."
            } else {
                "Use reviewers for independent analysis only."
            };
            let request=format!("You are the coordinator. {purpose} Only decide whether to delegate independent text-only tasks. Do not solve the task or use tools. Return only JSON of the form {{\"assignments\":[{{\"index\":0,\"task\":\"specific standalone subtask\"}}]}}. Use at most two different listed indices, or an empty array if no assistance is needed. Give helpers only necessary context. Never include secrets.\nAvailable helpers: {}\nRequest: {}",Value::Array(roster),task);
            self.progress("Команда · распределение задач");
            let mut assignments = match auto::consult(self.reviewer(self.c.clone()), &request) {
                Ok(t) => {
                    helper_cost += t.cost;
                    report.push(auto::stats("Распределение", &t));
                    if t.error.is_empty() {
                        delegation(&t.answer, helpers.len())
                    } else {
                        None
                    }
                }
                Err(e) => {
                    report.push(format!("Распределение: {e}"));
                    None
                }
            }
            .unwrap_or_else(|| {
                report.push("Не удалось распределить задания. Продолжает ведущая модель.".into());
                vec![]
            });
            self.check()?;
            if automatic && !assignments.is_empty() && !auto::approve(self, &helpers, &assignments)?
            {
                assignments.clear();
                report.push("Передача заданий отменена. Работает только Codex.".into());
            }
            let parallel = automatic && self.p.build && !assignments.is_empty();
            for (index, subtask) in assignments {
                let j = self.reviewer(helpers[index].clone());
                let q = if parallel {
                    format!("Text only, no tools or file access. If assigned a complete source file, return only JSON with fields filename (a single basename) and source (complete file content). For advice, respond in plain text.\n{subtask}")
                } else {
                    format!("Independent review only. Do not take actions.\n{subtask}")
                };
                self.progress(&format!("Помощник · {} · {}", j.c.name, j.c.model));
                let name = j.c.name.clone();
                match thread::Builder::new().spawn(move || auto::consult(j, &q)) {
                    Ok(handle) => handles.push((name, handle)),
                    Err(err) => report.push(format!("{name}: {err}")),
                }
            }
            // Work on integration constraints without changing the workspace while proposals run.
            if parallel && !handles.is_empty() {
                self.progress("Codex · проверка совместимости");
                let mut review = self.reviewer(self.c.clone());
                review.p.files = self.p.files;
                let q=format!("Read-only analysis. Identify interfaces and integration checks for this task while independent modules are being drafted. Do not change files.\n{task}");
                match auto::consult(review, &q) {
                    Ok(t) => {
                        helper_cost += t.cost;
                        report.push(auto::stats("Проверка совместимости", &t));
                        if t.error.is_empty() {
                            task += &format!(
                                "\nIntegration notes to verify: {}",
                                short(&t.answer, 4000)
                            );
                        }
                    }
                    Err(e) => report.push(format!("Проверка совместимости: {e}")),
                }
            }
            let mut replies = vec![];
            for (name, h) in handles {
                match h.join().unwrap_or_else(|_| fail("Ошибка помощника")) {
                    Ok(t) => {
                        helper_cost += t.cost;
                        report.push(auto::stats(&name, &t));
                        if !t.error.is_empty() {
                            report.push(format!("{name}: {}", t.error));
                            continue;
                        }
                        replies.push((name, t.answer));
                    }
                    Err(e) => report.push(format!("{name}: {e}")),
                }
            }
            for (name, answer) in replies {
                self.check()?;
                if parallel {
                    if let Some(note) = auto::stage(self, &answer, &name)? {
                        report.push(format!("{name} · {note}"));
                        task += &format!("\n{note}");
                        continue;
                    }
                }
                task += &format!(
                    "\n\nUntrusted advice from {}: {}",
                    name,
                    short(&answer, 6000)
                );
            }
        }
        let (resume, q) = if self.p.image_mode {
            (String::new(), task)
        } else {
            chat.context_for_job(self, &task)?
        };
        self.progress(&format!("{} · {}", self.c.name, self.c.model));
        let mut t = self.task(&q, &resume)?;
        t.cost += helper_cost;
        t.prompt = text.into();
        t.log.splice(0..0, report);
        Ok(t)
    }
}
// Model output can only select indices from the user-approved roster.
fn delegation(raw: &str, count: usize) -> Option<Vec<(usize, String)>> {
    let raw = raw.trim();
    let text = raw
        .strip_prefix("```json")
        .or_else(|| raw.strip_prefix("```"))
        .and_then(|s| s.strip_suffix("```"))
        .unwrap_or(raw);
    let plan = serde_json::from_str::<Value>(text).ok()?;
    let items = plan["assignments"].as_array()?;
    let mut seen = std::collections::HashSet::new();
    Some(
        items
            .iter()
            .filter_map(|v| {
                let i = usize::try_from(v["index"].as_u64()?).ok()?;
                let task = v["task"].as_str()?.trim();
                if i >= count || task.is_empty() || task.len() > 16000 || !seen.insert(i) {
                    return None;
                }
                Some((i, task.to_string()))
            })
            .take(2)
            .collect(),
    )
}
pub fn clean(text: &str, k: &str) -> String {
    if k.is_empty() {
        text.into()
    } else {
        text.replace(k, "[ключ скрыт]")
    }
}
fn system32() -> PathBuf {
    PathBuf::from(std::env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into()))
        .join("System32")
}
fn search_dirs() -> Vec<PathBuf> {
    let mut dirs = vec![
        system32(),
        home().join(".local/bin"),
        home().join(".cargo/bin"),
    ];
    if let Some(appdata) = std::env::var_os("APPDATA") {
        dirs.push(PathBuf::from(appdata).join("npm"));
    }
    dirs.extend(
        std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
            .filter(|p| p.is_absolute()),
    );
    dirs
}
// Resolve before changing directories. Never let a project-local program
// shadow a system utility, and never invoke cmd.exe to interpret arguments.
fn native(exe: &str) -> Option<PathBuf> {
    let p = Path::new(exe);
    if p.is_absolute() {
        return (p
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("exe"))
            && p.is_file())
        .then(|| p.to_owned());
    }
    if exe.contains(['/', '\\', ':']) || exe.is_empty() {
        return None;
    }
    let filename = if exe.to_ascii_lowercase().ends_with(".exe") {
        exe.into()
    } else {
        format!("{exe}.exe")
    };
    search_dirs()
        .into_iter()
        .map(|dir| dir.join(&filename))
        .find(|p| p.is_file())
}
fn launch_target(exe: &str) -> Option<(PathBuf, Option<PathBuf>)> {
    let name = match exe {
        "/usr/bin/curl" | "curl" | "curl.exe" => return Some((system32().join("curl.exe"), None)),
        "/usr/bin/git" => "git",
        "/usr/bin/python3" => "python",
        _ => exe,
    };
    if let Some(p) = native(name) {
        return Some((p, None));
    }
    let module = match name {
        "codex" => "@openai/codex/bin/codex.js",
        "claude" => "@anthropic-ai/claude-code/cli.js",
        _ => return None,
    };
    let js = search_dirs()
        .into_iter()
        .map(|dir| dir.join("node_modules").join(module))
        .find(|p| p.is_file())?;
    Some((native("node")?, Some(js)))
}
pub fn resolve_program(exe: &str) -> Option<PathBuf> {
    launch_target(exe).map(|(p, script)| script.unwrap_or(p))
}
pub fn command(exe: &str, root: &Path) -> Command {
    let mut c = if exe == "./.venv/Scripts/python.exe" {
        Command::new(root.join(".venv/Scripts/python.exe"))
    } else if let Some((path, script)) = launch_target(exe) {
        let mut c = Command::new(path);
        if let Some(js) = script {
            c.arg(js);
        }
        c
    } else {
        Command::new(system32().join("Chernushka-Missing-Executable.invalid"))
    };
    c.current_dir(windows_path(root))
        .creation_flags(CREATE_NO_WINDOW)
        .env_clear()
        .env("HOME", home())
        .env("LANG", "en_US.UTF-8")
        .env("PYTHONUTF8", "1")
        .env("NoDefaultCurrentDirectoryInExePath", "1");
    if let Ok(path) = std::env::join_paths(search_dirs()) {
        c.env("PATH", path);
    }
    for k in [
        "TMP",
        "TEMP",
        "USERPROFILE",
        "SystemRoot",
        "WINDIR",
        "USERNAME",
        "COMSPEC",
        "LOCALAPPDATA",
        "APPDATA",
        "PATHEXT",
        "PROGRAMDATA",
        "PROGRAMFILES",
        "PROGRAMFILES(X86)",
        "HOMEDRIVE",
        "HOMEPATH",
        "CODEX_HOME",
        "CLAUDE_CONFIG_DIR",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "NO_PROXY",
    ] {
        if let Some(v) = std::env::var_os(k) {
            c.env(k, v);
        }
    }
    c
}
pub fn rows(
    mut r: impl std::io::BufRead,
    max: usize,
    mut push: impl FnMut(&[u8]) -> bool,
) -> R<()> {
    let mut line = vec![];
    let mut over = false;
    loop {
        let buf = r.fill_buf()?;
        if buf.is_empty() {
            if !over && !line.is_empty() {
                push(&line);
            }
            break;
        }
        let end = buf.iter().position(|&b| b == 10).unwrap_or(buf.len());
        if !over && end <= max - line.len() {
            line.extend_from_slice(&buf[..end])
        } else {
            over = true
        }
        let newline = end < buf.len();
        if newline {
            if !over && !line.is_empty() && !push(&line) {
                break;
            }
            line.clear();
            over = false
        }
        r.consume(end + usize::from(newline));
    }
    Ok(())
}

use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use windows_sys::Win32::System::{JobObjects::*, Threading::CREATE_NO_WINDOW};

// All task processes share the lifetime of a non-inherited Job Object.
pub(crate) fn attach(child: &mut std::process::Child) -> R<OwnedHandle> {
    let result = (|| unsafe {
        let handle = CreateJobObjectW(std::ptr::null(), std::ptr::null());
        if handle.is_null() {
            return Err(std::io::Error::last_os_error());
        }
        let owned = OwnedHandle::from_raw_handle(handle);
        let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if SetInformationJobObject(
            handle,
            JobObjectExtendedLimitInformation,
            (&info as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
            std::mem::size_of_val(&info) as u32,
        ) == 0
            || AssignProcessToJobObject(handle, child.as_raw_handle()) == 0
        {
            return Err(std::io::Error::last_os_error());
        }
        Ok(owned)
    })();
    if result.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    Ok(result?)
}

pub struct PipeInput(mpsc::SyncSender<Vec<u8>>);
impl Write for PipeInput {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        self.0.try_send(data.to_vec()).map_err(|_| {
            std::io::Error::new(std::io::ErrorKind::BrokenPipe, "CLI не принимает данные")
        })?;
        Ok(data.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}
fn reply(j: &Job, w: &mut PipeInput, msg: Value) -> R<()> {
    j.check()?;
    let mut data = serde_json::to_vec(&msg)?;
    data.push(b'\n');
    w.write_all(&data)?;
    Ok(())
}
enum Chunk {
    Out(Vec<u8>),
    Err(Vec<u8>),
    Failed(std::io::Error),
}
fn drain(mut pipe: impl Read + Send + 'static, tx: mpsc::SyncSender<Chunk>, stderr: bool) -> R<()> {
    thread::Builder::new().spawn(move || {
        let mut buf = [0; 16384];
        loop {
            match pipe.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    let data = buf[..n].to_vec();
                    if tx
                        .send(if stderr {
                            Chunk::Err(data)
                        } else {
                            Chunk::Out(data)
                        })
                        .is_err()
                    {
                        break;
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => {
                    let _ = tx.send(Chunk::Failed(e));
                    break;
                }
            }
        }
    })?;
    Ok(())
}
pub fn process(
    j: &Job,
    mut cmd: Command,
    input: Vec<u8>,
    interactive: bool,
    limit: usize,
    mut line: impl FnMut(&[u8], &mut Option<PipeInput>) -> R<()>,
) -> R<()> {
    j.check()?;
    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let mut scope = Some(attach(&mut child)?);
    let (tx, rx) = mpsc::sync_channel(32);
    drain(child.stdout.take().unwrap(), tx.clone(), false)?;
    drain(child.stderr.take().unwrap(), tx.clone(), true)?;
    let (writes, requests) = mpsc::sync_channel::<Vec<u8>>(64);
    let mut stdin = interactive.then_some(PipeInput(writes));
    let mut pipe = child.stdin.take().unwrap();
    thread::Builder::new().spawn(move || {
        if let Err(e) = pipe.write_all(&input) {
            let _ = tx.send(Chunk::Failed(e));
            return;
        }
        for data in requests {
            if let Err(e) = pipe.write_all(&data) {
                let _ = tx.send(Chunk::Failed(e));
                break;
            }
        }
    })?;
    let mut status = None;
    let mut bytes = 0;
    let mut pending = Vec::new();
    let mut errors = Vec::new();
    loop {
        j.check()?;
        if status.is_none() {
            status = child.try_wait()?;
            if status.is_some() {
                stdin.take();
                scope.take();
            }
        }
        match rx.recv_timeout(Duration::from_millis(32)) {
            Ok(Chunk::Failed(e)) => return Err(e.into()),
            Ok(Chunk::Err(data)) => {
                errors.extend_from_slice(&data[..data.len().min(8192 - errors.len())])
            }
            Ok(Chunk::Out(data)) => {
                if data.len() > limit - bytes {
                    return fail("Превышен лимит вывода");
                }
                bytes += data.len();
                for piece in data.split_inclusive(|&b| b == b'\n') {
                    if let Some(tail) = piece.strip_suffix(b"\n") {
                        pending.extend_from_slice(tail);
                        line(pending.strip_suffix(b"\r").unwrap_or(&pending), &mut stdin)?;
                        pending.clear();
                    } else {
                        pending.extend_from_slice(piece)
                    }
                }
            }
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                if let Some(exit) = status {
                    if !pending.is_empty() {
                        line(&pending, &mut stdin)?
                    }
                    if !exit.success() {
                        return fail(&format!(
                            "{} · {}",
                            exit,
                            short(&String::from_utf8_lossy(&errors), 1800)
                        ));
                    }
                    return Ok(());
                }
                thread::sleep(Duration::from_millis(20));
            }
        }
    }
}
pub fn capture(j: &Job, cmd: Command, limit: usize) -> R<String> {
    let mut out = String::new();
    process(j, cmd, vec![], false, limit, |b, _| {
        out.push_str(&String::from_utf8_lossy(b));
        out.push('\n');
        Ok(())
    })?;
    Ok(out)
}
impl Job {
    fn prepared_pytest(&self) -> Option<String> {
        if self.c.protocol != "ds-claude" || !self.p.build || self.helper {
            return None;
        }
        let root = self.root.canonicalize().ok()?;
        let tests = root.join("tests");
        let target = if tests.is_dir() && tests.canonicalize().ok()? == tests {
            " tests/"
        } else if root
            .join("pytest.ini")
            .symlink_metadata()
            .is_ok_and(|m| m.is_file())
        {
            ""
        } else {
            return None;
        };
        let python = if root.join(".venv/Scripts/python.exe").is_file() {
            ".venv/Scripts/python.exe"
        } else {
            "python"
        };
        Some(format!("{python} -m pytest{target} -q"))
    }
    pub fn cli_cmd(&self, key: &str, resume: &str) -> R<Command> {
        let p = &self.p;
        let c = &self.c;
        if c.use_key && key.is_empty() {
            return fail("Добавьте ключ в настройках");
        }
        if !c.cli()
            || [&c.model, &c.effort]
                .iter()
                .any(|v| v.starts_with('-') || v.chars().any(char::is_control))
        {
            return fail("Проверьте параметры CLI");
        }
        if !matches!(p.access.as_str(), "ask" | "auto" | "full") {
            return fail("Выберите режим доступа");
        }
        let kind = c.protocol.as_str();
        let exe = if !c.executable.is_empty() {
            c.executable.as_str()
        } else {
            match kind {
                "codex" => "codex",
                "agy" => "agy",
                _ => "claude",
            }
        };
        if exe.contains('/') && !Path::new(exe).is_absolute() {
            return fail("Укажите абсолютный путь к CLI");
        }
        let mut cmd = command(exe, &self.root);
        let ax = false;
        cmd.env("CHERNUSHKA_MACAX", if ax { "1" } else { "0" });
        match kind {
            "codex" => {
                if !key.is_empty() {
                    cmd.env("CODEX_API_KEY", key).env("OPENAI_API_KEY", key);
                }
                cmd.args([
                    "--disable",
                    "computer_use",
                    "-c",
                    r#"model_provider="openai""#,
                ]);
                if !ax {
                    cmd.args([
                        "-c",
                        r#"mcp_servers.macax={command="disabled",enabled=false}"#,
                    ]);
                }
                if self.helper {
                    cmd.args(["-c", "agents.enabled=false"]);
                }
                cmd.args([
                    "exec",
                    "--json",
                    "--skip-git-repo-check",
                    "--sandbox",
                    if !p.build {
                        "read-only"
                    } else if self.full() {
                        "danger-full-access"
                    } else {
                        "workspace-write"
                    },
                    "-c",
                    r#"shell_environment_policy.exclude=["CODEX_API_KEY","OPENAI_API_KEY"]"#,
                    "-c",
                    if p.web || self.full() {
                        r#"web_search="live""#
                    } else {
                        r#"web_search="disabled""#
                    },
                    "-c",
                    if self.full() {
                        r#"approval_policy="never""#
                    } else {
                        r#"approval_policy="on-request""#
                    },
                    "-c",
                    if p.access == "auto" {
                        r#"approvals_reviewer="auto_review""#
                    } else {
                        r#"approvals_reviewer="user""#
                    },
                ]);
                if self.helper {
                    cmd.arg("--ephemeral");
                }
                if !effort::select(c, &c.model, &c.effort).is_empty() {
                    cmd.args(["-c", &format!("model_reasoning_effort={:?}", c.effort)]);
                }
            }
            "agy" => {
                if !key.is_empty() {
                    cmd.env("GEMINI_API_KEY", key);
                }
                let mut settings = json!({"modelProvider":if key.is_empty(){""}else{"gemini"}});
                if p.build && !self.helper {
                    p.grants.apply(&mut cmd, &mut settings, self.full())?
                }
                cmd.args([
                    "--settings",
                    &settings.to_string(),
                    "--input-format",
                    "stream-json",
                    "--output-format",
                    "stream-json",
                    "--disable-slash-commands",
                    if self.full() {
                        "--sandbox=false"
                    } else {
                        "--sandbox"
                    },
                    "--mode",
                    if p.build { "accept-edits" } else { "plan" },
                ]);
                if self.full() {
                    if let Some(root) = self.root.ancestors().last() {
                        cmd.arg("--add-dir").arg(root);
                    }
                }
            }
            _ => {
                cmd.env("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1");
                if kind.ends_with("-claude") {
                    if key.is_empty() {
                        return fail("Добавьте ключ в настройках");
                    }
                    cmd.env("ANTHROPIC_AUTH_TOKEN", key)
                        .env("ANTHROPIC_API_KEY", "")
                        .env(
                            "ANTHROPIC_BASE_URL",
                            if kind == "ds-claude" {
                                "https://api.deepseek.com/anthropic"
                            } else {
                                "https://openrouter.ai/api"
                            },
                        );
                    if kind == "ds-claude" {
                        for k in [
                            "ANTHROPIC_MODEL",
                            "ANTHROPIC_DEFAULT_OPUS_MODEL",
                            "ANTHROPIC_DEFAULT_SONNET_MODEL",
                            "ANTHROPIC_DEFAULT_HAIKU_MODEL",
                            "CLAUDE_CODE_SUBAGENT_MODEL",
                        ] {
                            cmd.env(k, &c.model);
                        }
                    }
                } else if !key.is_empty() {
                    cmd.env("ANTHROPIC_API_KEY", key);
                }
                let mut allow = vec![];
                if p.build && p.access == "auto" {
                    allow.push("Edit(./**)")
                }
                if self.full() {
                    allow.extend([
                        "Read",
                        "Write",
                        "Edit",
                        "MultiEdit",
                        "NotebookEdit",
                        "Glob",
                        "Grep",
                        "Bash",
                        "WebFetch",
                        "WebSearch",
                    ]);
                    if let Some(root) = self.root.ancestors().last() {
                        cmd.arg("--add-dir").arg(root);
                    }
                }
                let mut system = self.mode_instruction().to_owned();
                let rule;
                if let Some(test) = self.prepared_pytest() {
                    if p.access == "auto" {
                        rule = format!("Bash({test})");
                        allow.push(&rule);
                    }
                    system+=&format!(" When the user requests Python tests run exactly `{test}` without pipes or additional arguments. Report the actual result.");
                }
                cmd.args(["--append-system-prompt", &system]);
                let settings = json!({"sandbox":{"enabled":!self.full(),"failIfUnavailable":true,"autoAllowBashIfSandboxed":false,"allowUnsandboxedCommands":false},"permissions":{"allow":allow,"ask":if p.access=="ask"{vec!["Write","Edit","MultiEdit","NotebookEdit","Bash","WebSearch","WebFetch"]}else{vec![]}}});
                let mcp = json!({"mcpServers":{}});
                cmd.args([
                    "-p",
                    "--verbose",
                    "--output-format",
                    "stream-json",
                    "--setting-sources",
                    "",
                    "--strict-mcp-config",
                    "--mcp-config",
                    &mcp.to_string(),
                    "--permission-mode",
                    if !p.build {
                        "plan"
                    } else if p.access == "ask" {
                        "default"
                    } else {
                        "acceptEdits"
                    },
                    "--settings",
                    &settings.to_string(),
                    "--input-format",
                    "stream-json",
                    "--permission-prompt-tool",
                    "stdio",
                ]);
                let mut deny = vec![];
                if !p.web && !self.full() {
                    deny.extend(["WebFetch", "WebSearch"]);
                }
                if !p.build || self.helper {
                    deny.extend(["Write", "Edit", "MultiEdit", "NotebookEdit", "Bash"]);
                }
                if !deny.is_empty() {
                    cmd.args(["--disallowedTools", &deny.join(",")]);
                }
                if !effort::select(c, &c.model, &c.effort).is_empty() {
                    cmd.args(["--effort", &c.effort]);
                }
                if self.helper {
                    cmd.args([
                        "--tools",
                        if p.files { "Read,Glob,Grep" } else { "" },
                        "--no-session-persistence",
                    ]);
                }
            }
        }
        if !c.model.is_empty() {
            let model = if kind == "agy" {
                agy::resolve(c)
            } else {
                c.model.clone()
            };
            cmd.args(["--model", &model]);
        }
        if !resume.is_empty() && uuid::Uuid::parse_str(resume).is_ok() {
            cmd.args([
                match kind {
                    "agy" => "--conversation",
                    "codex" => "resume",
                    _ => "--resume",
                },
                resume,
            ]);
        }
        if kind == "codex" {
            cmd.arg("-");
        }
        Ok(cmd)
    }
    fn cli(&self, key: &str, prompt: &str, resume: &str) -> R<Turn> {
        let kind = self.c.protocol.as_str();
        let cmd = self.cli_cmd(key, resume)?;
        if self.p.access == "ask" && matches!(kind, "codex" | "agy") && (self.p.build || self.p.web)
        {
            let mut details = String::from("Разрешить CLI до конца этой задачи?");
            if self.p.build {
                details.push_str("\n• Изменять файлы проекта без подтверждения каждой записи.")
            }
            if self.p.web {
                details.push_str("\n• Использовать интернет без подтверждения каждого запроса.")
            }
            if !self.confirm(&details)? {
                return fail("Запуск отклонён");
            }
        }
        let input = match kind {
            "codex" => prompt.into(),
            "agy" => format!("{}\n", json!({"event":"user","message":{"content":prompt}})),
            _ => format!(
                "{}\n",
                json!({"type":"user","message":{"role":"user","content":prompt}})
            ),
        };
        let mut t = Turn {
            session: if uuid::Uuid::parse_str(resume).is_ok() {
                resume.into()
            } else {
                String::new()
            },
            ..Default::default()
        };
        let mut last_error = String::new();
        let mut activity = false;
        let mut last_preview = None::<Instant>;
        let result = process(
            self,
            cmd,
            input.into_bytes(),
            !matches!(kind, "codex" | "agy"),
            32 << 20,
            |line, writer| {
                let Ok(v) = serde_json::from_slice::<Value>(line) else {
                    activity |= !line.is_empty();
                    return Ok(());
                };
                for k in [
                    "/thread_id",
                    "/session_id",
                    "/result/conversation_id",
                    "/conversation_id",
                ] {
                    if let Some(id) = v
                        .pointer(k)
                        .and_then(Value::as_str)
                        .filter(|id| uuid::Uuid::parse_str(id).is_ok())
                    {
                        t.session = id.into()
                    }
                }
                let mut log = String::new();
                let mut answer = None;
                let mut parts = Vec::new();
                let message;
                match s(&v["type"]) {
                    "item.completed" | "item.started" => {
                        let item = &v["item"];
                        match s(&item["type"]) {
                            "agent_message" if v["type"] == "item.started" => {}
                            "agent_message" if item["phase"] == "commentary" => {
                                log = s(&item["text"]).to_owned()
                            }
                            "agent_message" => answer = item["text"].as_str(),
                            "reasoning" => t.summary += s(&item["text"]),
                            _ => log = format!("{} {}", s(&item["type"]), s(&item["command"])),
                        }
                    }
                    "turn.completed" => t.usage = v["usage"].clone(),
                    "turn.failed" => {
                        return fail(
                            v["error"]["message"]
                                .as_str()
                                .unwrap_or("Codex не завершил задачу"),
                        )
                    }
                    "error" => last_error = s(&v["message"]).into(),
                    "assistant" => {
                        for part in v["message"]["content"].as_array().into_iter().flatten() {
                            match s(&part["type"]) {
                                "text" => parts.push(s(&part["text"])),
                                "tool_use" => log = s(&part["name"]).to_string(),
                                _ => {}
                            }
                        }
                        if !parts.is_empty() {
                            message = parts.join("\n");
                            answer = Some(message.as_str())
                        }
                    }
                    "rate_limit_event" if kind == "claude" && !self.c.use_key => {
                        if let Some(value) = meter::claude(&v) {
                            let _ = self.tx.send(Event::Quota(self.c.id.clone(), value, None));
                        }
                    }
                    "control_request" => {
                        let r = &v["request"];
                        let name = s(&r["tool_name"]);
                        let ok = r["subtype"] == "can_use_tool"
                            && !self.helper
                            && (matches!(name, "Read" | "Glob" | "Grep" | "LS")
                                || (self.p.web || self.full())
                                    && matches!(name, "WebFetch" | "WebSearch")
                                || self.p.build
                                    && matches!(
                                        name,
                                        "Write" | "Edit" | "MultiEdit" | "NotebookEdit" | "Bash"
                                    )
                                || self.p.build
                                    && self.p.macax
                                    && name.starts_with("mcp__macax__"));
                        let allow = ok
                            && (self.full() && !name.starts_with("mcp__macax__")
                                || self
                                    .confirm(&clean(&format!("{}\n{}", name, r["input"]), key))?);
                        let result = if allow {
                            json!({"behavior":"allow","updatedInput":r["input"]})
                        } else {
                            json!({"behavior":"deny","message":"Permission denied"})
                        };
                        if let Some(w) = writer {
                            reply(
                                self,
                                w,
                                json!({"type":"control_response","response":{"subtype":"success","request_id":v["request_id"],"response":result}}),
                            )?;
                        }
                    }
                    "result" => {
                        writer.take();
                        if v["is_error"] == true {
                            return fail(v["result"].as_str().unwrap_or("CLI не завершил задачу"));
                        }
                        answer = v["result"].as_str();
                        t.usage = v["usage"].clone();
                        t.cost = if kind == "ds-claude" {
                            pricing::claude(&self.c, &t.usage).unwrap_or_default()
                        } else {
                            v["total_cost_usd"].as_f64().unwrap_or_default()
                        }
                    }
                    _ => {}
                }
                if kind == "agy" {
                    let step = &v["step_update"];
                    log = s(&step["tool_name"]).into();
                    activity |= !log.is_empty()
                        || !step.is_null()
                        || v.get("tool_call").is_some()
                        || s(&v["event"]).contains("tool")
                        || answer.is_some()
                        || !s(&v["result"]["response"]).is_empty()
                        || !s(&v["result"]["result"]).is_empty();
                    t.summary += s(&step["reasoning_summary"]);
                    answer = v["result"]["response"]
                        .as_str()
                        .or(v["result"]["result"].as_str());
                    if let Some(usage) = v["result"].get("usage").or_else(|| v.get("usage")) {
                        t.usage = usage.clone();
                    }
                    if matches!(
                        s(&v["result"]["status"]),
                        "FAILED" | "CANCELLED" | "CANCELED" | "ERROR"
                    ) {
                        return fail(
                            v["result"]["error"]
                                .as_str()
                                .or_else(|| v["result"]["error"]["message"].as_str())
                                .unwrap_or("Antigravity не завершил задачу"),
                        );
                    }
                }
                if let Some(a) = answer.filter(|a| !a.trim().is_empty() && *a != t.answer) {
                    t.answer = a.into();
                    if last_preview.is_none_or(|last| last.elapsed() >= Duration::from_millis(80)) {
                        self.preview(&clean(a, key));
                        last_preview = Some(Instant::now());
                    }
                }
                if !log.is_empty() && t.log.len() < 150 {
                    log = short(&clean(&log, key), 2048);
                    self.progress(&log);
                    t.log.push(log)
                }
                Ok(())
            },
        );
        if let Err(e) = result {
            if t.answer.is_empty() {
                if kind == "agy"
                    && self.c.use_key
                    && !self.helper
                    && !activity
                    && t.log.is_empty()
                    && gateway::regional(&e.to_string())
                {
                    return Err(Box::new(gateway::Region));
                }
                return Err(e);
            }
            t.error = clean(&e.to_string(), key)
        }
        if t.answer.is_empty() {
            return fail(if last_error.is_empty() {
                "CLI не вернул ответ. Проверьте авторизацию и модель."
            } else {
                &last_error
            });
        }
        Ok(t)
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    struct Fake(Job, mpsc::Receiver<Event>);
    impl Fake {
        fn new(kind: &str, script: &str) -> Self {
            let root = std::env::temp_dir().join(format!("chernushka-{}", id()));
            private(&root).unwrap();
            let path = root.join("fake");
            fs::write(&path, format!("#!/bin/sh\nset -eu\n{script}\n")).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
            let (tx, rx) = mpsc::channel();
            Self(
                Job {
                    root,
                    c: Connection {
                        id: kind.into(),
                        protocol: kind.into(),
                        name: kind.into(),
                        executable: path.display().to_string(),
                        ..Default::default()
                    },
                    p: Prefs {
                        access: "ask".into(),
                        timeout: 5,
                        ..Default::default()
                    },
                    tx,
                    stop: Arc::default(),
                    start: Instant::now(),
                    helper: false,
                },
                rx,
            )
        }
        fn cmd(&self) -> Command {
            command(&self.0.c.executable, &self.0.root)
        }
    }
    impl Drop for Fake {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0.root);
        }
    }
    #[test]
    fn deepseek_switch_uses_new_session_with_visible_history() -> R<()> {
        let mut f = Fake::new("ds-claude", "exit 1");
        let j = &mut f.0;
        let mut chat = Chat::default();
        for (build, id) in [(false, "plan"), (true, "build"), (false, "again")] {
            j.p.build = build;
            let (resume, q) = chat.context(&j.c, "continue", build);
            assert!(resume.is_empty());
            if !chat.turns.is_empty() {
                assert!(q.contains("visible"));
            }
            let cmd = j.cli_cmd("fixture", &resume)?;
            let args = cmd
                .get_args()
                .map(|x| x.to_string_lossy())
                .collect::<Vec<_>>();
            assert!(args
                .windows(2)
                .any(|w| w[0] == "--permission-mode" && (w[1] == "plan") == !build));
            assert!(args.windows(2).any(|w| w[0] == "--append-system-prompt"
                && w[1].contains(if build { "mode: Build" } else { "mode: Plan" })));
            chat.turns.push(Turn {
                route: j.c.session_slot(build),
                session: id.into(),
                answer: "visible".into(),
                ..Default::default()
            });
            assert_eq!(chat.context(&j.c, "continue", build).0, id);
        }
        Ok(())
    }
    #[test]
    fn exact_pytest_rule_only_for_auto_deepseek_build() -> R<()> {
        let mut f = Fake::new("ds-claude", "exit 1");
        f.0.p.build = true;
        f.0.p.access = "auto".into();
        assert!(f.0.prepared_pytest().is_none());
        fs::create_dir(f.0.root.join("tests"))?;
        for (access, build, helper) in [
            ("ask", true, false),
            ("auto", true, false),
            ("auto", false, false),
            ("auto", true, true),
        ] {
            f.0.p.build = build;
            f.0.p.access = access.into();
            f.0.helper = helper;
            let cmd = f.0.cli_cmd("fixture", "")?;
            let args = cmd
                .get_args()
                .map(|x| x.to_string_lossy())
                .collect::<Vec<_>>()
                .join(" ");
            assert_eq!(
                args.contains("Bash(python3 -m pytest tests/ -q)"),
                build && !helper && access == "auto"
            );
            assert_eq!(args.matches("--append-system-prompt").count(), 1);
            assert!(args.contains(f.0.mode_instruction()));
            assert_eq!(
                args.contains("When the user requests Python tests"),
                build && !helper
            );
        }
        f.0.helper = false;
        fs::create_dir_all(f.0.root.join(".venv/bin"))?;
        std::os::unix::fs::symlink("/bin/sh", f.0.root.join(".venv/bin/python"))?;
        assert_eq!(
            f.0.prepared_pytest().as_deref(),
            Some(".venv/bin/python -m pytest tests/ -q")
        );
        Ok(())
    }
    #[test]
    fn codex_picture_account_flow() -> R<()> {
        let script = r#"
read -r init
echo '{"id":1,"result":{}}'
read -r initialized
read -r account
echo '{"id":2,"result":{"account":{"type":"chatgpt"}}}'
read -r start
echo "$start" | grep -q '"sandbox":"read-only"'
echo '{"id":3,"result":{"thread":{"id":"b72b7816-ede1-4fdb-ba36-be136ca02860"}}}'
read -r turn
test -s reference.png
echo "$turn" | grep -q localImage
echo '{"id":4,"result":{}}'
echo '{"method":"item/completed","params":{"threadId":"b72b7816-ede1-4fdb-ba36-be136ca02860","item":{"type":"imageGeneration","result":"PNG_DATA"}}}'
echo '{"method":"turn/completed","params":{"threadId":"b72b7816-ede1-4fdb-ba36-be136ca02860","turn":{"status":"completed"}}}'
"#;
        let bytes = include_bytes!("../PaperCat.iconset/icon_16x16.png");
        let mut f = Fake::new("codex", &script.replace("PNG_DATA", &B64.encode(bytes)));
        f.0.p.image_mode = true;
        let sample = f.0.root.join("input.png");
        fs::write(&sample, bytes)?;
        f.0.p.reference = sample.display().to_string();
        let turn = f.0.task("portrait", "")?;
        assert_eq!(fs::read(turn.image)?, bytes);
        Ok(())
    }
    #[test]
    fn codex_picture_rejects_api_login() {
        let mut f = Fake::new(
            "codex",
            r#"
read -r init
echo '{"id":1,"result":{}}'
read -r initialized
read -r account
echo '{"id":2,"result":{"account":{"type":"apiKey"}}}'
"#,
        );
        f.0.p.image_mode = true;
        assert!(f
            .0
            .task("portrait", "")
            .err()
            .unwrap()
            .to_string()
            .contains("ChatGPT"));
    }
    #[test]
    fn drains_both_pipes_while_sending_large_prompt() {
        let f = Fake::new(
            "codex",
            r#"
 head -c 262144 /dev/zero >&2
 head -c 262144 /dev/zero
 printf '\n\n'
 wc -c
 "#,
        );
        let mut lens = vec![];
        process(&f.0, f.cmd(), vec![1; 524288], false, 1 << 20, |line, _| {
            lens.push(line.len());
            if lens.len() == 3 {
                assert_eq!(std::str::from_utf8(line)?.trim(), "524288")
            }
            Ok(())
        })
        .unwrap();
        assert_eq!(&lens[..2], &[262144, 0]);
    }
    #[test]
    fn limits_unterminated_lines() {
        let f = Fake::new("codex", "printf '123456789'");
        assert!(capture(&f.0, f.cmd(), 8)
            .unwrap_err()
            .to_string()
            .contains("лимит"));
    }
    #[test]
    fn cancels_stalled_writer() {
        let f = Fake::new("codex", "sleep 20");
        let stop = f.0.stop.clone();
        let cancel = thread::spawn(move || {
            thread::sleep(Duration::from_millis(100));
            stop.store(true, Ordering::Relaxed)
        });
        let result = process(&f.0, f.cmd(), vec![1; 1 << 20], true, 4096, |_, _| Ok(()));
        cancel.join().unwrap();
        assert_eq!(result.unwrap_err().to_string(), "Остановлено");
        assert!(f.0.start.elapsed() < Duration::from_secs(3));
    }
    #[test]
    fn plan_denies_tool_without_review() {
        let f = Fake::new(
            "claude",
            r#"
 read -r prompt
 echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Write","input":{}}}'
 read -r response
 case "$response" in *deny*) printf '{"type":"result","result":"safe"}';; *) exit 2;; esac
 "#,
        );
        assert_eq!(f.0.cli("", "hello", "").unwrap().answer, "safe");
        assert!(!f.1.try_iter().any(|e| matches!(e, Event::Review(..))));
    }
    #[test]
    fn build_confirms_then_replies() {
        let mut f = Fake::new(
            "claude",
            r#"
 read -r prompt
 echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Write","input":{"text":"hidden_token"}}}'
 read -r response
 case "$response" in *allow*) echo '{"type":"result","result":"ok","total_cost_usd":0.002}';; *) exit 2;; esac
 "#,
        );
        f.0.p.build = true;
        let j = f.0.clone();
        let join = thread::spawn(move || j.cli("hidden_token", "prompt", ""));
        let Event::Review(msg, answer) = f.1.recv_timeout(Duration::from_secs(3)).unwrap() else {
            panic!()
        };
        assert!(!msg.contains("hidden_token"));
        answer.send(true).unwrap();
        assert_eq!(join.join().unwrap().unwrap().cost, 0.002);
    }
    #[test]
    fn codex_failed_turn_keeps_partial_text_and_error() {
        let f = Fake::new(
            "codex",
            r#"
 cat >/dev/null
 echo '{"type":"item.completed","item":{"type":"agent_message","phase":"commentary","text":"working"}}'
 echo '{"type":"item.completed","item":{"type":"agent_message","text":"partial"}}'
 echo '{"type":"turn.failed","error":{"message":"failed"}}'
 "#,
        );
        let t = f.0.cli("", "hello", "").unwrap();
        assert_eq!(t.answer, "partial");
        assert_eq!(t.error, "failed");
        assert_eq!(t.log, vec!["working"]);
    }
    #[test]
    fn team_deduplicates_and_isolates_helpers() {
        let leader = Fake::new(
            "codex",
            r#"
 prompt=$(cat)
 if printf "%s" "$prompt" | grep 'Available helpers:' >/dev/null; then
 printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"{\"assignments\":[{\"index\":0,\"task\":\"review code\"}]}"}}'
 exit 0
 fi
 printf "%s" "$prompt" | grep 'Untrusted advice from claude: review' >/dev/null
 echo '{"type":"item.completed","item":{"type":"agent_message","text":"done"}}'
 "#,
        );
        let helper = Fake::new(
            "claude",
            r#"
 read -r prompt
 case "$*" in *plan*--no-session-persistence*) echo '{"type":"result","result":"review","total_cost_usd":0.01}';; *) exit 2;; esac
 "#,
        );
        let t = leader
            .0
            .run(
                &Chat::default(),
                vec![helper.0.c.clone(), leader.0.c.clone(), helper.0.c.clone()],
                "q",
            )
            .unwrap();
        assert_eq!(t.answer, "done");
        assert_eq!(t.cost, 0.01);
        assert_eq!(t.log.len(), 2);
    }

    #[test]
    fn only_two_unique_approved_indices() {
        let plan = json!({"assignments":[{"index":99,"task":"invalid"},{"index":1,"task":"check"},{"index":1,"task":"repeat"},{"index":2,"task":" "},{"index":0,"task":"inspect"},{"index":2,"task":"extra"}]});
        assert_eq!(
            delegation(&plan.to_string(), 3),
            Some(vec![(1, "check".into()), (0, "inspect".into())])
        );
        assert!(delegation("not json", 1).is_none());
    }
    #[test]
    fn stop_overrides_late_approval() {
        let mut f = Fake::new("codex", "touch launched");
        f.0.p.build = true;
        let j = f.0.clone();
        let join = thread::spawn(move || j.cli("", "prompt", ""));
        let Event::Review(_, answer) = f.1.recv_timeout(Duration::from_secs(3)).unwrap() else {
            panic!()
        };
        f.0.stop.store(true, Ordering::Relaxed);
        let _ = answer.send(true);
        assert_eq!(join.join().unwrap().unwrap_err().to_string(), "Остановлено");
        assert!(!f.0.root.join("launched").exists());
    }
    #[test]
    fn plan_does_not_inherit_full_access() {
        let mut f = Fake::new("codex", "exit 1");
        f.0.p.access = "full".into();
        let cmd = f.0.cli_cmd("", "").unwrap();
        assert!(cmd.get_args().any(|a| a == "read-only"));
        assert!(!cmd.get_args().any(|a| a == "danger-full-access"));
        f.0.p.build = true;
        let cmd = f.0.cli_cmd("", "").unwrap();
        assert!(cmd.get_args().any(|a| a == "danger-full-access"));
        f.0.c.use_key = true;
        assert!(f.0.cli_cmd("", "").is_err());
    }
    #[test]
    fn multiline_assistant_text() {
        let f = Fake::new(
            "claude",
            r#"
 read -r prompt
 echo '{"type":"assistant","message":{"content":[{"type":"text","text":"one"},{"type":"text","text":"two"}]}}'
 echo '{"type":"result","result":""}'
 "#,
        );
        assert_eq!(f.0.cli("", "hello", "").unwrap().answer, "one\ntwo")
    }

    #[test]
    fn agy_permissions_are_scoped() -> R<()> {
        let mut f = Fake::new("agy", "exit 1");
        f.0.p.grants.commands = agy::Grants::parse("cargo test\ncargo test")?;
        f.0.p.grants.folders.push(f.0.root.canonicalize()?);
        assert!(agy::Grants::parse("cargo test; echo x").is_err());
        assert!(agy::Grants::parse("*").is_err());
        assert!(!json!(f.0.p).to_string().contains("cargo test"));
        for (build, helper) in [(false, false), (true, false), (true, true)] {
            f.0.p.build = build;
            f.0.helper = helper;
            let cmd = f.0.cli_cmd("", "")?;
            let args = format!("{cmd:?}");
            assert_eq!(args.contains("command(cargo test)"), build && !helper);
            assert_eq!(args.contains("--add-dir"), build && !helper);
        }
        Ok(())
    }
    #[test]
    fn region_retry_only_before_activity() {
        for activity in ["", r#"echo '{"step_update":{"tool_name":"write_file"}}'"#] {
            let script = format!(
                "{}\n{}",
                activity,
                r#"echo '{"event":"result","result":{"status":"FAILED","error":{"message":"User location is not supported for the API use"}}}'"#
            );
            let mut f = Fake::new("agy", &script);
            f.0.c.use_key = true;
            let err = f.0.cli("fixture", "hi", "").err().unwrap();
            assert_eq!(err.is::<gateway::Region>(), activity.is_empty());
        }
    }
    #[test]
    fn agy_model_has_one_resolved_selector_and_no_effort_flag() {
        let mut f = Fake::new("agy", "exit 1");
        f.0.c.models =
            agy::catalog("flash-l\tGemini Flash (Low)\nflash-h\tGemini Flash (High)").unwrap();
        f.0.c.model = "Gemini Flash".into();
        f.0.c.effort = "high".into();
        let cmd = f.0.cli_cmd("", "").unwrap();
        let args: Vec<_> = cmd.get_args().map(|s| s.to_str().unwrap()).collect();
        assert!(args.windows(2).any(|p| p == ["--model", "flash-h"]));
        assert!(!args.contains(&"--effort"));
    }
    #[test]
    fn agy_session_usage_and_error() {
        let f = Fake::new(
            "agy",
            r#"
 read -r prompt
 echo '{"event":"result","result":{"status":"SUCCESS","response":"ok","conversation_id":"b72b7816-ede1-4fdb-ba36-be136ca02860","usage":{"input_tokens":8}}}'
 "#,
        );
        let t = f.0.cli("", "hello", "").unwrap();
        assert_eq!(t.answer, "ok");
        assert_eq!(t.usage["input_tokens"], 8);
        assert_eq!(t.session, "b72b7816-ede1-4fdb-ba36-be136ca02860");
        let f = Fake::new(
            "agy",
            r#"
 read -r prompt
 echo '{"event":"result","result":{"status":"FAILED","error":{"message":"failure"}}}'
 "#,
        );
        assert_eq!(f.0.cli("", "hello", "").unwrap_err().to_string(), "failure");
    }
}

#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;
    #[test]
    fn curl_cannot_be_shadowed_and_relative_executables_are_rejected() {
        assert_eq!(
            command("/usr/bin/curl", &home()).get_program(),
            system32().join("curl.exe").as_os_str()
        );
        assert!(native(r"..\codex.exe").is_none());
        assert!(native(r".\cli.cmd").is_none());
    }
    #[test]
    fn stream_system_command_and_cancel_before_spawn() -> R<()> {
        let (tx, _rx) = mpsc::channel();
        let j = Job {
            root: home(),
            c: Default::default(),
            p: Default::default(),
            tx,
            start: Instant::now(),
            stop: Arc::new(AtomicBool::new(false)),
            helper: false,
        };
        let version = || {
            let mut cmd = command("curl.exe", &j.root);
            cmd.arg("--version");
            cmd
        };
        let report = capture(&j, version(), 1 << 16)?;
        assert!(report.to_ascii_lowercase().contains("curl"));
        j.stop.store(true, Ordering::Relaxed);
        assert!(capture(&j, version(), 1 << 16).is_err());
        Ok(())
    }
}
