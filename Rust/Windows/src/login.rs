//! Account sign-in belongs to each CLI. No prompts, credentials, login URLs,
//! provider diagnostics or account identifiers are forwarded to the web view.
use super::{command, fail, home, Connection, R};
use std::io::{ErrorKind, Read};

use std::process::{Command, Stdio};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::{Duration, Instant};

#[derive(Clone, Copy)]
enum Provider {
    Codex,
    Claude,
    Antigravity,
}

impl Provider {
    fn from_connection(c: &Connection) -> R<Self> {
        if c.use_key {
            return fail("Для входа через CLI выберите аккаунт вместо API-ключа.");
        }
        match c.protocol.as_str() {
            "codex" => Ok(Self::Codex),
            "claude" => Ok(Self::Claude),
            "agy" => Ok(Self::Antigravity),
            _ => fail("Это подключение не поддерживает вход через аккаунт CLI."),
        }
    }

    fn program(self) -> &'static str {
        match self {
            Self::Codex => "codex",
            Self::Claude => "claude",
            Self::Antigravity => "agy",
        }
    }
    fn args(self, check: bool) -> &'static [&'static str] {
        match (self, check) {
            (Self::Codex, false) => &["login"],
            (Self::Claude, false) => &["auth", "login", "--claudeai"],
            (Self::Antigravity, false) => &["login"],
            (Self::Codex, true) => &["login", "status"],
            (Self::Claude, true) => &["auth", "status", "--json"],
            (Self::Antigravity, true) => &["login", "--status"],
        }
    }
    fn cmd(self, c: &Connection, check: bool) -> R<Command> {
        let exe = if c.executable.is_empty() {
            self.program()
        } else {
            &c.executable
        };
        if exe.contains('/') && !std::path::Path::new(exe).is_absolute() {
            return fail("Укажите абсолютный путь к CLI.");
        }
        let mut cmd = command(exe, &home());
        cmd.args(self.args(check));
        Ok(cmd)
    }
}

const OUT: &str = "Вход не выполнен";
const IN: &str = "Вход выполнен";
const UNKNOWN: &str = "Не удалось проверить вход. Проверьте версию CLI и подключение к сети.";

fn classify(provider: Provider, code: Option<i32>, output: &[u8]) -> R<String> {
    // Only fixed labels may leave this module, including on malformed output.
    match provider {
        Provider::Claude => {
            let value = serde_json::from_slice::<serde_json::Value>(output).unwrap_or_default();
            match (code, value["loggedIn"].as_bool()) {
                (Some(0), Some(true))
                    if value["authMethod"] == "api_key" || value["authMethod"] == "apiKey" =>
                {
                    Ok("CLI использует API-ключ".into())
                }
                (Some(0), Some(true)) => Ok(IN.into()),
                (Some(0 | 1), Some(false)) => Ok(OUT.into()),
                _ => fail(UNKNOWN),
            }
        }
        Provider::Antigravity => match code {
            Some(0) => Ok(IN.into()),
            Some(1) => Ok(OUT.into()),
            _ => fail(UNKNOWN),
        },
        Provider::Codex => {
            let text = String::from_utf8_lossy(output).to_ascii_lowercase();
            if text.contains("not logged in") {
                return Ok(OUT.into());
            }
            if code != Some(0) {
                return fail(UNKNOWN);
            }
            if text.contains("api key") || text.contains("api-key") {
                return Ok("CLI использует API-ключ".into());
            }
            if text.contains("chatgpt") {
                return Ok("Вход выполнен через ChatGPT".into());
            }
            if text.contains("logged in") {
                return Ok(IN.into());
            }
            fail(UNKNOWN)
        }
    }
}

fn check_stop(stop: &AtomicBool) -> R<()> {
    if stop.load(Ordering::Relaxed) {
        return fail("Остановлено");
    }
    Ok(())
}

fn execute(provider: Provider, mut cmd: Command, check: bool, stop: &AtomicBool) -> R<String> {
    check_stop(stop)?;
    // Codex writes status to stderr. Claude's JSON is stdout only. Suppress
    // both streams entirely for browser login and exit-code-only agy checks.
    cmd.stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let mut pipe = None;
    if check && !matches!(provider, Provider::Antigravity) {
        let (reader, writer) = std::io::pipe()?;
        if matches!(provider, Provider::Codex) {
            cmd.stderr(writer.try_clone()?);
        }
        cmd.stdout(writer);
        pipe = Some(reader);
    }
    let mut child = cmd.spawn().map_err(|e| match e.kind() {
        ErrorKind::NotFound => format!(
            "Не найден {}. Установите CLI или укажите его путь.",
            provider.program()
        ),
        ErrorKind::PermissionDenied => "Нет разрешения на запуск CLI.".to_string(),
        _ => "Не удалось запустить CLI.".to_string(),
    })?;
    drop(cmd);
    let scope = super::runner::attach(&mut child)?;
    let reader = if let Some(pipe) = pipe {
        Some(std::thread::Builder::new().spawn(move || {
            let mut output = vec![];
            pipe.take(65537).read_to_end(&mut output).map(|_| output)
        })?)
    } else {
        None
    };
    let deadline = Instant::now() + Duration::from_secs(if check { 15 } else { 180 });
    let status = loop {
        check_stop(stop)?;
        if let Some(exit) = child.try_wait()? {
            break exit;
        }
        if Instant::now() >= deadline {
            return fail(if check {
                "Истекло время проверки входа."
            } else {
                "Время входа истекло. Повторите вход."
            });
        }
        std::thread::sleep(Duration::from_millis(40))
    };
    drop(scope);
    if check {
        let output = if let Some(reader) = reader {
            reader.join().map_err(|_| UNKNOWN)??
        } else {
            vec![]
        };
        if output.len() > 65536 {
            return fail(UNKNOWN);
        }
        classify(provider, status.code(), &output)
    } else if status.success() {
        Ok(IN.into())
    } else {
        fail(&format!(
            "Не удалось завершить вход. Повторите в терминале командой {} {} и проверьте статус.",
            provider.program(),
            provider.args(false).join(" ")
        ))
    }
}

pub fn login(c: &Connection, stop: Arc<AtomicBool>) -> R<String> {
    let provider = Provider::from_connection(c)?;
    execute(provider, provider.cmd(c, false)?, false, &stop)
}

pub fn status(c: &Connection, stop: Arc<AtomicBool>) -> R<String> {
    let provider = Provider::from_connection(c)?;
    execute(provider, provider.cmd(c, true)?, true, &stop)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    fn fake(script: &str) -> Command {
        let mut cmd = Command::new("/bin/sh");
        cmd.env_clear().args(["-c", script]);
        cmd
    }
    #[test]
    fn only_fixed_status_labels_are_returned() {
        let stop = AtomicBool::new(false);
        let cmd = fake("echo 'Logged in using an API key: private_marker' >&2");
        assert_eq!(
            execute(Provider::Codex, cmd, true, &stop).unwrap(),
            "CLI использует API-ключ"
        );
        let cmd = fake(r#"echo '{"loggedIn":true,"email":"private_marker"}'; echo 'warning' >&2"#);
        assert_eq!(execute(Provider::Claude, cmd, true, &stop).unwrap(), IN);
        let cmd = fake("echo 'private_marker' >&2; exit 1");
        assert_eq!(
            execute(Provider::Antigravity, cmd, true, &stop).unwrap(),
            OUT
        );
        let cmd = fake("echo 'private_marker' >&2; exit 2");
        assert!(!execute(Provider::Codex, cmd, false, &stop)
            .unwrap_err()
            .to_string()
            .contains("private_marker"));
    }
    #[test]
    fn invalid_output_does_not_claim_login() {
        assert!(classify(Provider::Codex, Some(0), b"").is_err());
        assert!(classify(Provider::Claude, Some(0), b"{}").is_err());
        assert_eq!(
            classify(Provider::Codex, Some(1), b"Not logged in").unwrap(),
            OUT
        );
    }
    #[test]
    fn cannot_sign_in_to_key_profile() {
        let c = Connection {
            protocol: "codex".into(),
            use_key: true,
            ..Default::default()
        };
        assert!(Provider::from_connection(&c).is_err());
    }
    #[test]
    fn cancellation_stops_stalled_login() {
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        let worker = std::thread::spawn(move || {
            execute(Provider::Claude, fake("/bin/sleep 3"), false, &flag)
        });
        std::thread::sleep(Duration::from_millis(100));
        stop.store(true, Ordering::Relaxed);
        assert_eq!(
            worker.join().unwrap().unwrap_err().to_string(),
            "Остановлено"
        );
    }
}
