//! Last observed local Codex quota. No network, authentication files or CLI.
//! Decode only typed token_count metadata, ignoring conversation content.
use super::{fail, home, json, now, Value, R};
use serde::Deserialize;
use std::{
    fs,
    io::{Read, Seek, SeekFrom},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};

#[derive(Deserialize)]
struct Event<'a> {
    timestamp: &'a str,
    #[serde(rename = "type")]
    kind: &'a str,
    #[serde(borrow)]
    payload: Payload<'a>,
}
#[derive(Deserialize)]
struct Payload<'a> {
    #[serde(rename = "type")]
    kind: &'a str,
    rate_limits: Value,
}

fn epoch(s: &str) -> Option<u64> {
    let s = s.strip_suffix('Z').or_else(|| s.strip_suffix("+00:00"))?;
    let (date, time) = s.split_once('T')?;
    let mut fields = date
        .split('-')
        .chain(time.split('.').next()?.split(':'))
        .map(|v| v.parse::<u64>().ok());
    let [y, m, d, h, min, sec] = [
        fields.next()??,
        fields.next()??,
        fields.next()??,
        fields.next()??,
        fields.next()??,
        fields.next()??,
    ];
    if fields.next().is_some()
        || !(1970..=9999).contains(&y)
        || !(1..=12).contains(&m)
        || h >= 24
        || min >= 60
        || sec >= 60
    {
        return None;
    }
    let leap = |y: u64| y / 4 - y / 100 + y / 400;
    let months = [
        31,
        28 + leap(y) - leap(y - 1),
        31,
        30,
        31,
        30,
        31,
        31,
        30,
        31,
        30,
        31,
    ];
    if d == 0 || d > months[m as usize - 1] {
        return None;
    }
    let days = (y - 1970) * 365 + leap(y - 1) - leap(1969)
        + months[..m as usize - 1].iter().sum::<u64>()
        + d
        - 1;
    Some(days * 86400 + h * 3600 + min * 60 + sec)
}

fn window(w: &Value) -> Option<Value> {
    let used = w["used_percent"].as_f64()?;
    let minutes = w["window_minutes"].as_u64()?;
    let reset = w["resets_at"].as_u64()?;
    if !(0.0..=100.0).contains(&used) || minutes == 0 || reset == 0 || reset >= 253402300800 {
        return None;
    }
    let name = match minutes {
        300 => "5 часов".into(),
        10080 => "Неделя".into(),
        n => format!("{n} мин"),
    };
    Some(json!({"name":name,"remaining":100.0-used,"reset":reset}))
}

fn snapshot(row: &[u8]) -> Option<Value> {
    if row.len() > 128 * 1024 || !row.windows(13).any(|b| b == b"\"rate_limits\"") {
        return None;
    }
    let e: Event = serde_json::from_slice(row).ok()?;
    if e.kind != "event_msg" || e.payload.kind != "token_count" {
        return None;
    }
    let limits = e.payload.rate_limits;
    if limits["limit_id"].as_str().is_some_and(|id| id != "codex") {
        return None;
    }
    let windows: Vec<_> = ["primary", "secondary"]
        .iter()
        .filter_map(|&k| window(&limits[k]))
        .collect();
    if windows.is_empty() {
        return None;
    }
    Some(json!({"source":"Codex","windows":windows,"updated":epoch(e.timestamp)?}))
}

fn collect(dir: &Path, depth: usize, files: &mut Vec<(u64, PathBuf)>, budget: &mut usize) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        if *budget == 0 {
            return;
        }
        *budget -= 1;
        let Ok(kind) = entry.file_type() else {
            continue;
        };
        let name = entry.file_name();
        let name = name.to_string_lossy();
        if kind.is_dir() && depth < 3 && name.bytes().all(|b| b.is_ascii_digit()) {
            collect(&entry.path(), depth + 1, files, budget)
        } else if kind.is_file() && name.starts_with("rollout-") && name.ends_with(".jsonl") {
            if let Some(ts) = entry
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            {
                files.push((ts.as_secs(), entry.path()))
            }
        }
    }
}

fn recent(path: &Path) -> R<Option<Value>> {
    let mut file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() {
        return Ok(None);
    }
    const CAP: u64 = 1024 * 1024;
    let offset = meta.len().saturating_sub(CAP);
    file.seek(SeekFrom::Start(offset))?;
    let mut data = Vec::new();
    file.take(CAP).read_to_end(&mut data)?;
    let mut lines = data.split(|b| *b == b'\n');
    if offset > 0 {
        lines.next();
    }
    Ok(lines.rev().find_map(snapshot))
}

fn scan(dir: &Path) -> R<Value> {
    let mut files = vec![];
    let mut budget = 30000;
    collect(dir, 0, &mut files, &mut budget);
    files.sort_unstable_by_key(|x| std::cmp::Reverse(x.0));
    let mut best = None;
    let mut updated = 0;
    for (modified, path) in files.into_iter().take(24) {
        if modified < updated {
            break;
        }
        if let Ok(Some(report)) = recent(&path) {
            let t = report["updated"].as_u64().unwrap_or_default();
            if t > updated && t <= now() + 300 {
                updated = t;
                best = Some(report)
            }
        }
    }
    if let Some(v) = best {
        return Ok(v);
    }
    fail("В недавних локальных сессиях Codex нет данных о лимитах.")
}

pub fn codex() -> R<Value> {
    let root = std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| home().join(".codex"));
    scan(&root.join("sessions"))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn event() -> Value {
        json!({"timestamp":"2024-02-29T00:00:00.123Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"window_minutes":300,"used_percent":12.5,"resets_at":1709187000},"secondary":{"window_minutes":10080,"used_percent":100,"resets_at":1709300000}}}})
    }
    #[test]
    fn limits_are_percent_remaining() {
        let v = snapshot(event().to_string().as_bytes()).unwrap();
        assert_eq!(v["updated"], 1709164800u64);
        assert_eq!(v["windows"][0]["remaining"], 87.5);
        assert_eq!(v["windows"][1]["remaining"], 0.0);
        assert_eq!(v["windows"][1]["name"], "Неделя");
    }
    #[test]
    fn ignores_messages_and_invalid_windows() {
        let mut v = event();
        v["type"] = json!("response_item");
        assert!(snapshot(v.to_string().as_bytes()).is_none());
        assert!(
            window(&json!({"used_percent":101,"window_minutes":300,"resets_at":100000})).is_none()
        );
        assert!(epoch("2023-02-29T12:00:00Z").is_none());
    }
    #[test]
    fn reads_latest_valid_local_event() {
        let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let dir = root.join("2024/02/29");
        fs::create_dir_all(&dir).unwrap();
        let mut newer = event();
        newer["timestamp"] = json!("2024-02-29T00:00:01Z");
        fs::write(
            dir.join("rollout-fake.jsonl"),
            format!("{}\n{}\n{{", event(), newer),
        )
        .unwrap();
        let result = scan(&root);
        let _ = fs::remove_dir_all(&root);
        assert_eq!(result.unwrap()["updated"], 1709164801u64);
    }
}
