//! Registry v2 from Chernushka and Chernushka RS. No Keychain operations,
//! executable paths, tool permissions or authentication material are imported.
use super::{api, fail, home, Connection, Store, R};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{collections::HashSet, fs, io::Read, os::unix::fs::OpenOptionsExt, path::Path};

#[derive(Deserialize)]
struct Registry {
    version: u32,
    connections: Vec<Legacy>,
}
#[derive(Deserialize)]
struct Legacy {
    id: String,
    provider: String,
    title: String,
    protocol: String,
    #[serde(rename = "baseURL")]
    url: String,
    auth: String,
    enabled: Option<bool>,
    #[serde(default)]
    models: Vec<String>,
    rates: Option<Rates>,
    #[serde(rename = "deviceID")]
    device: Option<String>,
    #[serde(default)]
    capabilities: Vec<String>,
}
#[derive(Deserialize)]
struct Rates {
    input: f64,
    cached: f64,
    output: f64,
}

fn identifier(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
}
fn text(s: &str, limit: usize) -> bool {
    !s.is_empty()
        && s.len() <= limit
        && !s
            .chars()
            .any(|c| c.is_control() || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}'))
        && !["sk-", "AIza", "Bearer ", "ghp_", "github_pat_"]
            .iter()
            .any(|prefix| s.contains(*prefix))
}
fn convert(row: Legacy) -> Option<Connection> {
    let title = row.title.trim();
    if !text(title, 160) || !identifier(&row.id) || row.id.len() > 128 {
        return None;
    }
    let mut url = row.url.trim_end_matches('/').to_owned();
    let protocol = match row.protocol.as_str() {
        "native" if row.url.is_empty() => match (row.provider.as_str(), row.auth.as_str()) {
            ("Codex", "account" | "key") => "codex",
            ("Claude Code", "account" | "key") => "claude",
            ("Antigravity", "account" | "key") => "agy",
            ("DeepSeek", "key") => {
                url = "https://api.deepseek.com/anthropic/v1".into();
                "anthropic"
            }
            ("OpenRouter", "key") => {
                url = "https://openrouter.ai/api/v1".into();
                "anthropic"
            }
            _ => return None,
        },
        protocol @ ("openai" | "anthropic" | "gateway") if row.auth == "key" => {
            if !api::endpoint(&url) || !text(&url, 2048) || url.contains(['?', '%', '=', ';']) {
                return None;
            }
            if protocol == "gateway" {
                let script = url
                    .strip_prefix("https://script.google.com/macros/s/")?
                    .strip_suffix("/exec")?;
                if !identifier(script) {
                    return None;
                }
            } else if url
                .to_ascii_lowercase()
                .starts_with("https://script.google.com/")
            {
                return None;
            }
            if protocol == "anthropic" && url == "https://openrouter.ai/api" {
                url.push_str("/v1")
            }
            protocol
        }
        _ => return None,
    };
    // A separate UUID namespace prevents reusing any old Keychain account.
    // Include destination and login mode so retargeting a source record cannot
    // change the endpoint associated with an already migrated key.
    let mut digest = Sha256::new();
    for value in [
        "Chernushka Rust registry migration v2",
        &row.id,
        protocol,
        &url,
        &row.auth,
    ] {
        digest.update(value.as_bytes());
        digest.update([0u8]);
    }
    let bytes = digest.finalize();
    let mut id = [0; 16];
    id.copy_from_slice(&bytes[..16]);
    id[6] = 0x80 | (id[6] & 15);
    id[8] = 0x80 | (id[8] & 63);
    let mut seen = HashSet::new();
    let models: Vec<_> = row
        .models
        .into_iter()
        .filter(|s| {
            text(s, 256)
                && !s.starts_with('-')
                && !s.contains(['?', '=', '@', '|'])
                && seen.insert(s.clone())
        })
        .take(512)
        .collect();
    let mut c = Connection {
        id: uuid::Uuid::from_bytes(id).to_string(),
        protocol: protocol.into(),
        name: format!("{title} · импорт"),
        visible: Some(false),
        use_key: row.auth == "key",
        json_mode: protocol == "openai" && row.capabilities.iter().any(|v| v == "json"),
        url,
        models,
        ..Connection::default()
    };
    if protocol == "gateway" {
        if let Some(device) = row.device {
            if !device.is_empty()
                && (!identifier(&device) || device.len() > 48 || !text(&device, 48))
            {
                return None;
            }
            c.device = device;
        }
    }
    if let Some(r) = row.rates {
        if [r.input, r.cached, r.output]
            .iter()
            .all(|v| (0.0..=1e9).contains(v))
        {
            c.input_rate = r.input;
            c.cache_rate = Some(r.cached);
            c.output_rate = r.output;
        }
    }
    Some(c)
}

fn load(dir: &Path) -> R<Option<Vec<Legacy>>> {
    let meta = match fs::symlink_metadata(dir) {
        Ok(v) => v,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    if !meta.is_dir() {
        return fail("Папка старого приложения недоступна или является ссылкой");
    }
    let file = match fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(dir.join("connections.json"))
    {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    const MAX: u64 = 8 << 20;
    if !file.metadata()?.is_file() {
        return fail("Нужен обычный файл connections.json");
    }
    let mut data = Vec::new();
    file.take(MAX + 1).read_to_end(&mut data)?;
    if data.len() as u64 > MAX {
        return fail("Файл connections.json превышает 8 МиБ");
    }
    let registry: Registry = serde_json::from_slice(&data)
        .map_err(|_| "Не удалось прочитать старый connections.json")?;
    if registry.version != 2 || registry.connections.len() > 2048 {
        return fail("Неподдерживаемая версия или размер реестра подключений");
    }
    Ok(Some(registry.connections))
}
fn migrate(st: &mut Store, base: &Path) -> R<usize> {
    let mut existing: HashSet<_> = st.connections.iter().map(|c| c.id.clone()).collect();
    let mut names: HashSet<_> = st.connections.iter().map(|c| c.name.clone()).collect();
    let mut pending = Vec::new();
    let mut found = false;
    for dir in ["Chernushka", "Chernushka RS"] {
        let Some(rows) = load(&base.join(dir))? else {
            continue;
        };
        found = true;
        for mut c in rows.into_iter().filter_map(convert) {
            if !existing.insert(c.id.clone()) {
                continue;
            }
            let name = c.name.clone();
            let mut n = 2;
            while !names.insert(c.name.clone()) {
                c.name = format!("{name} · {n}");
                n += 1;
            }
            pending.push(c)
        }
    }
    if !found {
        return fail("В папках Чернушки и Чернушки RS не найден connections.json");
    }
    let n = pending.len();
    st.connections.extend(pending);
    Ok(n)
}
pub fn import(st: &mut Store) -> R<usize> {
    migrate(st, &home().join("Library/Application Support"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::Fixture;
    use serde_json::json;
    #[test]
    fn registry_v2_is_hidden_and_idempotent() -> R<()> {
        let tmp = Fixture::create();
        let data = json!({"version":2,"connections":[
            {"id":"legacy-CODEX_API_KEY","title":"Codex","provider":"Codex","protocol":"native","baseURL":"","auth":"key","executable":"/bad","apiKey":"PRIVATE","key_service":"PRIVATE","enabled":true},
            {"id":"one","title":"Модель","provider":"custom","protocol":"openai","baseURL":"https://example.org/v1/","auth":"key","models":["a","a","--bad","sk-PRIVATE"],"rates":{"input":1.0,"cached":0.2,"output":2.0},"capabilities":["json","tools"]},
            {"id":"bad","title":"skip","provider":"custom","protocol":"openai","baseURL":"https://example.org/v1?token=PRIVATE","auth":"key"}
        ]});
        for name in ["Chernushka", "Chernushka RS"] {
            let dir = tmp.0.join(name);
            fs::create_dir(&dir)?;
            fs::write(dir.join("connections.json"), data.to_string())?;
        }
        let mut st = Store::default();
        let count = st.connections.len();
        assert_eq!(migrate(&mut st, &tmp.0)?, 2);
        st.migrate_engines();
        assert_eq!(st.selected, "codex");
        for c in &st.connections[count..] {
            assert!(c.custom() && !c.enabled() && !c.linked() && c.executable.is_empty());
            assert!(!serde_json::to_string(c)?.contains("PRIVATE"));
        }
        let c = &mut st.connections[count + 1];
        assert_eq!(c.models, ["a"]);
        assert!(c.json_mode);
        assert_eq!(c.cache_rate, Some(0.2));
        c.name = "Новое имя".into();
        assert_eq!(migrate(&mut st, &tmp.0)?, 0);
        assert_eq!(st.connections[count + 1].name, "Новое имя");
        Ok(())
    }
    #[test]
    fn invalid_registry_does_not_change_store() -> R<()> {
        let tmp = Fixture::create();
        let mut st = Store::default();
        let count = st.connections.len();
        let dir = tmp.0.join("Chernushka");
        fs::create_dir(&dir)?;
        fs::write(
            dir.join("connections.json"),
            r#"{"version":99,"connections":[]}"#,
        )?;
        assert!(migrate(&mut st, &tmp.0).is_err());
        assert_eq!(st.connections.len(), count);
        Ok(())
    }
}

mod defaults;
pub use defaults::preferences;

mod bindings;
pub use bindings::{binding, can_bind};

mod legacy_key;
pub use legacy_key::legacy_key;
