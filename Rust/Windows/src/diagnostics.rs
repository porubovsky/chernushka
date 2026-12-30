use super::*;

fn program(c: &Connection) -> Option<PathBuf> {
    let name = match c.protocol.as_str() {
        "ds-claude" | "or-claude" | "claude" => "claude",
        "codex" => "codex",
        "agy" => "agy",
        _ => return None,
    };
    runner::resolve_program(if c.executable.is_empty() {
        name
    } else {
        &c.executable
    })
}
pub fn installed(c: &Connection) -> bool {
    program(c).is_some()
}
pub fn report(st: &Store) -> String {
    let missing = if st.prefs.english {
        "Not found"
    } else {
        "Не найдено"
    };
    let mut lines = vec!["Windows · CLI".to_owned()];
    for c in st.connections.iter().filter(|c| c.cli()) {
        let path = program(c)
            .map(|p| p.display().to_string())
            .unwrap_or_else(|| missing.into());
        lines.push(format!("{} · {path}", c.name))
    }
    for exe in ["git.exe", "curl.exe"] {
        let path = runner::resolve_program(exe)
            .map(|p| p.display().to_string())
            .unwrap_or_else(|| missing.into());
        lines.push(format!("{exe} · {path}"));
    }
    if st.prefs.voice == "tinyasr" {
        lines.push("TinyASR · en-ru-uk · Silero VAD".into());
    } else if st.prefs.voice == "windows" {
        lines.push("Windows · Win+H".into());
    } else {
        lines.push(format!(
            "Whisper · {}",
            winvoice::whisper_exe().unwrap_or_else(|_| missing.into())
        ));
        lines.push(format!(
            "{} · {}",
            if st.prefs.english {
                "Voice model"
            } else {
                "Модель диктовки"
            },
            if Path::new(&st.prefs.whisper_model).is_file() {
                &st.prefs.whisper_model
            } else {
                missing
            }
        ));
    }
    lines.join("\n")
}
pub fn macax(st: &Store) -> String {
    if st.prefs.english {
        "MacAX is available only on macOS."
    } else {
        "MacAX доступен только на macOS."
    }
    .into()
}
