use super::{diagnostics, Connection, Store};

struct Tool {
    name: &'static str,
    binary: &'static str,
    url: &'static str,
}

const TOOLS: [Tool; 3] = [
    Tool {
        name: "Codex",
        binary: "codex",
        url: "https://github.com/openai/codex",
    },
    Tool {
        name: "Claude Code",
        binary: "claude",
        url: "https://code.claude.com/",
    },
    Tool {
        name: "Antigravity",
        binary: "agy",
        url: "https://antigravity.google/",
    },
];

fn tool(c: &Connection) -> Option<&'static Tool> {
    let binary = match c.protocol.as_str() {
        "ds-claude" | "or-claude" => "claude",
        name => name,
    };
    TOOLS.iter().find(|t| t.binary == binary)
}

/// Clipboard content is deliberately only the provider address.
pub fn command(c: &Connection) -> Option<&'static str> {
    tool(c).map(|t| t.url)
}

pub fn guide(st: &Store) -> String {
    describe(st, diagnostics::installed)
}

fn describe(st: &Store, installed: impl Fn(&Connection) -> bool) -> String {
    let tr = |ru: &'static str, en: &'static str| if st.prefs.english { en } else { ru };
    let active = st.conn();
    let selected = tool(active).map(|t| t.binary);
    let mut lines = vec![tr("Установка CLI в Windows", "CLI setup on Windows").to_string()];
    if selected.is_none() {
        lines.push(
            tr(
                "Текущее API-подключение работает без CLI.",
                "The current API connection needs no CLI.",
            )
            .to_string(),
        );
    }
    let mut missing = false;
    let mut ordered: Vec<_> = TOOLS.iter().collect();
    ordered.sort_by_key(|t| selected != Some(t.binary));
    for t in ordered {
        let chosen = selected == Some(t.binary);
        let profile = if chosen {
            Some(active)
        } else {
            st.connections.iter().find(|c| c.id == t.binary)
        };
        let found = profile.is_some_and(&installed);
        let state = if found {
            tr("найден", "found")
        } else {
            tr("не найден", "not found")
        };
        let mark = if chosen {
            tr(" · выбран", " · selected")
        } else {
            ""
        };
        lines.push(format!("\n{} ({}) · {state}{mark}", t.name, t.binary));
        if found {
            continue;
        }
        if let Some(c) = profile.filter(|c| !c.executable.is_empty()) {
            let mut automatic = c.clone();
            automatic.executable.clear();
            lines.push(tr("Проверьте «Путь к CLI» в настройках подключения или очистите поле для автопоиска.", "Check the CLI path in connection settings or clear the field for automatic detection.").to_string());
            if installed(&automatic) {
                lines.push(
                    tr(
                        "Автопоиск уже нашёл программу.",
                        "Automatic detection found the executable.",
                    )
                    .to_string(),
                );
                continue;
            }
        }
        missing = true;
        lines.push(t.url.to_string());
        if chosen && active.protocol == "ds-claude" {
            lines.push(
                tr(
                    "Можно выбрать DeepSeek API без Claude Code.",
                    "You can choose DeepSeek API without Claude Code.",
                )
                .to_string(),
            );
        }
    }
    if missing {
        lines.push(
            tr(
                "\n1. Установите нужный CLI по инструкции поставщика для Windows.",
                "\n1. Follow the provider's instructions to install the CLI for Windows.",
            )
            .into(),
        );
        lines.push(
            tr(
                "2. Перезапустите Чернушку после изменения PATH.",
                "2. Restart Chernushka after changing PATH.",
            )
            .into(),
        );
        lines.push(tr(
            "3. Откройте эту проверку повторно. Если CLI не найден, укажите полный путь к программе в настройках подключения.",
            "3. Reopen this check. If the CLI is still missing, enter its absolute executable path in connection settings."
        ).into());
    }
    lines.push(tr(
        "\nОбнаружение CLI не проверяет вход. В настройках подключения выберите «Войти» и «Проверить вход» или настройте API-ключ.",
        "\nDetection does not verify sign-in. In connection settings, sign in and check the login status or set an API key."
    ).into());
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn addresses_are_fixed_and_api_profiles_have_none() {
        let mut st = Store::default();
        for c in &mut st.connections {
            c.url = "https://invalid.example".into();
            let url = command(c);
            if c.cli() {
                assert!(url.unwrap().starts_with("https://"))
            } else {
                assert!(url.is_none())
            }
            if c.protocol.ends_with("-claude") {
                assert_eq!(url, Some("https://code.claude.com/"))
            }
        }
    }
    #[test]
    fn path_override_and_account_are_distinct() {
        let mut st = Store::default();
        st.activate("ds-claude").unwrap();
        let c = st
            .connections
            .iter_mut()
            .find(|c| c.id == "ds-claude")
            .unwrap();
        c.executable = "/private/hidden/example".into();
        let ru = describe(&st, |c| c.executable.is_empty());
        assert!(ru.contains("Автопоиск уже нашёл"));
        assert!(!ru.contains("install.sh") && !ru.contains("/private/hidden"));
        st.prefs.english = true;
        let en = describe(&st, |_| false);
        assert!(en.contains("DeepSeek API without Claude Code"));
        assert!(en.contains("Claude Code (claude) · not found · selected"));
        assert_eq!(en.matches("https://").count(), 3);
        assert!(!en.contains("/private/hidden"));
    }
}
