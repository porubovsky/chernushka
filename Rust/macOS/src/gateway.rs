use super::*;
#[derive(Debug)]
pub struct Region;
impl std::fmt::Display for Region {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Gemini API недоступен в текущем регионе")
    }
}
impl std::error::Error for Region {}
pub fn regional(message: &str) -> bool {
    let msg = message.to_ascii_lowercase();
    msg.contains("user location is not supported for the api use")
        || msg.contains("not currently available in your location")
}
pub fn ready(c: &Connection) -> bool {
    c.protocol == "gateway"
        && c.enabled()
        && !c.model.trim().is_empty()
        && c.url
            .strip_prefix("https://script.google.com/macros/s/")
            .and_then(|u| u.strip_suffix("/exec"))
            .is_some_and(|id| {
                !id.is_empty()
                    && id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
            })
}
pub fn target(st: &Store) -> Option<Connection> {
    let c = st.conn();
    if c.protocol != "agy" || !c.use_key || st.prefs.team_on || st.prefs.image_mode {
        return None;
    }
    st.connections
        .iter()
        .find(|x| x.id == c.fallback && ready(x))
        .cloned()
}
pub fn run(
    j: Job,
    chat: &Chat,
    helpers: Vec<Connection>,
    text: &str,
    dest: Option<Connection>,
) -> R<Turn> {
    let Some(c) = dest else {
        return j.run(chat, helpers, text);
    };
    let err = match j.run(chat, helpers, text) {
        Err(e) if e.is::<Region>() => e,
        other => return other,
    };
    j.check()?;
    let question=format!("Gemini API отклонил регион. Повторить текущий запрос через {} ({})?\n{}\n\nШлюз и провайдер получат текст запроса с шаблоном, без истории CLI. Файлы, команды и веб отключены. Возможна отдельная оплата. Проверьте условия сервиса.",c.name,c.model,c.url);
    if !j.confirm(&question)? {
        return Err(err);
    }
    let mut retry = j;
    retry.c = c;
    retry.p.files = false;
    retry.p.web = false;
    retry.p.macax = false;
    retry.p.access = "ask".into();
    retry.p.team_on = false;
    retry.p.auto_team = false;
    retry.progress("Повтор через Gateway без истории и инструментов");
    let mut result = retry
        .run(&Chat::default(), vec![], text)
        .map_err(|e| format!("Gateway · {e}"))?;
    result.log.insert(
        0,
        "Региональный отказ Antigravity · подтверждён повтор через Gateway".into(),
    );
    Ok(result)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn explicit_only() {
        let mut st = Store::default();
        st.activate("agy").unwrap();
        let g = st
            .connections
            .iter_mut()
            .find(|c| c.id == "gateway")
            .unwrap();
        g.visible = Some(true);
        g.model = "gemini-test".into();
        g.url = "https://script.google.com/macros/s/ABC_123/exec".into();
        assert!(target(&st).is_none());
        let a = st.connections.iter_mut().find(|c| c.id == "agy").unwrap();
        a.fallback = "gateway".into();
        a.use_key = true;
        assert!(target(&st).is_some());
        st.prefs.team_on = true;
        assert!(target(&st).is_none());
        st.prefs.team_on = false;
        st.connections
            .iter_mut()
            .find(|c| c.id == "gateway")
            .unwrap()
            .url
            .push_str("?more");
        assert!(target(&st).is_none());
        assert!(!regional("permission denied"));
    }
}

pub fn catalog(j: &Job) -> R<Value> {
    let key = j.c.key()?;
    let data = api::request(j, &key, None)?;
    let mut models: Vec<_> = data["models"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|v| v.as_str().or_else(|| v["id"].as_str()))
        .filter(|m| !m.is_empty() && m.len() <= 256 && !m.chars().any(char::is_control))
        .collect();
    models.sort_unstable();
    models.dedup();
    let partial = data["warnings"].as_array().is_some_and(|v| !v.is_empty());
    if models.is_empty() {
        return fail(if partial {
            "Gateway не загрузил каталог. Проверьте доступность провайдера."
        } else {
            "Каталог Gateway пуст"
        });
    }
    Ok(json!({"models":models,"partial":partial,"provider":j.c.id}))
}
