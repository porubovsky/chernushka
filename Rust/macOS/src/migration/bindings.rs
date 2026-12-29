//! Resolve only registry-owned service/account pairs. Never use a service or
//! account supplied by a row, and never query the Keychain during discovery.
use super::*;

pub fn can_bind(c: &Connection) -> bool {
    uuid::Uuid::parse_str(&c.id).is_ok_and(|id| id.get_version_num() == 8)
        && matches!(c.protocol.as_str(), "openai" | "anthropic" | "gateway")
        && c.use_key
        && !c.linked()
        && c.executable.is_empty()
}

pub fn binding(c: &Connection) -> R<(String, String)> {
    lookup(c, &home().join("Library/Application Support"))
}

fn lookup(c: &Connection, base: &Path) -> R<(String, String)> {
    if !can_bind(c) {
        return fail("Выберите перенесённое API-подключение без привязки");
    }
    let mut found = None;
    for (folder, service) in [
        ("Chernushka", "local.antigravity.tasks.connection"),
        ("Chernushka RS", "local.chernushka.rs.connection"),
    ] {
        let Some(rows) = load(&base.join(folder))? else {
            continue;
        };
        let mut ids = HashSet::new();
        for row in rows {
            if !ids.insert(row.id.clone()) {
                return fail("В старом реестре повторяется ID подключения");
            }
            if row.auth != "key" || row.enabled == Some(false) {
                continue;
            }
            // UUIDs identify user-created API profiles. The two native legacy
            // IDs convertible to direct API routes have fixed destinations.
            match row.id.as_str() {
                "legacy-DEEPSEEK_API_KEY"
                    if row.protocol == "native" && row.provider == "DeepSeek" => {}
                "legacy-OPENROUTER_API_KEY"
                    if row.protocol == "anthropic"
                        && row.provider == "openrouter"
                        && matches!(
                            row.url.as_str(),
                            "https://openrouter.ai/api" | "https://openrouter.ai/api/v1"
                        ) => {}
                s if uuid::Uuid::parse_str(s).is_ok() && row.protocol != "native" => {}
                _ => continue,
            }
            let account = row.id.clone();
            let Some(original) = convert(row) else {
                continue;
            };
            if original.id != c.id
                || original.url != c.url
                || original.protocol != c.protocol
                || original.device != c.device
            {
                continue;
            }
            if found.is_some() {
                return fail(
                    "Профиль найден в двух реестрах. Выберите запись Связки ключей вручную.",
                );
            }
            found = Some((service.to_owned(), account))
        }
    }
    found.ok_or_else(||"Не найдено активное подключение с тем же ID, адресом и протоколом. Проверьте старый реестр.".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::Fixture;
    use serde_json::json;
    #[test]
    fn exact_registry_metadata_only() -> R<()> {
        let tmp = Fixture::create();
        let account = "E5538620-272D-4D26-ACA2-0146504C6F21";
        let record = json!({"id":account,"provider":"custom","protocol":"openai","baseURL":"https://example.org/v1","auth":"key","title":"Test","key_service":"ignore","key_account":"ignore"});
        let mut c = convert(serde_json::from_value(record.clone())?).unwrap();
        let data = json!({"version":2,"connections":[record]}).to_string();
        let rs = tmp.0.join("Chernushka RS");
        fs::create_dir(&rs)?;
        fs::write(rs.join("connections.json"), &data)?;
        assert_eq!(
            lookup(&c, &tmp.0)?,
            ("local.chernushka.rs.connection".into(), account.into())
        );
        c.url.push_str("/other");
        assert!(lookup(&c, &tmp.0).is_err());
        c.url = "https://example.org/v1".into();
        let other = tmp.0.join("Chernushka");
        fs::create_dir(&other)?;
        fs::write(other.join("connections.json"), &data)?;
        assert!(lookup(&c, &tmp.0).is_err());
        Ok(())
    }
    #[test]
    fn native_legacy_key_is_bound_to_provider() -> R<()> {
        let tmp = Fixture::create();
        let dir = tmp.0.join("Chernushka");
        fs::create_dir(&dir)?;
        let mut record = json!({"id":"legacy-DEEPSEEK_API_KEY","provider":"DeepSeek","protocol":"native","baseURL":"","auth":"key","title":"DeepSeek"});
        for state in 0..3 {
            if state == 1 {
                record["enabled"] = json!(false)
            }
            if state == 2 {
                record["enabled"] = json!(true);
                record["provider"] = json!("OpenRouter")
            }
            let c = convert(serde_json::from_value(record.clone())?).unwrap();
            fs::write(
                dir.join("connections.json"),
                json!({"version":2,"connections":[record]}).to_string(),
            )?;
            assert_eq!(lookup(&c, &tmp.0).is_ok(), state == 0)
        }
        Ok(())
    }
}
