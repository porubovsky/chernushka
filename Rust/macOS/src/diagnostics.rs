//! Passive diagnostics. Do not execute user binaries, parse CLI configuration,
//! contact an MCP server, or request TCC authorization while rendering this report.
use super::{home, runner, Connection, Store};
use std::ffi::{CString, OsStr};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    // The non-options variant checks only the calling process, without prompting.
    fn AXIsProcessTrusted() -> u8;
}

fn accessible(path: &Path, mode: libc::c_int) -> bool {
    if !path.is_absolute() || !path.is_file() {
        return false;
    }
    let Ok(name) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    unsafe { libc::access(name.as_ptr(), mode) == 0 }
}

fn program(c: &Connection) -> Option<&'static str> {
    match c.protocol.as_str() {
        "codex" => Some("codex"),
        "agy" => Some("agy"),
        "claude" | "or-claude" | "ds-claude" => Some("claude"),
        _ => None,
    }
}

fn locate(c: &Connection, search: &OsStr) -> Option<PathBuf> {
    let binary = program(c)?;
    // An explicit override is authoritative, even if a different installation
    // would otherwise be available on PATH.
    if !c.executable.is_empty() {
        let path = PathBuf::from(&c.executable);
        return accessible(&path, libc::X_OK).then_some(path);
    }
    std::env::split_paths(search)
        .map(|dir| dir.join(binary))
        .find(|path| accessible(path, libc::X_OK))
}

fn resolve(c: &Connection) -> Option<PathBuf> {
    // Construct, but never spawn, the same command used by runner.
    let cmd = runner::command(program(c)?, Path::new("/"));
    let search = cmd
        .get_envs()
        .find_map(|(k, v)| if k == "PATH" { v } else { None })?;
    locate(c, search)
}

/// Direct API profiles have no corresponding CLI and always return false.
pub fn installed(c: &Connection) -> bool {
    resolve(c).is_some()
}

fn macax_files(dir: &Path) -> (bool, bool) {
    (
        accessible(&dir.join("venv/bin/python"), libc::X_OK),
        accessible(&dir.join("chernushka_host.py"), libc::R_OK),
    )
}

fn describe(
    st: &Store,
    dir: &Path,
    trusted: bool,
    search: impl Fn(&Connection) -> Option<PathBuf>,
) -> String {
    let tr = |ru: &'static str, en: &'static str| if st.prefs.english { en } else { ru };
    let mut lines = vec![tr("Установка CLI", "CLI installation").to_string()];
    for c in st.available().filter(|c| c.cli()) {
        let label = if c.id == st.selected { "• " } else { "" };
        let name: String = c.name.chars().filter(|ch| !ch.is_control()).collect();
        let executable = match search(c) {
            Some(path) => path.display().to_string(),
            None if !c.executable.is_empty() => tr(
                "проверьте путь и право запуска",
                "check path and execute permission",
            )
            .into(),
            None => format!(
                "{} · {}",
                program(c).unwrap_or("CLI"),
                tr("не найден", "not found")
            ),
        };
        lines.push(format!("{label}{name} · {executable}"));
    }
    if lines.len() == 1 {
        lines.push(
            tr(
                "Среди включённых движков нет CLI.",
                "No CLI connections enabled.",
            )
            .into(),
        );
    }
    lines.push(
        tr(
            "Вход и версии не проверялись.",
            "Sign-in and versions not checked.",
        )
        .into(),
    );

    let (python, host) = macax_files(dir);
    let status = |ok| {
        if ok {
            tr("доступен", "available")
        } else {
            tr("недоступен", "unavailable")
        }
    };
    let state = if !st.prefs.build {
        tr("План · управление отключено", "Plan · control disabled")
    } else if !matches!(
        st.conn().protocol.as_str(),
        "codex" | "claude" | "ds-claude" | "or-claude"
    ) {
        tr(
            "Движок не поддерживает MacAX",
            "MacAX unsupported by this engine",
        )
    } else if !st.prefs.macax {
        tr("Правки · выключено", "Build · disabled")
    } else {
        tr(
            "Правки · включено в настройках",
            "Build · enabled in settings",
        )
    };
    lines.push(format!("\nMacAX · {state}"));
    lines.push(format!(
        "~/.local/share/macax/\nvenv/bin/python · {}\nchernushka_host.py · {}",
        status(python),
        status(host)
    ));
    lines.push(format!(
        "{} · {}",
        tr("Универсальный доступ Чернушки", "Chernushka Accessibility"),
        permission_label(trusted, st.prefs.english)
    ));
    lines.push(tr("Права хоста MacAX проверяются отдельно в macOS → Конфиденциальность и безопасность → Универсальный доступ.","Check the MacAX host separately in macOS → Privacy & Security → Accessibility.").into());
    lines.push(tr("Codex использует свою регистрацию MCP. Регистрация и связь с сервером не проверялись.","Codex uses its own MCP registration. Registration and server connectivity not checked.").into());
    lines.join("\n")
}

fn permission_label(granted: bool, en: bool) -> &'static str {
    match (granted, en) {
        (true, true) => "granted",
        (false, true) => "not granted",
        (true, false) => "разрешён",
        (false, false) => "не предоставлен",
    }
}

pub fn report(st: &Store) -> String {
    let trusted = unsafe { AXIsProcessTrusted() != 0 };
    describe(st, &home().join(".local/share/macax"), trusted, resolve)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::Fixture;
    use std::{fs, os::unix::fs::PermissionsExt};

    #[test]
    fn cli_override_must_be_executable_and_absolute() {
        let f = Fixture::create();
        let bin = f.0.join("claude");
        fs::write(&bin, "not executed").unwrap();
        fs::set_permissions(&bin, fs::Permissions::from_mode(0o600)).unwrap();
        let mut c = Connection {
            protocol: "ds-claude".into(),
            ..Default::default()
        };
        let path = f.0.as_os_str();
        assert_eq!(locate(&c, path), None);
        fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
        assert_eq!(locate(&c, path), Some(bin.clone()));
        c.executable = "claude".into();
        assert_eq!(locate(&c, path), None);
        c.executable = bin.display().to_string();
        assert!(installed(&c));
        c.protocol = "anthropic".into();
        assert!(!installed(&c));
    }

    #[test]
    fn trusted_application_does_not_imply_access_for_the_host() {
        let f = Fixture::create();
        let mut st = Store::default();
        st.prefs.macax = true;
        st.prefs.build = false;
        assert_eq!(macax_files(&f.0), (false, false));
        let s = describe(&st, &f.0, true, |_| None);
        assert!(s.contains("План · управление отключено"));
        assert!(s.contains("Универсальный доступ Чернушки · разрешён"));
        assert!(s.contains("chernushka_host.py · недоступен"));
        fs::create_dir_all(f.0.join("venv/bin")).unwrap();
        let python = f.0.join("venv/bin/python");
        fs::write(&python, "").unwrap();
        fs::set_permissions(python, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(f.0.join("chernushka_host.py"), "").unwrap();
        assert_eq!(macax_files(&f.0), (true, true));
        st.prefs.build = true;
        st.prefs.english = true;
        let s = describe(&st, &f.0, false, |_| None);
        assert!(s.contains("enabled in settings"));
        assert!(s.contains("Accessibility · not granted"));
        assert!(s.contains("server connectivity not checked"));
    }
}

/// The Claude runner passes a strict, per-task MCP config. Its global
/// registrations are deliberately irrelevant and never need to be read.
pub fn claude_config(ax: bool) -> serde_json::Value {
    let mut mcp = serde_json::json!({"mcpServers":{}});
    if ax {
        let dir = home().join(".local/share/macax");
        mcp["mcpServers"]["macax"] = serde_json::json!({"command":dir.join("venv/bin/python"),"args":["-I",dir.join("chernushka_host.py"),"serve"]});
    }
    mcp
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Registration {
    Missing,
    Unknown,
    Disabled,
    Other,
    Local,
}

// Recognize the standard [mcp_servers.macax] table only. Unsupported
// representations are inconclusive. Never print raw lines, paths or errors.
fn codex_table(input: &str, dir: &Path) -> Registration {
    use Registration::*;
    if input.contains("\"\"\"") || input.contains("'''") {
        return Unknown;
    }
    let mut found = false;
    let mut active = false;
    let mut cmd = None;
    let mut args = None;
    let mut enabled = None;
    for line in input.lines().map(str::trim) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') {
            let table = line.split('#').next().unwrap_or("").trim();
            active = matches!(
                table,
                "[mcp_servers.macax]" | "[mcp_servers.\"macax\"]" | "[mcp_servers.'macax']"
            );
            if active {
                if found {
                    return Unknown;
                }
                found = true;
            }
            continue;
        }
        if !active {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            return Unknown;
        };
        let value = value.trim();
        match key.trim() {
            "command" if cmd.is_none() => cmd = Some(value),
            "args" if args.is_none() => args = Some(value),
            "enabled" if enabled.is_none() => {
                enabled = Some(value.split('#').next().unwrap_or("").trim())
            }
            "enabled" | "command" | "args" | "url" => return Unknown,
            _ => {}
        }
    }
    if !found {
        return if input.contains("macax") {
            Unknown
        } else {
            Missing
        };
    }
    match enabled {
        Some("false") => return Disabled,
        None | Some("true") => {}
        _ => return Unknown,
    }
    let Some(cmd) = cmd else { return Unknown };
    let Some(args) = args else { return Unknown };
    let Ok(command) = serde_json::from_str::<String>(cmd) else {
        return Unknown;
    };
    let Ok(argv) = serde_json::from_str::<Vec<String>>(args) else {
        return Unknown;
    };
    if Path::new(&command) == dir.join("venv/bin/python")
        && argv.len() == 3
        && argv[0] == "-I"
        && Path::new(&argv[1]) == dir.join("chernushka_host.py")
        && argv[2] == "serve"
    {
        Local
    } else {
        Other
    }
}

fn codex_registration(file: &Path, dir: &Path) -> Registration {
    use std::{io::Read, os::unix::fs::OpenOptionsExt};
    let f = match std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(file)
    {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Registration::Missing,
        Err(_) => return Registration::Unknown,
    };
    const MAX: u64 = 2 << 20;
    if !f.metadata().is_ok_and(|m| m.is_file() && m.len() <= MAX) {
        return Registration::Unknown;
    }
    let mut data = String::new();
    if f.take(MAX + 1).read_to_string(&mut data).is_err() || data.len() > MAX as usize {
        return Registration::Unknown;
    }
    codex_table(&data, dir)
}

pub fn macax(st: &Store) -> String {
    let root = std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| home().join(".codex"));
    let dir = home().join(".local/share/macax");
    let config = codex_registration(&root.join("config.toml"), &dir);
    let (python, host) = macax_files(&dir);
    let on = st.prefs.build && st.prefs.macax;
    let claude = claude_config(on)["mcpServers"]["macax"].is_object();
    let tr = |ru: &'static str, en: &'static str| if st.prefs.english { en } else { ru };
    let status = |ok| {
        if ok {
            tr("доступен", "available")
        } else {
            tr("недоступен", "unavailable")
        }
    };
    let registration = match config {
        Registration::Missing => tr("секция macax не найдена", "macax table not found"),
        Registration::Unknown => tr(
            "не удалось проверить стандартную секцию macax",
            "could not verify standard macax table",
        ),
        Registration::Disabled => tr("отключено в файле", "disabled in file"),
        Registration::Other => tr(
            "параметры запуска отличаются от локального хоста Чернушки",
            "launch settings differ from Chernushka’s local host",
        ),
        Registration::Local => tr(
            "команда и аргументы совпадают с локальным хостом",
            "command and arguments match the local host",
        ),
    };
    let injection = if claude {
        tr(
            "Чернушка передаст MacAX при запуске",
            "Chernushka will pass MacAX on launch",
        )
    } else {
        tr(
            "регистрация для запуска отключена",
            "launch registration disabled",
        )
    };
    let state = if on {
        tr("Правки · включено", "Build · enabled")
    } else {
        tr("управление выключено", "control disabled")
    };
    let note=tr("Проверены файлы и параметры запуска. Сервер не запускался. Его связь и разрешение «Универсальный доступ» нужно проверить отдельно.","Checked files and launch settings. Server not started. Verify connectivity and host Accessibility separately.");
    format!("MacAX · {state}\n\nvenv/bin/python · {}\nchernushka_host.py · {}\n\nCodex · config.toml\n{registration}\n\nClaude Code · --strict-mcp-config\n{injection}\n\n{note}",status(python),status(host))
}

#[cfg(test)]
mod registration_tests {
    use super::*;
    #[test]
    fn codex_uses_only_exact_table() {
        let dir = Path::new("/test");
        let text = r#"[mcp_servers.macax]
command = "/test/venv/bin/python"
args = ["-I", "/test/chernushka_host.py", "serve"]
[mcp_servers.macax.env]
enabled = false"#;
        assert_eq!(codex_table(text, dir), Registration::Local);
        assert_eq!(
            codex_table(&text.replace("/test/venv", "/other/venv"), dir),
            Registration::Other
        );
        assert_eq!(
            codex_table("[mcp_servers.macax]\nenabled = false # off", dir),
            Registration::Disabled
        );
        assert_eq!(
            codex_table("[mcp_servers.other]", dir),
            Registration::Missing
        );
        assert_eq!(
            codex_table(&format!("x = \"\"\"\n{text}\n\"\"\""), dir),
            Registration::Unknown
        );
    }
    #[test]
    fn checks_ignore_symlinks_and_do_not_launch_claude() {
        let f = crate::state::Fixture::create();
        let config = f.0.join("config.toml");
        let link = f.0.join("link");
        std::fs::write(&config, "[mcp_servers.macax]\nenabled=false").unwrap();
        std::os::unix::fs::symlink(&config, &link).unwrap();
        assert_eq!(codex_registration(&config, &f.0), Registration::Disabled);
        assert_eq!(codex_registration(&link, &f.0), Registration::Unknown);
        assert!(claude_config(false)["mcpServers"]["macax"].is_null());
        assert_eq!(
            claude_config(true)["mcpServers"]["macax"]["args"][2],
            "serve"
        );
    }
}
