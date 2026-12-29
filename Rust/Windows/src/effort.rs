//! Normalize Codex and OpenAI-compatible model catalogs.
//! Only selectors and level names enter the saved profile.
use super::*;

const LEVELS: [&str; 7] = ["none", "minimal", "low", "medium", "high", "xhigh", "max"];
pub type Catalog = (Vec<String>, HashMap<String, Vec<String>>);

// Keep display names out of saved profiles and CLI/API selectors.
pub fn label(level: &str, en: bool) -> &str {
    let (ru, english) = match level {
        "none" => ("Без размышлений", "None"),
        "minimal" => ("Минимальный", "Minimal"),
        "low" => ("Низкий", "Low"),
        "medium" => ("Средний", "Medium"),
        "high" => ("Высокий", "High"),
        "xhigh" => ("Очень высокий", "Extra high"),
        "max" => ("Максимальный", "Maximum"),
        other => return other,
    };
    if en {
        english
    } else {
        ru
    }
}

pub fn labels(en: bool) -> Value {
    let mut names = json!({});
    for level in LEVELS {
        names[level] = label(level, en).into();
    }
    names
}

pub fn levels(c: &Connection, model: &str) -> Vec<&'static str> {
    let reported = match c.protocol.as_str() {
        "codex" | "openai" => c.efforts.get(model),
        "claude" => return vec!["low", "medium", "high"],
        _ => return vec![],
    };
    LEVELS
        .into_iter()
        .filter(|l| reported.is_none_or(|ls| ls.iter().any(|v| v.as_str() == *l)))
        .collect()
}
pub fn select(c: &Connection, model: &str, requested: &str) -> String {
    if levels(c, model).contains(&requested) {
        requested.to_string()
    } else {
        String::new()
    }
}
fn supported(row: &Value) -> Option<Vec<String>> {
    let entries = [
        "supported_reasoning_levels",
        "supported_reasoning_efforts",
        "supportedReasoningEfforts",
        "supportedReasoningLevels",
    ]
    .into_iter()
    .find_map(|k| row[k].as_array())?;
    let mut result = vec![];
    for level in LEVELS {
        if entries.iter().any(|v| {
            v.as_str()
                .or_else(|| v["effort"].as_str())
                .or_else(|| v["reasoning_effort"].as_str())
                .or_else(|| v["reasoningEffort"].as_str())
                == Some(level)
        }) {
            result.push(level.to_string());
        }
    }
    Some(result)
}
/// An absent parameter list does not imply a lack of support. Custom servers
/// often return just the model ID. An explicit exclusion clears stale choices.
pub fn reported(v: &Value) -> HashMap<String, Vec<String>> {
    let mut map = HashMap::new();
    for row in v["data"]
        .as_array()
        .or_else(|| v["models"].as_array())
        .into_iter()
        .flatten()
    {
        let Some(id) = row["id"].as_str().or_else(|| row["slug"].as_str()) else {
            continue;
        };
        if !valid_id(id) {
            continue;
        }
        let values = supported(row).or_else(|| {
            let keys = row["supported_parameters"].as_array()?;
            if keys
                .iter()
                .all(|k| k.is_string() && k != "reasoning_effort")
            {
                Some(vec![])
            } else {
                None
            }
        });
        if let Some(values) = values {
            map.insert(id.to_owned(), values);
        }
    }
    map
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 256
        && !id.starts_with('-')
        && !id.contains('|')
        && !id.chars().any(|ch| ch.is_control() || ch.is_whitespace())
}

pub fn parse(v: &Value) -> R<Catalog> {
    let rows = v["models"]
        .as_array()
        .or_else(|| v["data"].as_array())
        .or_else(|| v.as_array())
        .ok_or("Неизвестный формат каталога Codex")?;
    let mut names = vec![];
    let mut efforts = HashMap::new();
    for row in rows {
        if row["hidden"] == true || matches!(row["visibility"].as_str(), Some("hide" | "hidden")) {
            continue;
        }
        let Some(id) = row
            .as_str()
            .or_else(|| row["slug"].as_str())
            .or_else(|| row["model"].as_str())
            .or_else(|| row["id"].as_str())
        else {
            continue;
        };
        if !valid_id(id) {
            continue;
        }
        names.push(id.to_string());
        if let Some(levels) = supported(row) {
            if row["is_default"] == true || row["isDefault"] == true {
                efforts.insert(String::new(), levels.clone());
            }
            efforts.insert(id.to_string(), levels);
        }
    }
    names.sort();
    names.dedup();
    if names.is_empty() {
        return fail("В каталоге Codex нет доступных моделей");
    }
    Ok((names, efforts))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn api_catalog_distinguishes_optional_and_unsupported_parameters() {
        let c = Connection {
            protocol: "openai".into(),
            efforts: reported(&json!({"data":[
                {"id":"legacy"},
                {"id":"free","supported_parameters":["reasoning_effort","top_p"]},
                {"id":"fixed","supported_parameters":["temperature"]},
                {"slug":"limited","supported_reasoning_efforts":["high","low","bogus","high"]},
                {"id":"unknown","supportedReasoningLevels":[]},
                {"id":"bad|route","supported_parameters":[]},
                "simple"
            ]})),
            ..Default::default()
        };
        assert_eq!(c.efforts.len(), 3);
        for id in ["legacy", "free", "simple", "custom"] {
            assert_eq!(levels(&c, id), LEVELS);
        }
        assert_eq!(levels(&c, "limited"), ["low", "high"]);
        assert_eq!(select(&c, "limited", "max"), "");
        assert_eq!(select(&c, "limited", "high"), "high");
        assert!(levels(&c, "fixed").is_empty());
        assert!(levels(&c, "unknown").is_empty());
    }
    #[test]
    fn claude_uses_conservative_options_and_other_routes_omit_stale_flags() {
        let mut c = Connection {
            protocol: "claude".into(),
            ..Default::default()
        };
        assert_eq!(levels(&c, "sonnet"), ["low", "medium", "high"]);
        assert_eq!(select(&c, "opus", "xhigh"), "");
        assert_eq!(select(&c, "opus", "medium"), "medium");
        for protocol in ["ds-claude", "or-claude", "anthropic", "gateway"] {
            c.protocol = protocol.into();
            assert_eq!(select(&c, "model", "high"), "");
        }
    }
    #[test]
    fn localized_choices_keep_machine_values() {
        let ru = labels(false);
        let en = labels(true);
        for level in LEVELS {
            assert_ne!(ru[level], en[level]);
            assert_eq!(ru[level], label(level, false));
            assert_eq!(en[level], label(level, true));
        }
        assert_eq!(ru["high"], "Высокий");
        assert_eq!(label("custom", false), "custom");
    }
    #[test]
    fn cache_filters_hidden_and_normalizes_levels() -> R<()> {
        let (names, efforts) = parse(&json!({"models":[
            {"slug":"test","supported_reasoning_levels":[{"effort":"high","description":"High"},{"effort":"low"},"high","--unknown"]},
            {"slug":"private","visibility":"hide"},{"slug":"--option"},{"slug":"bad|route"},"test"
        ]}))?;
        assert_eq!(names, ["test"]);
        let c = Connection {
            protocol: "codex".into(),
            efforts,
            ..Default::default()
        };
        assert_eq!(levels(&c, "test"), ["low", "high"]);
        assert_eq!(select(&c, "test", "medium"), "");
        assert_eq!(select(&c, "test", "high"), "high");
        Ok(())
    }
    #[test]
    fn absent_metadata_differs_from_empty_metadata() -> R<()> {
        let (_, efforts) = parse(&json!({"data":[
            {"model":"default","isDefault":true,"supportedReasoningEfforts":[{"reasoningEffort":"medium"}]},
            {"model":"fixed","supportedReasoningEfforts":[]},{"model":"old"},{"model":"hidden","hidden":true}
        ]}))?;
        let c = Connection {
            protocol: "codex".into(),
            efforts,
            ..Default::default()
        };
        assert_eq!(levels(&c, ""), ["medium"]);
        assert_eq!(levels(&c, "old"), LEVELS);
        assert_eq!(levels(&c, "custom"), LEVELS);
        assert!(levels(&c, "fixed").is_empty());
        assert!(parse(&json!({"models":[{"slug":"x","hidden":true}]})).is_err());
        Ok(())
    }
}
