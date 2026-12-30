use super::*;
fn tr(en: bool, ru: &'static str, english: &'static str) -> &'static str {
    if en {
        english
    } else {
        ru
    }
}
macro_rules! text_format {
    ($en:expr,$ru:literal,$english:literal $(,$arg:expr)* $(,)?)=>{
        if $en {format!($english $(,$arg)*)}else{format!($ru $(,$arg)*)}
    }
}
fn source(en: bool, c: &Connection) -> &'static str {
    if !en {
        return c.source();
    }
    match c.source() {
        "Аккаунт CLI" => "CLI account",
        "Связка ключей" => "Keychain",
        "API-ключ" => "API key",
        other => other,
    }
}

const CAT: &str = r#"<svg class="cat" viewBox="0 0 32 32"><path fill-rule="evenodd" d="M3 16L4 3L12 9H20L28 3L29 17C31 33 1 33 3 16Z M10 16H12V21H10Z M20 16H22V21H20Z"/></svg>"#;
pub fn e(x: &str) -> String {
    x.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}
fn icon(name: &str) -> String {
    if name.is_empty() {
        String::new()
    } else {
        format!("<svg aria-hidden='true'><use href='#i{name}'/></svg>")
    }
}
fn b(a: &str, x: &str, i: &str, t: &str) -> String {
    format!(
        "<button data-a='{a}' data-x='{}' title='{}'>{}<span class='cut'>{}</span></button>",
        e(x),
        e(t),
        icon(i),
        e(t)
    )
}
fn pop(key: &str, i: &str, t: &str) -> String {
    b("show", key, i, t)
}
fn ib(k: &str, i: &str, title: &str) -> String {
    format!(
        "<button data-a='show' data-x='{k}' title='{}' aria-label='{}'>{}</button>",
        e(title),
        e(title),
        icon(i)
    )
}
fn panel(en: bool, k: &str, title: &str, class: &str, body: String) -> String {
    text_format!(en,"<dialog id='{k}' class='{class}'><div class='heading'><h2>{}</h2><button aria-label='Закрыть' data-a='close'>{}</button></div>{body}</dialog>","<dialog id='{k}' class='{class}'><div class='heading'><h2>{}</h2><button aria-label='Close' data-a='close'>{}</button></div>{body}</dialog>",e(title),icon("close"))
}
fn field(k: &str, title: &str, x: &str) -> String {
    format!(
        "<label>{}<input name='{k}' autocomplete='off' value='{}'></label>",
        e(title),
        e(x)
    )
}
fn options(items: impl Iterator<Item = (String, String)>, active: &str) -> String {
    items
        .map(|(k, label)| {
            format!(
                "<option value='{}' {}>{}</option>",
                e(&k),
                if k == active { "selected" } else { "" },
                e(&label)
            )
        })
        .collect()
}
fn choice(k: &str, items: &[(&str, &str)], active: &str) -> String {
    let opts = options(
        items.iter().map(|(k, t)| (k.to_string(), t.to_string())),
        active,
    );
    format!("<select data-pref='{k}'>{opts}</select>")
}
fn pick(k: &str, value: &str, label: &str, on: bool) -> String {
    format!(
        "<button data-a='pref' data-k='{k}' data-x='{}' class='{}'>{}{}</button>",
        e(value),
        if on { "on" } else { "" },
        if on { icon("check") } else { String::new() },
        e(label)
    )
}
fn toggle(en: bool, k: &str, label: &str, on: bool) -> String {
    format!("<button class='row' data-a='pref' data-k='{k}' data-x='{}'><span>{}</span><u></u><small class='{}'>{}</small></button>",!on,e(label),if on{"hi"}else{""},if on{tr(en,"Вкл.","On")}else{tr(en,"Выкл.","Off")})
}
fn access(st: &Store) -> String {
    let p = &st.prefs;
    let en = p.english;
    let asks = if matches!(st.conn().protocol.as_str(), "codex" | "agy") {
        tr(
            en,
            "Подтверждать правки и доступ к вебу один раз на задачу.",
            "Approve project edits and web access once per task.",
        )
    } else {
        tr(
            en,
            "Спрашивать перед правками, командами и обращениями к вебу.",
            "Ask before edits, commands and web requests.",
        )
    };
    let auto = if en {
        "Allow routine project actions. Ask before risky operations."
    } else if st.conn().cli() {
        "Разрешить обычные правки проекта. Другие операции проверяет CLI."
    } else {
        "Статус Git без запроса. Правки, команды и ссылки требуют согласия."
    };
    let full = if en {
        "Commands can access the network and files outside the project."
    } else {
        "Разрешить изменения любых файлов на Mac и доступ к сети без запроса."
    };
    let mut html=format!("<dialog id='access' class='access'><div class='top'>{}<u></u><button data-a='show' data-x='rights'>{}</button></div>",if en{"How should actions be approved?"}else{"Как подтверждать действия агента?"},if en{"Learn more"}else{"Подробнее"});
    for (key, title, hint) in [
        (
            "ask",
            if en {
                "Ask for approval"
            } else {
                "Запрашивать разрешение"
            },
            asks,
        ),
        (
            "auto",
            if en {
                "Approve for me"
            } else {
                "Подтверждать за меня"
            },
            auto,
        ),
        (
            "full",
            if en {
                "Full access"
            } else {
                "Полный доступ"
            },
            full,
        ),
    ] {
        let active = p.access == key;
        html+=&format!("<button data-a='access' data-x='{key}' class='{}' aria-pressed='{active}'><span>{title}<small>{hint}</small></span>{}</button>",if key=="full"{"danger"}else{""},if active{icon("check")}else{String::new()});
    }
    if !p.build {
        html += if en {
            "<div class='top'>Plan is read-only. Full access is inactive.</div>"
        } else {
            "<div class='top'>План · только чтение. Полный доступ не действует.</div>"
        }
    }
    html += "</dialog>";
    let mut more=String::from(tr(en,"<p>План исключает правки. В режиме «Правки» действуют выбранные разрешения. Полный доступ сбрасывается при смене подключения, проекта и перезапуске. Внешние CLI применяют собственные ограничения. Для прямого API файловые инструменты ограничены проектом, команды выполняются без песочницы.</p>","<p>Plan is read-only. Build uses your selected permissions. Switching projects or connections and restarting the app reset full access. External CLIs enforce their own restrictions. Direct API file tools stay inside the project. Commands run outside the sandbox.</p>"));
    if !st.conn().cli() {
        more += &toggle(
            en,
            "files",
            tr(en, "Файлы проекта", "Project files"),
            p.files,
        )
    }
    more += &toggle(en, "web", tr(en, "Веб-инструменты", "Web tools"), p.web);
    if st.conn().protocol == "agy" && p.build {
        more+=tr(en,"<hr><h3>Antigravity · Правки</h3><small>Разрешения сбросятся при переходе в режим «План», смене проекта, подключения или перезапуске.</small>","<hr><h3>Antigravity · Build</h3><small>Switching to Plan, changing the project or connection, or restarting the app resets these permissions.</small>");
        more+=&text_format!(en,"<label>По одной команде на строку<textarea name='rules' rows='4' placeholder='cargo test'>{}</textarea></label><button data-a='grantCommands' data-field='rules'>Применить список</button>","<label>One command per line<textarea name='rules' rows='4' placeholder='cargo test'>{}</textarea></label><button data-a='grantCommands' data-field='rules'>Apply list</button>",e(&p.grants.commands.join("\n")));
        for dir in &p.grants.folders {
            let d = dir.display().to_string();
            more += &b("revokeFolder", &d, "close", &d)
        }
        more += &b(
            "grantFolder",
            "",
            "folder",
            tr(en, "Добавить папку", "Add folder"),
        );
        if p.access == "full" {
            more += tr(
                en,
                "<small>При полном доступе агент уже имеет доступ ко всем папкам.</small>",
                "<small>Full access already includes every folder.</small>",
            )
        }
        more += "<hr>";
    }
    more += &pop(
        "access",
        "shield",
        tr(en, "Вернуться к доступу", "Back to permissions"),
    );
    html + &panel(en, "rights", tr(en, "Доступ", "Permissions"), "", more)
}
pub fn localized_folders(
    groups: &Value,
    active: &str,
    root: &str,
    import: bool,
    en: bool,
) -> String {
    let mut html = String::new();
    for g in groups.as_array().into_iter().flatten() {
        let path = s(&g["root"]);
        let nested = g["folders"].is_array();
        let expanded = if import && active == "@filtered" {
            true
        } else if nested {
            projects::codex(root)
        } else {
            !import && root == path
        };
        let title = e(s(&g["name"]));
        let mut archive = String::new();
        if !import && (nested || !path.is_empty()) {
            let label = tr(en, "В архив", "Archive");
            let key = if nested { "@codex".into() } else { e(path) };
            archive=format!("<button data-a='archiveProject' data-x='{key}' title='{label}' aria-label='{label} · {title}'>{}</button>",icon("archive"));
        }
        html+=&format!("<details data-tree='{}' {}><summary class='r' title='{}'>{}<b class='cut'>{title}</b><u></u>{archive}{}</summary>",if nested{"@codex".into()}else{e(path)},if expanded{"open"}else{""},e(path),icon("folder"),icon("down"));
        if nested {
            html += &localized_folders(&g["folders"], active, root, import, en)
        } else {
            if !import && path != root {
                html += &b("new", path, "plus", tr(en, "Новый чат", "New chat"))
            }
            for row in g["items"].as_array().into_iter().flatten() {
                let key = e(s(&row["id"]));
                let text = s(&row["title"]);
                let text = if text.is_empty() {
                    tr(en, "Новый чат", "New chat")
                } else {
                    text
                };
                html+=&format!("<button class='thread {}' data-a='{}' data-x='{key}' title='{}'><span class='cut'>{}</span></button>",if key==active{"on"}else{""},if import{"restore"}else{"select"},e(text),e(text));
            }
        }
        html += "</details>"
    }
    html
}
fn settings(st: &Store) -> String {
    let en = st.prefs.english;
    let p = &st.prefs;
    let c = st.conn();
    let mut h = text_format!(
        en,
        "<h3>Оформление</h3><div class='bar'>{}{}</div>",
        "<h3>Appearance</h3><div class='bar'>{}{}</div>",
        pick("dark", "false", tr(en, "☼　Бумага", "☼　Paper"), !p.dark),
        pick("dark", "true", tr(en, "☾　Сумерки", "☾　Dusk"), p.dark)
    );
    h += &choice(
        "theme",
        &[
            ("", tr(en, "Обычная палитра", "Default palette")),
            ("mono", tr(en, "Графит", "Graphite")),
            ("system", tr(en, "Системная", "System")),
        ],
        &p.theme,
    );
    h += &choice(
        "accent",
        &[
            ("", tr(en, "Терракота", "Terracotta")),
            ("blue", tr(en, "Синий", "Blue")),
            ("green", tr(en, "Зелёный", "Green")),
            ("purple", tr(en, "Фиолетовый", "Purple")),
            ("gray", tr(en, "Серый", "Gray")),
        ],
        &p.accent,
    );
    h += &choice(
        "english",
        &[("false", tr(en, "Русский", "Russian")), ("true", "English")],
        &p.english.to_string(),
    );
    h += &toggle(
        en,
        "classic",
        if p.english {
            "Classic layout"
        } else {
            "Классический вид"
        },
        p.classic,
    );
    h += tr(en, "<hr><h3>Мои движки</h3>", "<hr><h3>My engines</h3>");
    h += &connections(st);
    h += &format!(
        "<div class='bar'>{}{}</div>",
        pop("configure", "settings", tr(en, "Настроить", "Configure")),
        pop("engines", "panel", tr(en, "Движки", "Engines"))
    );
    h += &text_format!(
        en,
        "<hr><h3>Запуск</h3><div class='bar'>{}{}</div>",
        "<hr><h3>Run</h3><div class='bar'>{}{}</div>",
        pop("access", "shield", tr(en, "Доступ", "Permissions")),
        pop("template", "edit", tr(en, "Шаблон", "Template"))
    );
    if c.protocol == "agy" && p.build {
        h += &pop(
            "rights",
            "folder",
            tr(
                en,
                "Команды и папки Antigravity",
                "Antigravity commands and folders",
            ),
        )
    }
    h += &toggle(
        en,
        "fresh_request",
        tr(en, "Только текущий запрос", "Current request only"),
        p.fresh_request,
    );
    h += &toggle(en, "web", tr(en, "Веб-инструменты", "Web tools"), p.web);
    if !c.cli() {
        h += &toggle(
            en,
            "files",
            tr(en, "Файлы проекта", "Project files"),
            p.files,
        )
    }
    if matches!(
        c.protocol.as_str(),
        "codex" | "claude" | "ds-claude" | "or-claude"
    ) {
        h += &toggle(
            en,
            "macax",
            tr(en, "Управление Mac · MacAX", "Mac control · MacAX"),
            p.macax,
        )
    }
    h+=&text_format!(en,"<label>Время, с · 0 без лимита<input type='number' min='0' max='7200' data-pref='timeout' value='{}'></label><label>Максимум токенов API<input type='number' min='256' max='16384' data-pref='max_tokens' value='{}'></label>","<label>Timeout in seconds · 0 for no limit<input type='number' min='0' max='7200' data-pref='timeout' value='{}'></label><label>API token limit<input type='number' min='256' max='16384' data-pref='max_tokens' value='{}'></label>",p.timeout,p.max_tokens);
    h += tr(en, "<hr><h3>Диктовка</h3>", "<hr><h3>Dictation</h3>");
    h += &choice(
        "voice",
        &[
            #[cfg(feature = "dictation")]
            ("tinyasr", tr(en, "TinyASR · локально", "TinyASR · local")),
            ("whisper", tr(en, "Whisper · локально", "Whisper · local")),
            ("apple", "Apple Speech"),
        ],
        &p.voice,
    );
    h += &choice(
        "lang",
        &[
            ("ru-RU", tr(en, "Русский", "Russian")),
            ("en-US", "English"),
        ],
        &p.lang,
    );
    if p.voice == "whisper" {
        h += &b(
            "whisper",
            "",
            "file",
            Path::new(&p.whisper_model)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(tr(en, "Выбрать модель .bin", "Choose a .bin model")),
        )
    } else if p.voice == "apple" {
        h += &toggle(
            en,
            "local",
            tr(en, "Только на этом Mac", "On this Mac only"),
            p.local,
        )
    }
    h += tr(en, "<hr><h3>Проекты</h3>", "<hr><h3>Projects</h3>");
    h += &toggle(
        en,
        "test_chats",
        tr(en, "Показать тестовые чаты", "Show test chats"),
        p.test_chats,
    );
    h += &b(
        "showHidden",
        "",
        "chat",
        tr(en, "Вернуть скрытые чаты", "Restore hidden chats"),
    );
    if !st.current().root.is_empty() {
        h += &b(
            "archiveProject",
            &st.current().root,
            "folder",
            tr(en, "В архив", "Archive project"),
        );
    }
    h += &toggle(
        en,
        "disable_index",
        tr(en, "Отключить фоновый поиск", "Disable background indexing"),
        p.disable_index,
    );
    h += tr(en, "<hr><h3>Система</h3>", "<hr><h3>System</h3>");
    h += &b(
        "setupGuide",
        "",
        "file",
        tr(en, "Установка CLI", "CLI setup"),
    );
    h += &b(
        "diagnostics",
        "",
        "gear",
        tr(en, "Проверить CLI и MacAX", "Check CLIs and MacAX"),
    );
    h += &b(
        "checkMacAX",
        "",
        "shield",
        tr(
            en,
            "Проверить регистрацию MacAX",
            "Check MacAX registration",
        ),
    );
    h += &b(
        "legacyPrefs",
        "",
        "settings",
        tr(en, "Перенести настройки 4.2.4", "Import 4.2.4 settings"),
    );
    h += &b(
        "migrate",
        "",
        "folder",
        tr(
            en,
            "Перенести подключения 4.2.4",
            "Import 4.2.4 connections",
        ),
    );
    h += &text_format!(
        en,
        "<hr><small>Чернушка Rust · {}</small>",
        "<hr><small>Chernushka Rust · {}</small>",
        env!("CARGO_PKG_VERSION")
    );
    panel(
        en,
        "settings",
        if p.english {
            "Settings"
        } else {
            "Настройки"
        },
        "drawer",
        h,
    )
}
fn connections(st: &Store) -> String {
    let en = st.prefs.english;
    let opts = options(
        st.available()
            .map(|x| (x.id.clone(), format!("{} · {}", x.name, source(en, x)))),
        &st.selected,
    );
    text_format!(
        en,
        "<select data-action='connection' aria-label='Мои движки'>{opts}</select>",
        "<select data-action='connection' aria-label='My engines'>{opts}</select>"
    )
}
fn engines(st: &Store) -> String {
    let en = st.prefs.english;
    let mut h = String::from("<div class='engineList'>");
    for c in st.available() {
        let name = e(&c.name);
        let key = e(&c.id);
        let selected = if st.selected == c.id { "on" } else { "" };
        h+=&format!("<div class='bar'><button class='engine {selected}' data-a='editEngine' data-x='{key}' title='{name}'><span class='cut'>{name}</span><small>{}</small>{}</button>",source(en,c),icon("gear"));
        if c.custom() {
            h += &b("removeEngine", &c.id, "", tr(en, "Удалить", "Delete"))
        } else if st.available().count() > 1 {
            h += &b("hideEngine", &c.id, "", tr(en, "Скрыть", "Hide"))
        }
        h += "</div>";
    }
    h += "</div><hr>";
    h += &pop("addEngine", "plus", tr(en, "Добавить движок", "Add engine"));
    h+=tr(en,"<p class='hint'>Скрытый движок можно вернуть с прежними настройками. Чтобы подключить второй аккаунт или ключ, откройте настройки движка и создайте копию.</p>","<p class='hint'>You can restore a hidden engine with its settings. To add another account or key, duplicate the connection in engine settings.</p>");
    let mut catalog=String::from(tr(en,"<input id='engineSearch' type='search' placeholder='Поиск по названию' autofocus><div class='choices'>","<input id='engineSearch' type='search' placeholder='Search by name' autofocus><div class='choices'>"));
    for c in st
        .connections
        .iter()
        .filter(|c| !c.enabled() && c.id != st.selected)
    {
        catalog += &b("editEngine", &c.id, "plus", &c.name);
    }
    catalog += tr(
        en,
        "</div><small id='noEngine' hidden>Нет совпадений</small><hr>",
        "</div><small id='noEngine' hidden>No matches</small><hr>",
    );
    catalog += &pop("engines", "panel", tr(en, "Мои движки", "My engines"));
    panel(
        en,
        "engines",
        tr(en, "Мои движки", "My engines"),
        "controls",
        h,
    ) + &panel(
        en,
        "addEngine",
        tr(en, "Добавить движок", "Add engine"),
        "controls",
        catalog,
    )
}
fn config_button(a: &str, t: &str, primary: bool) -> String {
    format!(
        "<button data-form='config' data-a='{a}' class='{}'>{}</button>",
        if primary { "primary" } else { "" },
        e(t)
    )
}
fn configure(st: &Store) -> String {
    let en = st.prefs.english;
    let c = st.conn();
    let mut h = format!("<div id='config' data-id='{}'>", e(&c.id));
    h += &field("name", tr(en, "Название", "Name"), &c.name);
    if c.account_supported() {
        let provider = match c.protocol.as_str() {
            "codex" => "ChatGPT",
            "agy" => "Google",
            _ => "Claude",
        };
        h+=&text_format!(en,"<div class='authSwitch'><label><input name='use_key' type='radio' value='false' {}>Аккаунт {provider}</label><label><input name='use_key' type='radio' value='true' {}>API-ключ</label></div>","<div class='authSwitch'><label><input name='use_key' type='radio' value='false' {}>{provider} account</label><label><input name='use_key' type='radio' value='true' {}>API key</label></div>",if !c.use_key{"checked"}else{""},if c.use_key{"checked"}else{""});
        h+=&text_format!(en,"<div class='accountPane'><p class='hint'>Используется текущий вход CLI. Для смены аккаунта завершите авторизацию в браузере.</p><div class='bar'>{}{}</div><div class='loginProgress'><button data-a='stop'>Остановить</button></div><small id='loginStatus' role='status'></small></div>","<div class='accountPane'><p class='hint'>Uses the current CLI session. To switch accounts, finish signing in through your browser.</p><div class='bar'>{}{}</div><div class='loginProgress'><button data-a='stop'>Stop</button></div><small id='loginStatus' role='status'></small></div>",config_button("login",tr(en,"Войти","Sign in"),true),config_button("status",tr(en,"Проверить вход","Check login"),false));
    }
    h += "<div class='keyPane'>";
    if c.protocol == "agy" {
        let targets = st
            .connections
            .iter()
            .filter(|x| gateway::ready(x))
            .map(|x| (x.id.clone(), format!("{} · {}", x.name, x.model)));
        let choices = options(
            std::iter::once((String::new(), tr(en, "Выкл.", "Off").to_string())).chain(targets),
            &c.fallback,
        );
        h+=&text_format!(en,"<label>Резерв при отказе региона<select name='fallback'>{choices}</select></label><small>Добавьте Gateway в «Мои движки» и выберите для него модель. Перед повтором программа спросит разрешение.</small>","<label>Fallback for region errors<select name='fallback'>{choices}</select></label><small>Add Gateway under My engines and select its model. You will be asked before a retry.</small>");
    }
    h += &format!(
        "<div class='bar'>{}{}</div>",
        config_button("chooseKey", tr(en, "Ввести ключ", "Enter key"), true),
        b(
            "passwords",
            "",
            "",
            tr(en, "Открыть «Пароли»", "Open Passwords")
        )
    );
    if migration::legacy_key(c).is_some() {
        h += &b(
            "legacyKey",
            "",
            "shield",
            tr(en, "Привязать ключ старой версии", "Link legacy API key"),
        );
    }
    if migration::can_bind(c) {
        h += &b(
            "oldBinding",
            "",
            "shield",
            tr(en, "Привязать ключ из 4.2.4", "Link key from 4.2.4"),
        )
    }
    if c.linked() {
        h += &text_format!(
            en,
            "<p class='hint'>Связано · {} / {}</p>{}",
            "<p class='hint'>Linked · {} / {}</p>{}",
            e(&c.key_service),
            e(&c.key_account),
            b("unlink", "", "", tr(en, "Отвязать запись", "Unlink entry"))
        )
    } else {
        h+=tr(en,"<p class='hint'>Сохранённый ключ подставляется автоматически. Для привязки существующей записи укажите службу и учётную запись.</p>","<p class='hint'>The saved key is filled in automatically. To link an existing entry, enter its service and account.</p>")
    }
    h += &text_format!(
        en,
        "<details><summary>Связка ключей macOS</summary>{}{}{}</details>",
        "<details><summary>macOS Keychain</summary>{}{}{}</details>",
        field(
            "service",
            tr(en, "Имя службы", "Service name"),
            &c.key_service
        ),
        field(
            "account",
            tr(en, "Учётная запись", "Account"),
            &c.key_account
        ),
        config_button("linkKey", tr(en, "Привязать запись", "Link entry"), false)
    );
    if !c.linked() {
        h += &b(
            "forget",
            "",
            "",
            tr(en, "Удалить сохранённый ключ", "Delete saved key"),
        )
    }
    h += "</div>";
    if c.cli() {
        h += &b(
            "setupGuide",
            "",
            "file",
            tr(en, "Как установить CLI", "CLI setup guide"),
        );
        h += &b(
            "copyInstaller",
            "",
            "panel",
            tr(en, "Скопировать адрес установщика", "Copy installer URL"),
        );

        h += &text_format!(
            en,
            "<details><summary>Путь к CLI</summary>{}</details>",
            "<details><summary>CLI path</summary>{}</details>",
            field(
                "executable",
                tr(
                    en,
                    "Пусто для автопоиска",
                    "Leave blank for automatic detection"
                ),
                &c.executable
            )
        )
    } else {
        let opts = options(
            ["openai", "anthropic", "gateway"]
                .into_iter()
                .map(|x| (x.into(), x.into())),
            &c.protocol,
        );
        h += &field("baseURL", tr(en, "Адрес API", "API endpoint"), &c.url);
        h+=&text_format!(en,"<details><summary>Протокол и тарифы</summary><label>Протокол<select name='protocol'>{opts}</select></label>","<details><summary>Protocol and pricing</summary><label>Protocol<select name='protocol'>{opts}</select></label>");
        h += &field(
            "device",
            tr(en, "ID устройства для Gateway", "Gateway device ID"),
            &c.device,
        );
        h+=&text_format!(en,"<label>Формат для OpenAI API<select name='json_mode'><option value='false'>Обычный</option><option value='true' {}>JSON</option></select></label>","<label>OpenAI API format<select name='json_mode'><option value='false'>Standard</option><option value='true' {}>JSON</option></select></label>",if c.json_mode{"selected"}else{""});
        h += tr(
            en,
            "<small>Цена за миллион токенов, $</small><div class='bar rates'>",
            "<small>Price per million tokens, $</small><div class='bar rates'>",
        );
        for (k, t, v) in [
            ("input_rate", tr(en, "Вход", "Input"), Some(c.input_rate)),
            ("cache_rate", tr(en, "Кэш", "Cache"), c.cache_rate),
            (
                "output_rate",
                tr(en, "Выход", "Output"),
                Some(c.output_rate),
            ),
        ] {
            h+=&format!("<label>{t}<input name='{k}' type='number' step='any' min='0' placeholder='—' value='{}'></label>",v.map(|n|n.to_string()).unwrap_or_default())
        }
        h += "</div></details>"
    }
    h += &format!(
        "</div><div class='bar'>{}{}</div><hr>",
        config_button("configure", tr(en, "Сохранить", "Save"), true),
        pop("engines", "panel", tr(en, "Мои движки", "My engines"))
    );
    h += &b(
        "clone",
        "",
        "plus",
        tr(en, "Создать копию подключения", "Duplicate connection"),
    );
    if c.custom() {
        h += &b(
            "removeEngine",
            &c.id,
            "",
            tr(en, "Удалить подключение", "Delete connection"),
        )
    }
    panel(
        en,
        "configure",
        tr(en, "Подключение", "Connection"),
        "controls",
        h,
    )
}
fn model(st: &Store) -> String {
    let en = st.prefs.english;
    let c = st.conn();
    let mut h = format!(
        "<div class='bar enginePicker'>{}{}</div>",
        connections(st),
        pop("engines", "gear", tr(en, "Движки", "Engines"))
    );
    if let Some(rate) = pricing::source(c) {
        let label = if en {
            match rate {
                "Тариф подключения" => "Custom rate",
                "Gemini · текстовый тариф из 4.2.4" => "Gemini · 4.2.4 text rate",
                _ => "DeepSeek · 4.2.4 peak rate",
            }
        } else {
            rate
        };
        h += &format!(
            "<small>{} · {}</small>",
            tr(en, "Оценка стоимости", "Estimated cost"),
            label
        );
    }
    h += "<div id='modelForm'>";
    let ag = c.protocol == "agy";
    let (active, level) = if ag {
        agy::selection(c, &c.model, &c.effort)
    } else {
        (c.model.clone(), c.effort.clone())
    };
    let families = if ag { agy::families(c) } else { vec![] };
    if !c.models.is_empty() || !families.is_empty() {
        h+=tr(en,"<input id='modelSearch' type='search' placeholder='Поиск модели' autofocus><div class='choices' id='modelList'>","<input id='modelSearch' type='search' placeholder='Search models' autofocus><div class='choices' id='modelList'>");
        if ag {
            for (m, levels) in &families {
                let sel = if m == &active { "on" } else { "" };
                h+=&format!("<button class='{sel}' data-a='family' data-levels='{1}' title='{0}' data-x='{0}'><span class='cut'>{0}</span>{2}</button>",e(m),e(&levels.join(",")),icon("right"));
            }
        } else {
            for m in &c.models {
                let sel = if m == &c.model { "on" } else { "" };
                h+=&format!("<button class='{sel}' data-a='quickModel' title='{0}' data-x='{0}'><span class='cut'>{0}</span>{1}</button>",e(m),if m==&c.model{icon("check")}else{String::new()});
            }
        }
        h += tr(
            en,
            "</div><small id='noModel' hidden>Нет совпадений. Можно ввести ID вручную.</small>",
            "</div><small id='noModel' hidden>No matches. Enter a model ID manually.</small>",
        );
    } else {
        h += tr(
            en,
            "<p class='hint'>Обновите список доступных моделей или введите ID вручную.</p>",
            "<p class='hint'>Refresh the model list or enter an ID manually.</p>",
        );
    }
    h += &text_format!(
        en,
        "<label>ID модели<input name='model' value='{}' placeholder='{}'></label>",
        "<label>Model ID<input name='model' value='{}' placeholder='{}'></label>",
        e(&active),
        if c.cli() {
            tr(en, "По умолчанию", "Default")
        } else {
            tr(en, "Укажите ID модели", "Enter model ID")
        }
    );
    if ag {
        let opts = families
            .iter()
            .find(|(m, _)| m == &active)
            .map(|(_, ls)| {
                options(
                    ls.iter().map(|l| (l.clone(), effort::label(l, en).into())),
                    &level,
                )
            })
            .unwrap_or_default();
        h+=&text_format!(en,"<label id='agyLevel' {}>Уровень рассуждений<select name='effort'>{opts}</select></label>","<label id='agyLevel' {}>Reasoning effort<select name='effort'>{opts}</select></label>",if opts.is_empty(){"hidden"}else{""});
    }
    if matches!(c.protocol.as_str(), "codex" | "claude" | "openai") {
        let efforts = options(
            std::iter::once("")
                .chain(effort::levels(c, &active))
                .map(|x| {
                    (
                        x.into(),
                        if x.is_empty() {
                            tr(en, "По умолчанию", "Default").into()
                        } else {
                            effort::label(x, en).into()
                        },
                    )
                }),
            &c.effort,
        );
        let attrs = if matches!(c.protocol.as_str(), "codex" | "openai") {
            format!(
                "data-levels='{}' {}",
                e(&json!(c.efforts).to_string()),
                if effort::levels(c, &active).is_empty() {
                    "hidden"
                } else {
                    ""
                }
            )
        } else {
            String::new()
        };
        h += &text_format!(
            en,
            "<label {attrs}>Уровень рассуждений<select name='effort'>{efforts}</select></label>",
            "<label {attrs}>Reasoning effort<select name='effort'>{efforts}</select></label>"
        );
    }
    h += &format!(
        "<span hidden id='effortLabels' data-map='{}'></span>",
        e(&effort::labels(en).to_string())
    );
    h+=tr(en,"</div><div class='bar'><button data-a='model' data-form='modelForm' class='primary'>Выбрать</button>","</div><div class='bar'><button data-a='model' data-form='modelForm' class='primary'>Select</button>");
    if !matches!(c.protocol.as_str(), "claude" | "ds-claude" | "or-claude") {
        h += &b("models", "", "", tr(en, "Обновить список", "Refresh list"))
    }
    h += "</div>";
    panel(en, "models", tr(en, "Модель", "Model"), "controls", h)
}
fn more(st: &Store) -> String {
    let en = st.prefs.english;
    let p = &st.prefs;
    let c = st.current();
    let mut h = String::new();
    for (k, i, t) in [
        ("rename", "edit", tr(en, "Название чата", "Chat title")),
        (
            "configure",
            "settings",
            tr(en, "Подключения", "Connections"),
        ),
        (
            "template",
            "file",
            tr(en, "Шаблон и границы", "Template and scope"),
        ),
        (
            "history",
            "clock",
            tr(en, "История запусков", "Run history"),
        ),
    ] {
        h += &pop(k, i, t)
    }
    for (a, x, i, t) in [
        (
            "import",
            "",
            "folder",
            tr(en, "Импортировать чаты", "Import chats"),
        ),
        (
            "files",
            ".",
            "file",
            tr(en, "Редактор проекта", "Project editor"),
        ),
        ("git", "", "git", tr(en, "Изменения Git", "Git changes")),
        (
            "export",
            "",
            "edit",
            tr(en, "Сохранить в Markdown", "Save as Markdown"),
        ),
        ("hide", &c.id, "chat", tr(en, "Скрыть чат", "Hide chat")),
        ("delete", "", "close", tr(en, "Удалить чат", "Delete chat")),
    ] {
        h += &b(a, x, i, t)
    }
    if st.conn().protocol == "codex" && !st.conn().use_key && !p.team_on && !p.image_mode {
        h += &b(
            "terminal",
            "",
            "panel",
            tr(en, "Открыть Codex в Терминале", "Open Codex in Terminal"),
        );
    }
    h += tr(
        en,
        "<button hidden id='repeatLast' data-a='repeatLast'>Повторить последний запуск</button>",
        "<button hidden id='repeatLast' data-a='repeatLast'>Repeat last run</button>",
    );
    let mut dialogs = panel(en, "more", tr(en, "Действия", "Actions"), "stack", h);
    dialogs += &panel(
        en,
        "rename",
        tr(en, "Название чата", "Chat title"),
        "",
        field("title", "", &c.title)
            + tr(
                en,
                "<button class='primary' data-a='rename' data-field='title'>Сохранить</button>",
                "<button class='primary' data-a='rename' data-field='title'>Save</button>",
            ),
    );
    let mut add = b(
        "folder",
        "",
        "folder",
        tr(en, "Открыть папку", "Open folder"),
    );
    add += &toggle(
        en,
        "fresh_request",
        tr(en, "Только текущий запрос", "Current request only"),
        p.fresh_request,
    );
    add += &pop(
        "template",
        "edit",
        tr(en, "Шаблон и границы", "Template and scope"),
    );
    add += &pop("web", "web", tr(en, "Добавить ссылку", "Add link"));
    add += &b(
        "reviewPrompt",
        "",
        "file",
        tr(en, "Текст запроса", "Review prompt"),
    );
    if let Some(t) = c.turns.last() {
        add += &b(
            "insert",
            &t.prompt,
            "clock",
            tr(en, "Вернуть последний запрос", "Insert last prompt"),
        )
    }
    dialogs += &panel(en, "add", tr(en, "Добавить", "Add"), "stack", add);
    dialogs+=&panel(en,"outgoing",tr(en,"Текст для отправки","Review before sending"),"controls",format!("<textarea name='finalText' rows='12' aria-label='{}'></textarea><p class='hint'>{}</p><div class='bar'><button data-a='close'>{}</button><button data-field='finalText' data-a='overridePrompt'>{}</button><button class='primary' data-field='finalText' data-a='edited'>{}</button></div>",tr(en,"Запрос","Prompt"),tr(en,"Можно отправить сразу или заменить текст в поле ввода на один запуск. Режим, права и история применяются отдельно.","Send now or use this text for the next run. Mode, permissions and history apply separately."),tr(en,"Отмена","Cancel"),tr(en,"В поле ввода","Use in draft"),tr(en,"Отправить","Send")));
    dialogs+=&panel(en,"template",tr(en,"Шаблоны и границы","Templates and scope"),"controls",text_format!(en,"<div id='templateForm'><label>План<textarea name='plan'>{}</textarea></label><label>Правки<textarea name='build'>{}</textarea></label><label>Границы текущей задачи в режиме «Правки»<textarea name='scope'>{}</textarea></label></div><button class='primary' data-a='templates' data-form='templateForm'>Сохранить</button>","<div id='templateForm'><label>Plan<textarea name='plan'>{}</textarea></label><label>Build<textarea name='build'>{}</textarea></label><label>Current Build task scope<textarea name='scope'>{}</textarea></label></div><button class='primary' data-a='templates' data-form='templateForm'>Save</button>",e(&p.template),e(p.build_template.as_ref().unwrap_or(&p.template)),e(&p.scope)));
    dialogs+=&panel(en,"web",tr(en,"Веб","Web"),"",toggle(en,"web",tr(en,"Веб-инструменты","Web tools"),p.web)+tr(en,"<input name='url' placeholder='https://…'><button data-a='page' data-field='url' class='on'>Добавить страницу в черновик</button>","<input name='url' placeholder='https://…'><button data-a='page' data-field='url' class='on'>Add page to draft</button>"));
    let mut team = text_format!(
        en,
        "<small>Ведущая модель · {} {}</small><hr>",
        "<small>Lead model · {} {}</small><hr>",
        e(&st.conn().name),
        e(&st.conn().model)
    );
    team += &toggle(
        en,
        "team_on",
        tr(en, "Работать командой", "Use team mode"),
        p.team_on,
    );
    team += &pop("engines", "plus", tr(en, "Добавить движки", "Add engines"));
    team+=&format!("<div class='bar'><button data-a='rosterTab' data-x='lead'>{}</button><button data-a='rosterTab' data-x='helper'>{} · {}/6</button></div><div id='leadOptions' hidden>{}</div><div id='helperOptions'>",tr(en,"Оркестратор","Lead model"),tr(en,"Помощники","Helpers"),p.team.len(),pop("models","chat",tr(en,"Настроить ведущую модель","Configure lead model")));
    if st.conn().protocol == "codex" && !st.conn().use_key {
        team += &toggle(
            en,
            "auto_team",
            tr(en, "Автоподбор для Codex", "Auto-select for Codex"),
            p.auto_team,
        );
    }
    team+=tr(en,"<small>Выберите до шести моделей. Ведущий распределяет задачи между двумя из них. Каждый вызов может оплачиваться отдельно.</small>","<small>Choose up to six models. The lead can assign work to two of them. Each call may be billed separately.</small>");
    team += &toggle(
        en,
        "helper_files",
        tr(
            en,
            "Чтение файлов · ручной состав",
            "File access for selected helpers",
        ),
        p.helper_files,
    );
    for key in &p.team {
        let (id, model) = key.split_once('|').unwrap_or((key, ""));
        if let Some(x) = st.available().find(|c| c.id == id) {
            team += &b(
                "helper",
                key,
                "close",
                &format!(
                    "{} · {}",
                    x.name,
                    if model.is_empty() { &x.model } else { model }
                ),
            )
        }
    }
    team += &format!(
        "</div><input id='teamSearch' type='search' placeholder='{}'><div id='teamList'>",
        tr(en, "Найти движок или модель", "Find an engine or model")
    );
    for x in st.available() {
        let (models, current) = workspace::team_models(x);
        if models.is_empty() {
            continue;
        }
        team += &format!(
            "<details><summary class='cut'>{}</summary><div class='choices'>",
            e(&x.name)
        );
        for m in models {
            let key = format!("{}|{}", x.id, m);
            let lead = x.id == st.selected && m == current;
            let chosen = p.team.contains(&key) || (m == current && p.team.contains(&x.id));
            let title = if m.is_empty() {
                tr(en, "По умолчанию", "Default")
            } else {
                &m
            };
            team+=&format!("<button data-a='teamChoice' data-x='{}' data-lead='{lead}' data-chosen='{chosen}' title='{}'><span class='cut'>{}</span>{}</button>",e(&key),e(title),e(title),icon(if lead{"check"}else{"plus"}));
        }
        team += "</div></details>";
    }
    team += &format!(
        "<small id='noTeam' hidden>{}</small></div>",
        tr(en, "Нет подходящих моделей", "No matching models")
    );
    dialogs += &panel(en, "team", tr(en, "Команда", "Team"), "stack", team);
    if !st.archived_projects.is_empty() {
        let mut list = String::new();
        if st
            .archived_projects
            .iter()
            .filter(|r| projects::codex(r))
            .count()
            > 1
        {
            list += &b(
                "restoreProject",
                "@codex",
                "folder",
                tr(
                    en,
                    "Вернуть все проекты Codex",
                    "Restore all Codex projects",
                ),
            );
        }
        for path in &st.archived_projects {
            list += &format!(
                "<div><small style='overflow-wrap:anywhere'>{}</small>{}</div>",
                e(path),
                b(
                    "restoreProject",
                    path,
                    "folder",
                    tr(en, "Восстановить", "Restore")
                )
            );
        }
        dialogs += &panel(
            en,
            "archive",
            tr(en, "Архив проектов", "Archived projects"),
            "stack",
            list,
        );
    }
    let h=format!("<input type='search' id='historyQuery' placeholder='{}' autofocus><div id='historyRows'></div>",tr(en,"Запрос, проект, движок или модель","Prompt, project, engine or model"));
    dialogs += &panel(
        en,
        "history",
        tr(en, "История запусков", "Run history"),
        "stack",
        h,
    );
    dialogs+=&panel(en,"palette",tr(en,"Поиск","Search"),"stack",tr(en,"<input id='allquery' placeholder='Команда, проект или текст переписки' autofocus><div id='matches'></div>","<input id='allquery' placeholder='Command, project or chat text' autofocus><div id='matches'></div>").into());
    dialogs += &panel(
        en,
        "mode",
        tr(en, "Режим задачи", "Task mode"),
        "stack",
        pick(
            "build",
            "false",
            tr(en, "План · только чтение", "Plan · read only"),
            !p.build,
        ) + &pick(
            "build",
            "true",
            tr(en, "Правки · выполнение задачи", "Build · run task"),
            p.build,
        ),
    );
    let mut image = choice(
        "image_provider",
        &[
            ("codex", "ChatGPT · Codex"),
            ("openai", "OpenAI · API"),
            ("google", "Google · API"),
        ],
        &p.image_provider,
    );
    if p.image_provider == "codex" {
        image += tr(
            en,
            "<small>Нужен вход через ChatGPT в Codex. Ключ API не используется.</small>",
            "<small>Sign in to Codex via ChatGPT. This option does not use an API key.</small>",
        );
    } else {
        let active = images::selected(&p.image_provider, &p.image_model)
            .unwrap_or_else(|_| p.image_model.clone());
        image += tr(en, "<h3>Модель</h3>", "<h3>Model</h3>");
        image += "<div class='choices'>";
        for id in images::choices(st) {
            let on = id == active;
            image += &format!(
                "<button data-a='imageModel' data-x='{0}' class='{1}' aria-pressed='{on}' title='{0}'>{2}<span class='cut'>{0}</span></button>",
                e(&id),
                if on { "on" } else { "" },
                if on { icon("check") } else { String::new() }
            );
        }
        image += "</div>";
        image += &format!(
            "<label>{}<input name='customImageModel' autocomplete='off' value='{}'></label>",
            tr(en, "ID модели", "Model ID"),
            e(&active)
        );
        image += &format!(
            "<div class='bar'><button class='primary' data-a='imageModel' data-field='customImageModel'>{}</button>{}</div>",
            tr(en, "Применить ID", "Apply ID"),
            b("imageModels", "", "", tr(en, "Обновить каталог", "Refresh catalog"))
        );
    }
    image += tr(
        en,
        "<hr><h3>Образец</h3><p class='hint'>PNG, JPEG или WebP до 10 МиБ. Выбранный сервис получит файл вместе с запросом.</p>",
        "<hr><h3>Reference</h3><p class='hint'>PNG, JPEG or WebP up to 10 MiB. The selected provider receives this file with your prompt.</p>",
    );
    if p.reference.is_empty() {
        image += &b(
            "sample",
            "",
            "image",
            tr(en, "Добавить образец", "Add reference"),
        );
    } else {
        image += &format!(
            "<div class='cut' title='{}'>{}</div><div class='bar'>{}{}</div>",
            e(&p.reference),
            e(images::filename(&p.reference)),
            b("sample", "", "image", tr(en, "Заменить", "Replace")),
            b("unsample", "", "close", tr(en, "Убрать", "Remove"))
        );
    }
    dialogs += &panel(
        en,
        "picture",
        tr(en, "Картинки", "Images"),
        "controls",
        image,
    );
    dialogs
}
pub fn runs(st: &Store, query: &str) -> String {
    let en = st.prefs.english;
    let q = query.trim().to_lowercase();
    let mut rows = vec![];
    for chat in st.chats.iter().filter(|c| !st.is_archived(&c.root)) {
        let whole = q.is_empty()
            || chat.root.to_lowercase().contains(&q)
            || chat.title.to_lowercase().contains(&q);
        for (i, t) in chat.turns.iter().enumerate().rev() {
            if whole
                || [&t.prompt, &t.model, &t.engine]
                    .iter()
                    .any(|s| s.to_lowercase().contains(&q))
            {
                rows.push((chat, i, t))
            }
        }
    }
    rows.sort_by_key(|(_, _, t)| std::cmp::Reverse(t.time));
    if rows.is_empty() {
        return tr(en, "<p>Запуски не найдены</p>", "<p>No runs found</p>").into();
    }
    let mut h = format!("<small>{} / {}</small>", rows.len().min(400), rows.len());
    for (chat, i, t) in rows.into_iter().take(400) {
        let cost = if t.cost > 0. {
            format!(" · ≈${:.4}", t.cost)
        } else {
            String::new()
        };
        let meta = format!(
            "{} · {} · {} {}{}",
            t.engine,
            t.model,
            t.seconds,
            tr(en, "с", "s"),
            cost
        );
        h+=&format!("<button data-a='runAt' data-x='{}' data-index='{i}'>{}<span class='cut'>{}<small class='cut'>{}</small></span></button>",e(&chat.id),icon(if t.error.is_empty(){"check"}else{"close"}),e(&short(&t.prompt,120)),e(&meta));
    }
    h
}
pub fn global(st: &Store, q: &str) -> String {
    let en = st.prefs.english;
    let q = q.trim().to_lowercase();
    let mut out = String::new();
    let c = st.current();
    let project = !c.root.is_empty();
    let history = !c.turns.is_empty();
    let mut add = |visible: bool, action: &str, key: &str, i: &str, ru: &str, english: &str| {
        let name = if en { english } else { ru };
        if visible && name.to_lowercase().contains(&q) {
            out += &b(action, key, i, name);
        }
    };
    add(true, "new", "", "edit", "Новый чат", "New chat");
    add(
        true,
        "folder",
        "",
        "folder",
        "Открыть проект",
        "Open project",
    );
    add(true, "show", "settings", "gear", "Настройки", "Settings");
    add(
        !st.prefs.image_mode,
        "show",
        "models",
        "chat",
        "Выбрать модель",
        "Select model",
    );
    add(
        st.prefs.image_mode,
        "show",
        "picture",
        "image",
        "Настройки изображения",
        "Image settings",
    );
    add(
        true,
        "show",
        "team",
        "team",
        "Команда моделей",
        "Model team",
    );
    add(
        true,
        "limits",
        "",
        "clock",
        "Лимиты и баланс",
        "Limits and balance",
    );
    add(
        history,
        "find",
        "",
        "search",
        "Поиск в диалоге",
        "Find in chat",
    );
    add(
        true,
        "import",
        "",
        "clock",
        "Импортировать чаты",
        "Import chats",
    );
    add(
        !st.archived_projects.is_empty(),
        "show",
        "archive",
        "archive",
        "Архив проектов",
        "Archived projects",
    );
    add(
        project,
        "files",
        ".",
        "file",
        "Файлы проекта",
        "Project files",
    );
    add(project, "git", "", "git", "Изменения Git", "Git changes");
    add(
        history,
        "export",
        "",
        "file",
        "Экспортировать чат",
        "Export chat",
    );
    if !out.is_empty() {
        out += "<hr>";
    }
    for c in st
        .chats
        .iter()
        .filter(|c| !c.hidden && !st.is_archived(&c.root))
    {
        let hit = c.title.to_lowercase().contains(&q)
            || c.root.to_lowercase().contains(&q)
            || c.turns.iter().any(|t| {
                t.prompt.to_lowercase().contains(&q) || t.answer.to_lowercase().contains(&q)
            });
        if hit {
            out += &b(
                "select",
                &c.id,
                "chat",
                &format!(
                    "{} · {}",
                    Path::new(&c.root)
                        .file_name()
                        .unwrap_or_default()
                        .to_string_lossy(),
                    if c.title.is_empty() {
                        tr(en, "Новый чат", "New chat")
                    } else {
                        &c.title
                    }
                ),
            )
        }
    }
    if out.is_empty() {
        tr(en, "Ничего не найдено", "No results").into()
    } else {
        out
    }
}
pub fn screen(st: &Store) -> String {
    let c = st.current();
    let p = &st.prefs;
    let en = p.english;
    let title = if c.title.is_empty() {
        if en {
            "New chat"
        } else {
            "Новый чат"
        }
    } else {
        &c.title
    };
    let groups = projects::grouped(st.projects.iter().map(String::as_str), &st.chats);
    let mut h=text_format!(en,"<aside><header><div class='logo r'>{CAT} {}</div><u></u><button data-a='fold' aria-label='Свернуть'>{}</button></header>","<aside><header><div class='logo r'>{CAT} {}</div><u></u><button data-a='fold' aria-label='Collapse'>{}</button></header>",if en{"Chernushka"}else{"Чернушка"},icon("panel"));
    h += &b("new", "", "edit", if en { "New chat" } else { "Новый чат" })
        .replace("</button>", "<u></u><small>⌘ N</small></button>");
    h += &pop("palette", "search", if en { "Search" } else { "Поиск" })
        .replace("</button>", "<u></u><small>⌘ K</small></button>");
    h += &pick(
        "image_mode",
        if p.image_mode { "false" } else { "true" },
        if p.image_mode {
            tr(en, "← Агент", "← Agent")
        } else if en {
            "Images"
        } else {
            tr(en, "Картинки", "Images")
        },
        p.image_mode,
    )
    .replacen(">", &format!(">{}", icon("image")), 1);
    h+=&text_format!(en,"<div class='label bar'>{}<u></u><button style='width:auto' data-a='folder' aria-label='Открыть проект'>{}</button></div><div class='scroll' id='projects'>{}</div>","<div class='label bar'>{}<u></u><button style='width:auto' data-a='folder' aria-label='Open project'>{}</button></div><div class='scroll' id='projects'>{}</div>",if en{"Projects"}else{"Проекты"},icon("plus"),localized_folders(&groups,&c.id,&c.root,false,en));
    if !st.archived_projects.is_empty() {
        h += &pop(
            "archive",
            "archive",
            tr(en, "Архив проектов", "Archived projects"),
        );
    }
    h += &b(
        "import",
        "",
        "folder",
        if en {
            "Import chats"
        } else {
            "Импорт чатов"
        },
    );
    h += &pop(
        "history",
        "clock",
        if en {
            "Run history"
        } else {
            "История запусков"
        },
    );
    h += tr(
        en,
        "<button id='limitButton' data-a='limits' title='Лимиты и баланс'>Лимиты</button>",
        "<button id='limitButton' data-a='limits' title='Limits and balance'>Limits</button>",
    );
    let name = Path::new(&c.root)
        .file_name()
        .and_then(|v| v.to_str())
        .unwrap_or(if en {
            "Open project"
        } else {
            "Открыть проект"
        });
    h+=&text_format!(en,"</aside><main><nav><button data-a='fold' aria-label='Показать проекты' id='expand'>{}</button><button class='dim' data-a='folder' title='{}'>{}<span class='cut'>{}</span></button><span class='dim'>/</span><b title='{4}'>{}</b><u></u>","</aside><main><nav><button data-a='fold' aria-label='Show projects' id='expand'>{}</button><button class='dim' data-a='folder' title='{}'>{}<span class='cut'>{}</span></button><span class='dim'>/</span><b title='{4}'>{}</b><u></u>",icon("panel"),e(&c.root),icon("folder"),e(name),e(title));
    h+=&format!("<button data-a='solo' class='{}'>{}<span class='rtitle'>{}</span></button><button data-a='show' data-x='team' class='{}'>{}<span class='rtitle'>{}</span></button>",if !p.team_on&&!p.image_mode{"on"}else{""},icon("chat"),if en{"Agent"}else{"Агент"},if p.team_on{"on"}else{""},icon("team"),if en{"Team"}else{"Команда"});
    h+=&text_format!(en,"<button data-a='find' title='Поиск · ⌘F' aria-label='Поиск в диалоге'>{}</button>{}{}</nav>","<button data-a='find' title='Search · ⌘F' aria-label='Find in chat'>{}</button>{}{}</nav>",icon("search"),ib("more","dots",tr(en,"Действия","Actions")),ib("settings","gear",tr(en,"Настройки","Settings")));
    h+=&text_format!(en,"<div id='find' hidden class='bar'><input id='query' placeholder='{}'><span id='count' class='dim'></span><button data-a='prev' title='Shift + Enter'>↑</button><button data-a='next' title='Enter'>↓</button><button data-a='closefind' aria-label='Закрыть'>{}</button></div>","<div id='find' hidden class='bar'><input id='query' placeholder='{}'><span id='count' class='dim'></span><button data-a='prev' title='Shift + Enter'>↑</button><button data-a='next' title='Enter'>↓</button><button data-a='closefind' aria-label='Close'>{}</button></div>",if en{"Find in chat"}else{"Поиск в диалоге"},icon("close"));
    h += tr(
        en,
        "<button id='jump' data-a='jump' hidden>↓ Вниз</button><div id='flow'>",
        "<button id='jump' data-a='jump' hidden>↓ Bottom</button><div id='flow'>",
    );
    if c.turns.is_empty() {
        h += &format!(
            "<section id='empty'>{CAT}<h1>{}</h1></section>",
            if en {
                "Where should we start?"
            } else {
                "С чего начнём?"
            }
        )
    }
    h += "<section id='turns'>";
    if !c.title.is_empty() {
        h += &format!("<h1 class='cut' title='{0}'>{0}</h1>", e(title))
    }
    for (i, t) in c.turns.iter().enumerate() {
        h+=&format!("<div id='turn-{i}' class='q searchable'>{}</div><div class='agent r'>{CAT} {} <small>{} · {}</small></div>",e(&t.prompt),if en{"Chernushka"}else{"Чернушка"},e(&t.engine),e(&t.model));
        if !t.log.is_empty() {
            h+=&text_format!(en,"<details class='log'><summary>›　Ход работы · {} · {} с</summary><pre>{}</pre></details>","<details class='log'><summary>›　Progress · {} · {} s</summary><pre>{}</pre></details>",t.log.len(),t.seconds,e(&t.log.join("\n")))
        }
        if !t.summary.is_empty() {
            h+=&text_format!(en,"<details class='log'><summary>›　Размышления</summary><div class='pre searchable'>{}</div></details>","<details class='log'><summary>›　Reasoning</summary><div class='pre searchable'>{}</div></details>",e(&t.summary))
        }
        h += &format!("<div class='answer searchable'>{}</div>", md(&t.answer));
        if !t.error.is_empty() {
            h += &format!("<div class='error'>{}</div>", e(&t.error))
        }
        if !t.image.is_empty() {
            h += &b(
                "previewImage",
                &t.image,
                "image",
                tr(en, "Показать", "Show"),
            );
            h += &b(
                "reveal",
                &t.image,
                "folder",
                tr(en, "В Finder", "Show in Finder"),
            )
        }
        let mut usage = if t.usage.is_object() {
            text_format!(
                en,
                "Вход {} · выход {} · кэш {}",
                "Input {} · output {} · cache {}",
                t.usage["input_tokens"].as_u64().unwrap_or_default(),
                t.usage["output_tokens"].as_u64().unwrap_or_default(),
                t.usage["cached_tokens"]
                    .as_u64()
                    .or_else(|| t.usage["cached_input_tokens"].as_u64())
                    .or_else(|| t.usage["cache_read_input_tokens"].as_u64())
                    .unwrap_or_default()
            )
        } else {
            String::new()
        };
        if let Some(n) = api::reasoning_tokens(&t.usage).filter(|n| *n > 0) {
            usage += &text_format!(en, " · рассуждения {n}", " · reasoning {n}")
        }
        h+=&text_format!(en,"<div class='r bottom'><small>{usage} {}</small><u></u><button class='dim' data-a='copy' data-x='{i}'>Копировать</button><button class='dim' data-a='retry' data-x='{i}'>В черновик</button></div>","<div class='r bottom'><small>{usage} {}</small><u></u><button class='dim' data-a='copy' data-x='{i}'>Copy</button><button class='dim' data-a='retry' data-x='{i}'>To draft</button></div>",if t.cost>0.{format!("· ≈${:.4}",t.cost)}else{String::new()});
    }
    h+=tr(en,"<div id='pending' class='q' hidden></div><div id='live'></div><details id='steps' class='log' hidden><summary id='stepTitle'>Ход работы</summary><pre id='progress'></pre></details></section></div><div id='base'>","<div id='pending' class='q' hidden></div><div id='live'></div><details id='steps' class='log' hidden><summary id='stepTitle'>Progress</summary><pre id='progress'></pre></details></section></div><div id='base'>");
    if p.image_mode {
        h += &format!(
            "<div class='r'>{}{}<small>{}</small></div>",
            pop(
                "picture",
                "image",
                tr(en, "Настройки изображения", "Image settings")
            ),
            b("sample", "", "plus", tr(en, "Образец", "Reference")),
            e(images::filename(&p.reference))
        )
    }
    if c.original_draft.is_some() {
        h+=&format!("<div class='bar' id='customPrompt'><small>{}</small><u></u><button class='hi' data-a='resetPrompt'>{}</button></div>",tr(en,"Свой текст на один запуск · без шаблона","One-time prompt · template off"),tr(en,"Сбросить","Reset"));
    }
    h+=&text_format!(en,"<div class='entry'><textarea rows='2' id='draft' aria-label='Запрос' placeholder='{}'>{}</textarea><div class='r'>","<div class='entry'><textarea rows='2' id='draft' aria-label='Prompt' placeholder='{}'>{}</textarea><div class='r'>",if p.image_mode{tr(en,"Опишите картинку","Describe the image")}else if en{"What next?"}else{"Что сделать дальше?"},e(&c.draft));
    h += &ib("add", "plus", tr(en, "Добавить", "Add"));
    if !p.image_mode {
        h += &format!(
            "<button class='hi' data-a='show' data-x='mode'><b>{}</b>⌄</button>",
            if p.build {
                tr(en, "Правки", "Build")
            } else {
                tr(en, "План", "Plan")
            }
        );
        let model = if st.conn().model.is_empty() {
            &st.conn().name
        } else {
            &st.conn().model
        };
        h+=&format!("<button title='{0}' id='model' data-a='show' data-x='models'><span class='cut'>{}</span> ⌄</button>",e(model));
        if !st.conn().effort.is_empty() {
            h += &pop("models", "", effort::label(&st.conn().effort, en))
        }
    } else {
        h += &pop("picture", "", images::caption(p))
    }
    h+=&text_format!(en,"<u></u><button id='mic' data-a='record' aria-label='Диктовка' title='Диктовка · ⇧⌘D'>{}</button><button class='send' id='send' data-a='send' aria-label='Отправить' title='⌘Enter'>{}</button><button class='send' id='cancel' data-a='stop' title='Остановить'>{}</button></div></div>","<u></u><button id='mic' data-a='record' aria-label='Dictation' title='Dictation · ⇧⌘D'>{}</button><button class='send' id='send' data-a='send' aria-label='Send' title='⌘Enter'>{}</button><button class='send' id='cancel' data-a='stop' title='Stop'>{}</button></div></div>",icon("mic"),icon("up"),icon("stop"));
    let label = match p.access.as_str() {
        "full" if !p.build => tr(en, "Полный доступ · неактивен", "Full access · inactive"),
        "full" => tr(en, "Полный доступ", "Full access"),
        "auto" => tr(en, "Подтверждать за меня", "Approve for me"),
        _ => tr(en, "Запрашивать разрешение", "Ask for approval"),
    };
    h +=
        &format!(
        "<footer>{}{}{}{}<u></u><small class='cut' id='status'>{}</small></footer></div></main>",
        b("files", ".", "folder", "IDE"),
        b("git", "", "git", "Git"),
        pop("access", "shield", label),
        pop("web", "web", if p.web { tr(en,"Веб · вкл.","Web · on") } else { tr(en,"Веб","Web") }),
        e(&st.conn().name)
    );
    if p.classic {
        h = h.replacen("<main>", "<main class='classic'>", 1)
    }
    h += &panel(
        en,
        "limitPanel",
        tr(en, "Лимиты", "Limits"),
        "controls",
        "<div id='limitContent'></div>".into(),
    );
    h += &settings(st);
    h += &access(st);
    h += &engines(st);
    h += &configure(st);
    h += &model(st);
    h += &more(st);
    h += "<dialog id='extra' class='wide'></dialog>";
    h
}
#[allow(dead_code)]
pub fn extra(v: &Value) -> String {
    localized_extra(v, false)
}
pub fn localized_extra(v: &Value, en: bool) -> String {
    let mut h = format!(
        "<div class='heading'><h2>{}</h2><button data-a='close'>{}</button></div>",
        if v["setup"] == true {
            tr(en, "Установка CLI", "CLI setup")
        } else if v["report"].is_string() {
            tr(en, "Диагностика", "Diagnostics")
        } else if v["files"].is_array() {
            tr(en, "Файлы проекта", "Project files")
        } else if v["file"].is_string() {
            tr(en, "Редактор", "Editor")
        } else if v["diff"].is_string() {
            tr(en, "Изменения Git", "Git changes")
        } else if v["groups"].is_array() {
            tr(en, "Импорт чатов", "Import chats")
        } else {
            tr(en, "Изображение", "Image")
        },
        icon("close")
    );
    if v["files"].is_array() || v["file"].is_string() || v["diff"].is_string() {
        h = h.replace("data-a='close'", "data-a='deskClose'");
        h += &format!(
            "<div class='bar'>{}{}</div>",
            b("files", ".", "folder", tr(en, "Файлы", "Files")),
            b("git", "", "git", "Git")
        );
    }
    if let Some(paths) = v["files"].as_array() {
        let parent = Path::new(s(&v["dir"]))
            .parent()
            .and_then(Path::to_str)
            .filter(|x| !x.is_empty())
            .unwrap_or(".");
        h += tr(
            en,
            "<input id='fileFilter' placeholder='Фильтр по имени'><div class='stack'>",
            "<input id='fileFilter' placeholder='Filter by name'><div class='stack'>",
        );
        if v["dir"] != "." {
            h += &b("files", parent, "folder", "..")
        }
        for f in paths {
            let p = s(f);
            let dir = p.ends_with('/');
            h += &b(
                if dir { "files" } else { "open" },
                p.trim_end_matches('/'),
                if dir { "folder" } else { "file" },
                Path::new(p)
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or(p),
            )
        }
        h += "</div>"
    } else if let Some(path) = v["file"].as_str() {
        h+=&text_format!(en,"<small id='editPath'>{}</small><textarea name='edit' id='code' spellcheck='false' autocorrect='off' autocapitalize='off' class='monoText'>{}</textarea><button class='primary' data-a='write' data-name='{}' data-field='edit'>Сохранить</button>","<small id='editPath'>{}</small><textarea name='edit' id='code' spellcheck='false' autocorrect='off' autocapitalize='off' class='monoText'>{}</textarea><button class='primary' data-a='write' data-name='{}' data-field='edit'>Save</button>",e(path),e(s(&v["content"])),e(path));
    } else if let Some(diff) = v["diff"].as_str() {
        h += &b("git", "", "git", tr(en, "Рабочая папка", "Working tree"));
        h += &b("git", "staged", "git", tr(en, "В индексе", "Staged"));
        h += &format!(
            "<pre>{}</pre>",
            if diff.trim().is_empty() {
                tr(en, "Нет изменений", "No changes").into()
            } else {
                e(diff)
            }
        )
    } else if let Some(report) = v["report"].as_str() {
        h += &format!(
            "<pre style='white-space:pre-wrap;overflow-wrap:anywhere;font:inherit'>{}</pre>",
            e(report)
        );
    } else if v["groups"].is_array() {
        h += &b(
            "refreshImports",
            "",
            "clock",
            tr(en, "Обновить все источники", "Refresh all sources"),
        );
        h += tr(en,"<small>Полный поиск включает Claude Code и историю старых версий Чернушки.</small>","<small>A full scan includes Claude Code and history from earlier Chernushka versions.</small>");
        if v["groups"].as_array().unwrap().is_empty() {
            h += tr(en, "Нет доступных сессий", "No sessions available")
        } else {
            h+=tr(en,"<input id='importQuery' placeholder='Название, движок или папка' autofocus><div id='importList'>","<input id='importQuery' placeholder='Title, engine or folder' autofocus><div id='importList'>");
            h += &localized_folders(&v["groups"], "", "", true, en);
            h += "</div>"
        }
    } else if let Some(url) = v["url"].as_str() {
        h += &format!("<img class='photo' src='{}'>", e(url))
    }
    h
}

#[cfg(test)]
mod localization_tests {
    use super::*;
    #[test]
    fn history_selects_exact_turn_and_escapes_prompt() {
        let mut st = Store::default();
        for prompt in ["first", "<button>ТЕСТ</button>"] {
            st.chat().turns.push(Turn {
                prompt: prompt.into(),
                model: "mock".into(),
                ..Default::default()
            });
        }
        let rows = runs(&st, "тест");
        assert!(
            rows.contains("data-index='1'")
                && rows.contains("&lt;button&gt;")
                && !rows.contains("first")
        );
        assert_eq!(runs(&st, "mock").matches("data-a='runAt'").count(), 2);
        let html = screen(&st);
        assert!(html.contains("data-a='copyInstaller'") && html.contains("id='turn-1'"));
    }
    #[test]
    fn english_dialogs_keep_user_content() {
        let mut st = Store::default();
        st.prefs.english = true;
        st.chat().draft = "Настройки · Протокол".into();
        let html = screen(&st);
        for label in [
            "Appearance",
            "My engines",
            "Reasoning effort",
            "Refresh list",
            "Templates and scope",
            "Run history",
            "Настройки · Протокол",
        ] {
            assert!(html.contains(label), "missing {label}");
        }
        let editor = localized_extra(&json!({"file":"Сохранить","content":"Протокол"}), true);
        assert!(editor.contains("Протокол") && editor.contains(">Save</button>"));
    }
}

#[test]
fn palette_tracks_context_and_searches_actions() {
    let mut st = Store::default();
    assert!(!global(&st, "").contains("data-a='git'"));
    st.new_chat("/tmp/demo");
    assert!(global(&st, "ИЗМЕНЕНИЯ").contains("data-a='git'"));
    assert!(!global(&st, "").contains("data-a='export'"));
    st.chat().turns.push(Turn::default());
    assert!(global(&st, "экспорт").contains("data-a='export'"));
    st.prefs.image_mode = true;
    assert!(global(&st, "").contains("data-x='picture'"));
    assert!(!global(&st, "").contains("data-x='models'"));
}
