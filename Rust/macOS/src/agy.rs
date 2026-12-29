//! Antigravity CLI account usage and exact model selectors.
use super::*;

pub fn supported(c: &Connection) -> bool {
    c.protocol == "agy" && !c.use_key
}

pub fn fetch(j: &Job) -> R<Value> {
    if !supported(&j.c) || !diagnostics::installed(&j.c) {
        return fail("Проверьте установку Antigravity CLI");
    }
    let mut cmd = command(
        if j.c.executable.is_empty() {
            "agy"
        } else {
            &j.c.executable
        },
        &j.root,
    );
    cmd.args(["--settings", r#"{"modelProvider":""}"#, "usage", "--json"]);
    let text = capture(j, cmd, 1 << 20)
        .map_err(|_| "Не удалось получить лимиты. Проверьте вход в Antigravity.")?;
    parse(&serde_json::from_str(&text).map_err(|_| "Antigravity не вернул данные JSON")?)
}
fn parse(v: &Value) -> R<Value> {
    let mut windows = vec![];
    let mut buckets: Vec<_> = v["rateLimitsByLimitId"]
        .as_object()
        .into_iter()
        .flatten()
        .map(|(k, v)| (k.as_str(), v))
        .collect();
    if buckets.is_empty() {
        buckets.push(("", v.get("rateLimits").unwrap_or(v)))
    }
    for (key, bucket) in buckets.into_iter().take(32) {
        for field in ["primary", "secondary"] {
            let w = &bucket[field];
            let Some(used) = w["usedPercent"]
                .as_f64()
                .filter(|n| (0.0..=100.0).contains(n))
            else {
                continue;
            };
            let label = match w["windowDurationMins"].as_u64() {
                Some(300) => "5 часов".into(),
                Some(10080) => "Неделя".into(),
                Some(n) => format!("{n} мин"),
                None if field == "primary" => "Основной".into(),
                None => "Дополнительный".into(),
            };
            let name = if key.is_empty() {
                label
            } else {
                format!("{} · {label}", short(key, 50))
            };
            let reset = w["resetsAt"]
                .as_u64()
                .filter(|t| (1..253402300800).contains(t));
            windows.push(json!({"name":name,"remaining":100.-used,"reset":reset}));
        }
    }
    let blocked = v["ordinaryUsageAllowed"] == false;
    if windows.is_empty() && !blocked {
        return fail("Antigravity не сообщил остаток лимита");
    }
    Ok(json!({"updated":now(),"windows":windows,"blocked":blocked}))
}

const LEVELS: [&str; 7] = ["none", "minimal", "low", "medium", "high", "xhigh", "max"];
const FLASH: &str = "gemini-3.8-flash-low\tGemini 3.8 Flash (Low)";

struct Variant<'a> {
    id: &'a str,
    family: &'a str,
    effort: &'static str,
}

fn unmark(label: &str) -> &str {
    let label = label.trim();
    ["- ", "* ", "• "]
        .iter()
        .find_map(|p| label.strip_prefix(*p))
        .unwrap_or(label)
        .trim()
}

fn split(label: &str) -> (&str, &'static str) {
    let pair = label
        .strip_suffix(')')
        .and_then(|v| v.rsplit_once(" ("))
        .or_else(|| label.rsplit_once('-'));
    if let Some((name, level)) = pair {
        if let Some(e) = LEVELS.into_iter().find(|e| level.eq_ignore_ascii_case(e)) {
            return (name.trim(), e);
        }
    }
    (label, "")
}
fn key(name: &str) -> String {
    name.to_ascii_lowercase().replace(' ', "-")
}

fn variant(line: &str) -> Option<Variant<'_>> {
    let line = unmark(line);
    let (id, desc) = line.split_once('\t').unwrap_or((line, line));
    let id = id.trim();
    let desc = unmark(desc);
    if [id, desc].into_iter().any(|v| {
        v.is_empty()
            || v.len() > 256
            || v.starts_with('-')
            || v.contains('|')
            || v.chars().any(char::is_control)
    }) {
        return None;
    }
    let (family, effort) = split(desc);
    let (base, level) = split(id);
    if family.is_empty() || key(family) == "gemini-4-argon" || key(base) == "gemini-4-argon" {
        return None;
    }
    Some(Variant {
        id,
        family,
        effort: if effort.is_empty() { level } else { effort },
    })
}

// Preserve ID and label together in the existing profile. Older profiles
// contain only selectors, e.g. gemini-3.8-flash-low or Gemini Pro (High).
pub fn catalog(raw: &str) -> R<Vec<String>> {
    let mut models = vec![];
    let mut seen = std::collections::HashSet::new();
    for line in raw.lines() {
        let Some(v) = variant(line) else { continue };
        if !line.contains('\t')
            && v.effort.is_empty()
            && !["gemini ", "gemini-", "claude ", "claude-", "gpt-"]
                .iter()
                .any(|k| v.id.to_ascii_lowercase().starts_with(k))
        {
            continue;
        }
        if seen.insert(v.id) {
            models.push(unmark(line).to_string())
        }
        if models.len() == 512 {
            break;
        }
    }
    if models.is_empty() {
        return fail("Antigravity не вернул список моделей");
    }
    Ok(models)
}
fn variants(c: &Connection) -> impl Iterator<Item = Variant<'_>> {
    c.models
        .iter()
        .map(String::as_str)
        .chain(c.models.is_empty().then_some(FLASH))
        .filter_map(variant)
}
pub fn selectors(c: &Connection) -> Vec<String> {
    variants(c).map(|v| v.id.to_string()).collect()
}
pub fn families(c: &Connection) -> Vec<(String, Vec<String>)> {
    let mut result: Vec<(String, Vec<String>)> = vec![];
    let mut indices = std::collections::HashMap::new();
    for v in variants(c) {
        let index = *indices.entry(key(v.family)).or_insert_with(|| {
            result.push((v.family.to_owned(), vec![]));
            result.len() - 1
        });
        let efforts = &mut result[index].1;
        if !v.effort.is_empty() && !efforts.iter().any(|s| s == v.effort) {
            efforts.push(v.effort.to_owned())
        }
    }
    for (_, efforts) in &mut result {
        efforts.sort_by_key(|s| LEVELS.iter().position(|v| *v == s.as_str()));
    }
    result
}
fn choose<'a>(c: &'a Connection, model: &str, effort: &str) -> Option<Variant<'a>> {
    if model.is_empty() {
        return None;
    }
    let family = key(model);
    variants(c)
        .filter_map(|v| {
            let exact = v.id.eq_ignore_ascii_case(model);
            if !exact && key(v.family) != family {
                return None;
            }
            let rank = if exact && !v.effort.is_empty() {
                0
            } else if v.effort.eq_ignore_ascii_case(effort) {
                1
            } else if v.effort == "low" {
                2
            } else {
                3
            };
            Some((rank, v))
        })
        .min_by_key(|(rank, _)| *rank)
        .map(|(_, v)| v)
}
pub fn selection(c: &Connection, model: &str, effort: &str) -> (String, String) {
    choose(c, model, effort)
        .map(|v| (v.family.to_owned(), v.effort.to_owned()))
        .unwrap_or_else(|| (model.to_owned(), String::new()))
}
pub fn resolve(c: &Connection) -> String {
    choose(c, &c.model, &c.effort)
        .map(|v| v.id.to_owned())
        .unwrap_or_else(|| c.model.clone())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn usage_groups_and_missing_reset() -> R<()> {
        let result = parse(
            &json!({"rateLimitsByLimitId":{"flash":{"primary":{"usedPercent":26.5,"windowDurationMins":300},"secondary":{"usedPercent":-1}}},"ordinaryUsageAllowed":false}),
        )?;
        assert_eq!(
            result["windows"],
            json!([{"name":"flash · 5 часов","remaining":73.5,"reset":null}])
        );
        assert_eq!(result["blocked"], true);
        assert!(parse(&json!({"primary":{"usedPercent":true}})).is_err());
        Ok(())
    }
    #[test]
    fn catalog_grouping_and_exact_selectors() -> R<()> {
        let models=catalog("Available models:\nfast\tGemini Flash (High)\nflash-low\tGemini Flash (Low)\n • Gemini Pro (High)\nflash-low\tGemini Flash (Low)\n--help\tGemini\ngemini-4-argon-high\nmalformed\textra\tcolumn")?;
        let mut c = Connection {
            models,
            model: "gemini-flash".into(),
            effort: "high".into(),
            ..Default::default()
        };
        assert_eq!(selectors(&c), ["fast", "flash-low", "Gemini Pro (High)"]);
        assert_eq!(
            families(&c),
            vec![
                ("Gemini Flash".into(), vec!["low".into(), "high".into()]),
                ("Gemini Pro".into(), vec!["high".into()])
            ]
        );
        assert_eq!(resolve(&c), "fast");
        c.effort = "max".into();
        assert_eq!(resolve(&c), "flash-low");
        assert_eq!(
            selection(&c, "fast", "low"),
            ("Gemini Flash".into(), "high".into())
        );
        c.model = "custom-unlisted".into();
        assert_eq!(resolve(&c), "custom-unlisted");
        Ok(())
    }
    #[test]
    fn legacy_ids_and_empty_cache() {
        let mut c = Connection {
            model: "Gemini 3.8 Flash".into(),
            ..Default::default()
        };
        assert_eq!(resolve(&c), "gemini-3.8-flash-low");
        c.models = vec![
            "gemini-3.8-flash-xhigh".into(),
            "gemini-3.8-flash-medium".into(),
        ];
        c.effort = "medium".into();
        assert_eq!(resolve(&c), "gemini-3.8-flash-medium");
        c.model = "gemini-3.8-flash-xhigh".into();
        assert_eq!(resolve(&c), "gemini-3.8-flash-xhigh");
        assert!(catalog("gemini-4-argon-low\n--model\tGemini Pro (High)").is_err());
    }
}

#[derive(Default, Debug, Clone)]
pub struct Grants {
    pub commands: Vec<String>,
    pub folders: Vec<PathBuf>,
}
impl Grants {
    pub fn parse(raw: &str) -> R<Vec<String>> {
        let mut result = vec![];
        for line in raw.lines().map(str::trim).filter(|s| !s.is_empty()) {
            if line.chars().count() > 240
                || !line
                    .chars()
                    .all(|c| c.is_alphanumeric() || " _./-".contains(c))
                || line.split_whitespace().count() < 2
                || line.starts_with('-')
            {
                return fail("Нужны команда и аргументы. Допустимы буквы, цифры, пробелы и _./-");
            }
            if !result.iter().any(|s| s == line) {
                result.push(line.to_owned())
            }
            if result.len() > 20 {
                return fail("До 20 команд");
            }
        }
        Ok(result)
    }
    pub fn apply(&self, cmd: &mut Command, settings: &mut Value, full: bool) -> R<()> {
        if !self.commands.is_empty() {
            settings["permissions"] = json!({"allow":self.commands.iter().map(|line|format!("command({line})")).collect::<Vec<_>>()});
        }
        if !full {
            for folder in &self.folders {
                if folder.parent().is_none()
                    || !folder.is_dir()
                    || folder.canonicalize()? != *folder
                {
                    return fail("Папка доступа изменилась. Выберите её заново");
                }
                cmd.arg("--add-dir").arg(folder);
            }
        }
        Ok(())
    }
}
