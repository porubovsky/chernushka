use super::*;
pub const DEFAULT_VOICE: &str = if cfg!(feature = "dictation") { "tinyasr" } else { "windows" };
use crate::security_framework;
use std::os::windows::{
    fs::{MetadataExt, OpenOptionsExt},
    io::AsRawHandle,
};
use windows_sys::Win32::Storage::FileSystem::{
    GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION, FILE_ATTRIBUTE_REPARSE_POINT,
    FILE_FLAG_OPEN_REPARSE_POINT,
};
pub fn home() -> PathBuf {
    PathBuf::from(std::env::var_os("USERPROFILE").expect("USERPROFILE"))
}
pub fn appdata() -> PathBuf {
    std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .unwrap_or_else(|| home().join("AppData/Local"))
}
pub fn data() -> PathBuf {
    appdata().join("Chernushka Rust")
}
pub fn windows_path(path: &Path) -> PathBuf {
    if let Some(p) = path.to_str() {
        if let Some(s) = p.strip_prefix(r"\\?\UNC\") {
            return PathBuf::from(format!(r"\\{s}"));
        }
        if let Some(s) = p.strip_prefix(r"\\?\") {
            if s.as_bytes().get(1) == Some(&b':') {
                return PathBuf::from(s);
            }
        }
    }
    path.to_owned()
}
pub fn plain_dir(path: &Path) -> bool {
    fs::symlink_metadata(path)
        .is_ok_and(|m| m.is_dir() && m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0)
}
pub fn open_regular(path: &Path) -> std::io::Result<fs::File> {
    let f = fs::OpenOptions::new()
        .read(true)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)?;
    let m = f.metadata()?;
    if !m.is_file() || m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "Недопустимый файл или ссылка",
        ));
    }
    Ok(f)
}
pub fn unique_file(path: &Path) -> R<BY_HANDLE_FILE_INFORMATION> {
    let f = open_regular(path)?;
    let mut info = unsafe { std::mem::zeroed::<BY_HANDLE_FILE_INFORMATION>() };
    if unsafe { GetFileInformationByHandle(f.as_raw_handle(), &mut info) } == 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    if info.nNumberOfLinks != 1 {
        return fail("Файл имеет несколько ссылок");
    }
    Ok(info)
}
pub fn id() -> String {
    uuid::Uuid::new_v4().to_string()
}
pub fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
pub fn short(s: &str, n: usize) -> String {
    s.chars().take(n).collect()
}
pub fn s(v: &Value) -> &str {
    v.as_str().unwrap_or_default()
}
pub fn fail<T>(msg: &str) -> R<T> {
    Err(msg.to_string().into())
}
pub fn private(dir: &Path) -> R<()> {
    fs::DirBuilder::new().recursive(true).create(dir)?;
    if !plain_dir(dir) {
        return fail("Папка приложения является ссылкой");
    }
    Ok(())
}
pub fn write(path: &Path, bytes: &[u8], previous: Option<&[u8]>) -> R<()> {
    replace(path, bytes, previous, true)
}
fn replace(path: &Path, bytes: &[u8], previous: Option<&[u8]>, keep_mode: bool) -> R<()> {
    let parent = path.parent().ok_or("Нет папки")?;
    let tmp = parent.join(format!(".chernushka-{}", id()));
    let mut opts = fs::OpenOptions::new();
    opts.write(true).create_new(true);
    let mut f = opts.open(&tmp)?;
    let result = (|| -> R<()> {
        f.write_all(bytes)?;
        if let Some(old) = previous {
            let m = fs::symlink_metadata(path)?;
            if !m.is_file()
                || unique_file(path).is_err()
                || m.len() != old.len() as u64
                || fs::read(path)? != old
            {
                return fail("Файл изменился на диске. Откройте его заново.");
            }
            if keep_mode {
                f.set_permissions(m.permissions())?;
            }
        }
        f.sync_all()?;
        if previous.is_none() {
            fs::hard_link(&tmp, path)?;
        } else {
            fs::rename(&tmp, path)?
        }
        Ok(())
    })();
    let _ = fs::remove_file(tmp);
    result
}
pub fn checked(root: &Path, rel: &str, create: bool) -> R<PathBuf> {
    if !root.is_absolute()
        || root.parent().is_none()
        || root.canonicalize()? != root
        || rel.len() > 1024
    {
        return fail("Недопустимый путь");
    }
    let mut path = root.to_path_buf();
    let mut names = rel.split('/').peekable();
    while let Some(name) = names.next() {
        let n = name.to_lowercase();
        if n.is_empty()
            || n.starts_with('.')
            || n.ends_with(['.', ' '])
            || n.contains(['~', '*', '?', '<', '>', '"'])
            || matches!(
                n.split('.').next().unwrap_or("").trim_end(),
                "con" | "conin$" | "conout$" | "prn" | "aux" | "nul"
            )
            || (n.starts_with("com") || n.starts_with("lpt"))
                && n[3..].starts_with(|c: char| c.is_numeric())
            || n.contains([':', '\\'])
            || n.chars().any(|c| c.is_control())
            || [
                ".key",
                ".env",
                ".pem",
                ".p12",
                "secret",
                "credential",
                "password",
                "id_rsa",
                "id_ed25519",
                "node_modules",
                "__pycache__",
                "vendor",
            ]
            .iter()
            .any(|k| n.contains(k))
        {
            return fail("Закрытый путь");
        }
        path.push(name);
        match fs::symlink_metadata(&path) {
            Ok(m)
                if m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0
                    && (m.is_dir() || (m.is_file() && unique_file(&path).is_ok())) =>
            {
                ()
            }
            Err(e)
                if create && e.kind() == std::io::ErrorKind::NotFound && names.peek().is_none() =>
            {
                ()
            }
            _ => return fail("Файл недоступен или является ссылкой"),
        }
    }
    Ok(path)
}
pub fn read(path: &Path, max: u64) -> R<Vec<u8>> {
    let mut b = vec![];
    open_regular(path)?.take(max + 1).read_to_end(&mut b)?;
    if b.len() as u64 > max {
        return fail("Превышен размер файла");
    }
    Ok(b)
}
#[derive(Clone, Serialize, Deserialize, Default, Debug)]
#[serde(default)]
pub struct Connection {
    pub id: String,
    pub name: String,
    pub protocol: String,
    #[serde(rename = "baseURL")]
    pub url: String,
    pub model: String,
    pub effort: String,
    pub models: Vec<String>,
    pub efforts: HashMap<String, Vec<String>>,
    pub executable: String,
    pub use_key: bool,
    pub visible: Option<bool>,
    pub key_service: String,
    pub key_account: String,
    pub cache_rate: Option<f64>,
    pub json_mode: bool,
    pub input_rate: f64,
    pub output_rate: f64,
    pub device: String,
    pub fallback: String,
}
impl Connection {
    pub fn cli(&self) -> bool {
        matches!(
            self.protocol.as_str(),
            "codex" | "claude" | "agy" | "ds-claude" | "or-claude"
        )
    }
    pub fn key(&self) -> R<String> {
        if self.cli() && !self.use_key && !self.protocol.ends_with("-claude") {
            return Ok(String::new());
        }
        let (service, account) = if self.linked() {
            (self.key_service.as_str(), self.key_account.as_str())
        } else {
            (SERVICE, self.id.as_str())
        };
        match security_framework::passwords::get_generic_password(service, account) {
            Ok(v) => Ok(String::from_utf8(v)?),
            Err(e) if e.code() == -25300 && self.linked() => {
                fail("Связанная запись не найдена в Связке ключей")
            }
            Err(e) if e.code() == -25300 => Ok(String::new()),
            Err(e) => Err(e.into()),
        }
    }
    pub fn session_slot(&self, build: bool) -> String {
        if self.protocol == "gateway" {
            // Keep the connection ID for the engine index. A change of model
            // on the same deployment is safe; a changed recipient is not.
            format!("{}|gateway-v2|{}", self.id, workspace::destination(self))
        } else if self.cli() {
            format!("{}|{}", self.slot(), if build { "build" } else { "plan" })
        } else {
            self.slot()
        }
    }
    pub fn slot(&self) -> String {
        format!(
            "{}|{}|{}|{}",
            self.id,
            self.protocol,
            if self.protocol == "agy" {
                agy::resolve(self)
            } else {
                self.model.clone()
            },
            self.use_key
        )
    }
}
#[derive(Clone, Default, Serialize, Deserialize, Debug)]
#[serde(default)]
pub struct Turn {
    pub prompt: String,
    pub answer: String,
    pub summary: String,
    pub log: Vec<String>,
    pub engine: String,
    pub model: String,
    pub time: u64,
    pub seconds: u64,
    pub session: String,
    pub usage: Value,
    pub error: String,
    pub cost: f64,
    pub image: String,
    pub route: String,
}
#[derive(Clone, Default, Serialize, Deserialize, Debug)]
#[serde(default)]
pub struct Chat {
    pub replay: Option<workspace::Replay>,
    pub id: String,
    pub root: String,
    pub title: String,
    pub draft: String,
    pub original_draft: Option<String>,
    pub turns: Vec<Turn>,
    pub hidden: bool,
    pub updated: u64,
    pub imported: String,
    pub native: String,
    pub source: String,
}
impl Chat {
    pub fn context_for_job(&self, j: &Job, prompt: &str) -> R<(String, String)> {
        if j.p.fresh_request {
            return Ok((String::new(), prompt.into()));
        }
        if j.c.protocol == "gateway" {
            let text =
                self.gateway_context(&j.c, prompt, j.p.english, |notice| j.confirm(notice))?;
            return Ok((String::new(), text));
        }
        Ok(self.context(&j.c, prompt, j.p.build))
    }
    fn gateway_context(
        &self,
        c: &Connection,
        prompt: &str,
        en: bool,
        confirm: impl FnOnce(&str) -> R<bool>,
    ) -> R<String> {
        let route = c.session_slot(false);
        let old = c.slot();
        let mut chunks = vec![];
        let mut legacy = false;
        let mut left = 96 * 1024usize - 128;
        for t in self
            .turns
            .iter()
            .rev()
            .filter(|t| {
                (t.route == route || (!c.model.trim().is_empty() && t.route == old))
                    && t.image.is_empty()
                    && !t.answer.is_empty()
                    && t.error.is_empty()
            })
            .take(12)
        {
            legacy |= t.route == old;
            let mut part = format!("User: {}\nAssistant: {}\n", t.prompt, t.answer);
            if part.len() > left {
                let mut n = left;
                while !part.is_char_boundary(n) {
                    n -= 1
                }
                part.truncate(n)
            }
            left -= part.len();
            chunks.push(part);
            if left < 64 {
                break;
            }
        }
        if chunks.is_empty() {
            return Ok(prompt.into());
        }
        if legacy {
            // The old format records the model, not the deployment. Approval
            // applies to this request only and never rebinds stored turns.
            let device = if c.device.is_empty() {
                "default"
            } else {
                &c.device
            };
            let notice = if en {
                format!("Send history to this Gateway for this request?\n{}\nDevice: {device} · {}\n\nSome earlier messages have no saved destination. Allow only if you trust this address. Deny to send just the current request. Stop to cancel the task.",c.url,c.model)
            } else {
                format!("Передать историю этому шлюзу для текущего запроса?\n{}\nУстройство · {device} · {}\n\nУ части старых сообщений не сохранён адрес получателя. Разрешайте передачу только доверенному адресу. При отказе отправится только текущий запрос. Чтобы отменить задачу, нажмите «Остановить».",c.url,c.model)
            };
            if !confirm(&notice)? {
                return Ok(prompt.into());
            }
        }
        chunks.reverse();
        Ok(format!(
            "Previous conversation for context:\n{}\nCurrent request:\n{prompt}",
            chunks.concat()
        ))
    }
    pub fn context(&self, c: &Connection, prompt: &str, build: bool) -> (String, String) {
        let slot = c.slot();
        if c.protocol == "gateway" {
            return (
                String::new(),
                self.gateway_context(c, prompt, false, |_| Ok(false))
                    .unwrap_or_else(|_| prompt.into()),
            );
        }
        let mut resume = String::new();
        let mut history = self.turns.as_slice();
        if c.cli() {
            if let Some(i) = self
                .turns
                .iter()
                // Never skip over a mode change to resume an older session.
                .rposition(|t| {
                    t.route == slot
                        || t.route
                            .rsplit_once('|')
                            .is_some_and(|(base, _)| base == slot)
                })
                .filter(|&i| {
                    let t = &self.turns[i];
                    let imported = self.native == c.protocol
                        && !self.imported.is_empty()
                        && t.session == self.imported
                        && t.route == slot;
                    (imported || t.route == c.session_slot(build))
                        && t.error.is_empty()
                        && !t.session.is_empty()
                })
            {
                resume = self.turns[i].session.clone();
                history = &self.turns[i + 1..];
            } else if self.native == c.protocol
                && self.native == c.id
                && !c.use_key
                && !self.imported.is_empty()
                && self.turns.is_empty()
            {
                return (self.imported.clone(), prompt.into());
            }
        }
        let prev = history
            .iter()
            .rev()
            .filter(|t| {
                // Switching a Gateway profile to another protocol must not
                // circumvent its recipient binding via generic chat context.
                let old_gateway = t.route.split_once('|').is_some_and(|(id, rest)| {
                    id == c.id && (rest.starts_with("gateway|") || rest.starts_with("gateway-v2|"))
                });
                !old_gateway && t.image.is_empty() && !t.answer.is_empty()
            })
            .take(5)
            .collect::<Vec<_>>();
        if prev.is_empty() {
            return (resume, prompt.into());
        }
        let mut context =
            String::from("Previous conversation for context. Do not repeat completed actions.\n");
        for t in prev.into_iter().rev() {
            context += &format!(
                "User: {}\nAssistant: {}\n",
                short(&t.prompt, 1500),
                short(&t.answer, 2000)
            )
        }
        (resume, format!("{context}\nCurrent request:\n{prompt}"))
    }
}
#[derive(Clone, Serialize, Deserialize, Debug, Default)]
#[serde(default)]
pub struct Prefs {
    pub classic: bool,
    #[serde(skip)]
    pub grants: agy::Grants,
    pub dark: bool,
    pub english: bool,
    pub theme: String,
    pub build: bool,
    pub web: bool,
    pub files: bool,
    pub access: String,
    pub timeout: u64,
    pub scope: String,
    pub template: String,
    pub max_tokens: u64,
    pub team: Vec<String>,
    pub team_on: bool,
    pub auto_team: bool,
    pub helper_files: bool,
    pub fresh_request: bool,
    pub build_template: Option<String>,
    pub image_mode: bool,
    pub image_provider: String,
    pub image_model: String,
    pub reference: String,
    #[serde(default)]
    pub tinyasr_migrated: bool,
    pub voice: String,
    pub lang: String,
    pub whisper_model: String,
    pub local: bool,
    pub macax: bool,
    pub test_chats: bool,
    #[serde(default)]
    pub disable_index: bool,
    pub accent: String,
}
#[derive(Serialize, Deserialize, Debug)]
pub struct Store {
    pub chats: Vec<Chat>,
    pub active: String,
    pub connections: Vec<Connection>,
    pub selected: String,
    pub prefs: Prefs,
    #[serde(default)]
    pub projects: Vec<String>,
    #[serde(default)]
    pub archived_projects: Vec<String>,
    #[serde(default)]
    pub rights: HashMap<String, String>,
    #[serde(skip)]
    backup_done: bool,
    pub revision: u64,
}
impl Default for Store {
    fn default() -> Self {
        let mut connections = vec![];
        for (p, n, models) in [
            ("codex", "Codex", ""),
            ("agy", "Antigravity", ""),
            ("claude", "Claude Code", "sonnet,opus,haiku"),
            (
                "ds-claude",
                "DeepSeek · Claude Code",
                "deepseek-flash,deepseek-v4-pro",
            ),
            ("or-claude", "OpenRouter · Claude Code", ""),
        ] {
            connections.push(Connection {
                id: p.into(),
                name: n.into(),
                protocol: p.into(),
                models: models
                    .split(',')
                    .filter(|m| !m.is_empty())
                    .map(String::from)
                    .collect(),
                model: models.split(',').next().unwrap_or_default().into(),
                ..Default::default()
            })
        }
        connections.extend(
            serde_json::from_str::<Vec<Connection>>(include_str!("../Shared/providers.json"))
                .unwrap(),
        );
        let mut store = Self {
            chats: vec![],
            active: String::new(),
            connections,
            selected: "codex".into(),
            prefs: Prefs {
                files: true,
                access: "ask".into(),
                timeout: 300,
                max_tokens: 4096,
                lang: "ru-RU".into(),
                image_provider: "openai".into(),
                tinyasr_migrated: true,
                voice: DEFAULT_VOICE.into(),
                whisper_model: data().join("Voice/ggml-tiny.bin").display().to_string(),
                local: true,
                ..Default::default()
            },
            projects: vec![],
            archived_projects: vec![],
            rights: HashMap::new(),
            revision: 0,
            backup_done: false,
        };
        store.migrate_engines();
        store.new_chat("");
        store
    }
}
impl Store {
    pub fn current(&self) -> &Chat {
        self.chats.iter().find(|c| c.id == self.active).unwrap()
    }
    pub fn chat(&mut self) -> &mut Chat {
        self.chats.iter_mut().find(|c| c.id == self.active).unwrap()
    }
    pub fn conn(&self) -> &Connection {
        self.connections
            .iter()
            .find(|c| c.id == self.selected)
            .unwrap()
    }
    pub fn reset_access(&mut self) {
        self.prefs.grants = Default::default();
        self.prefs.build = false;
        self.prefs.scope.clear();
        self.prefs.access = self
            .rights
            .get(&format!("{}:{}", self.selected, self.current().root))
            .filter(|v| v.as_str() == "auto")
            .cloned()
            .unwrap_or("ask".into());
        self.prefs.macax = false;
        self.prefs.reference.clear()
    }
    pub fn new_chat(&mut self, root: &str) {
        let canonical = Path::new(root)
            .is_absolute()
            .then(|| fs::canonicalize(root).ok())
            .flatten();
        let root = canonical.as_deref().and_then(Path::to_str).unwrap_or(root);
        self.active = id();
        self.archived_projects.retain(|p| p != root);
        if !root.is_empty() && !self.projects.iter().any(|p| p == root) {
            self.projects.insert(0, root.to_string())
        }
        self.chats.insert(
            0,
            Chat {
                id: self.active.clone(),
                root: root.into(),
                updated: now(),
                ..Default::default()
            },
        );
        self.reset_access()
    }
    pub fn load(path: &Path) -> R<Self> {
        if !path.try_exists()? {
            return Ok(Self::default());
        }
        Self::decode(&read(path, 128 << 20)?)
    }
    fn decode(raw: &[u8]) -> R<Self> {
        let mut st: Self = serde_json::from_slice(raw)?;
        let unique = |ids: Vec<&str>| {
            let mut seen = std::collections::HashSet::new();
            ids.into_iter().all(|id| !id.is_empty() && seen.insert(id))
        };
        if !unique(st.chats.iter().map(|x| x.id.as_str()).collect())
            || !unique(st.connections.iter().map(|x| x.id.as_str()).collect())
            || !st.chats.iter().any(|c| c.id == st.active)
            || !st.connections.iter().any(|c| c.id == st.selected)
        {
            return fail("Повреждён профиль. Исходный файл сохранён.");
        }
        let mut seen = std::collections::HashSet::new();
        st.archived_projects
            .retain(|p| !p.is_empty() && seen.insert(p.clone()));
        st.projects
            .retain(|p| !p.is_empty() && seen.insert(p.clone()));
        if st.prefs.voice.is_empty()
            || (!cfg!(feature = "dictation") && st.prefs.voice == "tinyasr")
            || (cfg!(feature = "dictation") && !st.prefs.tinyasr_migrated && st.prefs.voice == "whisper")
        {
            st.prefs.voice = DEFAULT_VOICE.into();
        }
        st.prefs.tinyasr_migrated = true;
        st.migrate_engines();
        st.leave_archived_project();
        st.reset_access();
        Ok(st)
    }
    pub fn open_or_restore(path: &Path, accept: impl FnOnce(usize) -> bool) -> R<Self> {
        let original = match Self::load(path) {
            Ok(st) => return Ok(st),
            Err(e) => e,
        };
        let backup = path.with_extension("json.bak");
        let Ok(raw) = read(&backup, 128 << 20) else {
            return Err(original);
        };
        let Ok(mut restored) = Self::decode(&raw) else {
            return Err(original);
        };
        let broken = read(path, 128 << 20)?;
        if Self::decode(&broken).is_ok() || !accept(restored.chats.len()) {
            return Err(original);
        }
        let archive = path.with_file_name(format!("damaged-{}.json", id()));
        write(&archive, &broken, None)?;
        replace(path, &raw, Some(&broken), false)?;
        restored.backup_done = true;
        Ok(restored)
    }
    pub fn save(&mut self, path: &Path) -> R<()> {
        let old = if path.try_exists()? {
            Some(read(path, 128 << 20)?)
        } else {
            None
        };
        #[derive(Deserialize)]
        struct Revision {
            revision: u64,
        }
        let revision = old
            .as_deref()
            .map(serde_json::from_slice::<Revision>)
            .transpose()?
            .map_or(0, |v| v.revision);
        if revision != self.revision {
            return fail("Профиль обновлён другим окном");
        }
        let previous = self.revision;
        self.revision = previous
            .checked_add(1)
            .ok_or("Недопустимая версия профиля")?;
        let result = (|| -> R<()> {
            let buf = serde_json::to_vec(self)?;
            if buf.len() > 128 << 20 {
                return fail("Профиль превышает 128 МиБ. Экспортируйте архивные чаты.");
            }
            if !self.backup_done {
                if let Some(raw) = old.as_deref() {
                    Self::decode(raw)?;
                    let backup = path.with_extension("json.bak");
                    let prior = if backup.try_exists()? {
                        Some(read(&backup, 128 << 20)?)
                    } else {
                        None
                    };
                    replace(&backup, raw, prior.as_deref(), false)?;
                    self.backup_done = true;
                }
            }
            replace(path, &buf, old.as_deref(), false)
        })();
        if result.is_err() {
            self.revision = previous
        }
        result
    }
}
#[cfg(test)]
pub(crate) struct Fixture(pub PathBuf);
#[cfg(test)]
impl Fixture {
    pub fn create() -> Self {
        let path = std::env::temp_dir().join(id());
        fs::create_dir(&path).unwrap();
        Self(path.canonicalize().unwrap())
    }
}
#[cfg(test)]
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    #[cfg(not(feature = "dictation"))]
    fn lite_opens_full_profile() -> R<()> {
        let mut profile = Store::default();
        profile.prefs.voice = "tinyasr".into();
        assert_eq!(Store::decode(&serde_json::to_vec(&profile)?)?.prefs.voice, DEFAULT_VOICE);
        Ok(())
    }
    #[test]
    #[cfg(feature = "dictation")]
    fn tinyasr_migrates_only_once() -> R<()> {
        let mut old = json!(Store::default());
        old["prefs"].as_object_mut().unwrap().remove("tinyasr_migrated");
        old["prefs"]["voice"] = json!("whisper");
        let mut migrated = Store::decode(&serde_json::to_vec(&old)?)?;
        assert_eq!(migrated.prefs.voice, "tinyasr");
        migrated.prefs.voice = "whisper".into();
        assert_eq!(Store::decode(&serde_json::to_vec(&migrated)?)?.prefs.voice, "whisper");
        old["prefs"]["voice"] = json!("windows");
        assert_eq!(Store::decode(&serde_json::to_vec(&old)?)?.prefs.voice, "windows");
        Ok(())
    }
    #[test]
    fn profile_round_trip_and_conflicts() -> R<()> {
        let tmp = Fixture::create();
        let path = tmp.0.join("profile.json");
        let mut a = Store::load(&path)?;
        assert_eq!(a.prefs.voice, DEFAULT_VOICE);
        a.new_chat(tmp.0.to_str().unwrap());
        a.new_chat(tmp.0.join(".").to_str().unwrap());
        a.prefs.access = "full".into();
        a.prefs.build = true;
        a.chat().draft = "проверка".into();
        a.save(&path)?;
        let mut b = Store::load(&path)?;
        assert_eq!(b.projects.len(), 1);
        assert_eq!(b.current().draft, "проверка");
        assert_eq!(b.prefs.access, "ask");
        assert!(!b.prefs.build);
        b.chat().draft = "новое".into();
        b.save(&path)?;
        assert!(a.save(&path).is_err());
        assert_eq!(a.revision, 1);
        assert_eq!(Store::load(&path)?.current().draft, "новое");
        unique_file(&path)?;
        fs::remove_file(&path)?;
        assert!(b.save(&path).is_err());
        Ok(())
    }
    #[test]
    fn backup_preserves_previous_session_and_damaged_file() -> R<()> {
        let tmp = Fixture::create();
        let path = tmp.0.join("profile.json");
        let mut st = Store::default();
        st.chat().draft = "saved".into();
        st.save(&path)?;
        let mut st = Store::load(&path)?;
        for draft in ["edit", "next"] {
            st.chat().draft = draft.into();
            st.save(&path)?
        }
        fs::write(&path, "broken")?;
        assert!(Store::open_or_restore(&path, |_| false).is_err());
        assert_eq!(fs::read(&path)?, b"broken");
        assert_eq!(
            Store::open_or_restore(&path, |_| true)?.current().draft,
            "saved"
        );
        assert_eq!(Store::load(&path)?.current().draft, "saved");
        let archive = tmp
            .0
            .read_dir()?
            .flatten()
            .find(|f| f.file_name().to_string_lossy().starts_with("damaged-"))
            .unwrap();
        assert_eq!(fs::read(archive.path())?, b"broken");
        Ok(())
    }
    #[test]
    fn invalid_profile_is_preserved() -> R<()> {
        let tmp = Fixture::create();
        let path = tmp.0.join("bad.json");
        fs::write(&path, "{}")?;
        assert!(Store::load(&path).is_err());
        assert!(Store::default().save(&path).is_err());
        assert_eq!(fs::read_to_string(&path)?, "{}");
        Ok(())
    }
}

#[cfg(test)]
mod gateway_history_tests {
    use super::*;
    fn profile() -> Connection {
        Connection {
            id: "same".into(),
            protocol: "gateway".into(),
            device: "laptop".into(),
            url: "https://script.google.com/macros/s/test/exec".into(),
            model: "gemini".into(),
            ..Default::default()
        }
    }
    fn turn(route: String, text: &str) -> Turn {
        Turn {
            route,
            answer: text.into(),
            prompt: "question".into(),
            summary: "never forward summary".into(),
            ..Default::default()
        }
    }
    #[test]
    fn history_is_bound_to_deployment_device_and_credentials() -> R<()> {
        let c = profile();
        let mut chat = Chat::default();
        for n in 0..15 {
            chat.turns
                .push(turn(c.session_slot(false), &format!("reply-{n}.")));
        }
        let mut same = c.clone();
        same.model = "other".into();
        let text = chat.gateway_context(&same, "now", false, |_| panic!("known recipient"))?;
        assert!(
            text.contains("reply-3.")
                && text.contains("reply-14.")
                && !text.contains("reply-2.")
                && !text.contains("summary")
        );
        for field in ["url", "device", "account", "id", "protocol"] {
            let mut other = c.clone();
            match field {
                "url" => other.url.push_str("-other"),
                "device" => other.device.push_str("-other"),
                "account" => other.key_account = "other".into(),
                "id" => other.id = "other".into(),
                _ => other.protocol = "openai".into(),
            }
            assert_eq!(chat.context(&other, "now", false).1, "now");
        }
        Ok(())
    }
    #[test]
    fn legacy_gateway_history_needs_one_time_consent_for_the_same_model() -> R<()> {
        let c = profile();
        let mut chat = Chat::default();
        let mut other = c.clone();
        other.device = "other".into();
        chat.turns.push(turn(other.session_slot(true), "foreign"));
        chat.turns.push(turn(c.slot(), "legacy"));
        chat.turns.push(turn(c.session_slot(true), "current"));
        let approved = chat.gateway_context(&c, "now", false, |notice| {
            assert!(
                notice.contains(&c.url) && notice.contains(&c.device) && notice.contains(&c.model)
            );
            Ok(true)
        })?;
        assert!(
            approved.contains("legacy")
                && approved.contains("current")
                && !approved.contains("foreign")
        );
        assert_eq!(chat.gateway_context(&c, "now", true, |_| Ok(false))?, "now");
        assert!(chat
            .gateway_context(&c, "now", true, |_| fail("cancelled"))
            .is_err());
        other.model = "new".into();
        let text = chat.gateway_context(&other, "now", true, |_| panic!("wrong model"))?;
        assert!(text.contains("foreign") && !text.contains("legacy"));
        Ok(())
    }
}
