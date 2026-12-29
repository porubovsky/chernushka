//! Keychain metadata only. The old engine accounts come from Providers.swift
//! (Engine.keyName), AgentDesk.swift (imageProvider) and Connections.swift.
//! Do not turn CHERNUSHKA_CUSTOM_KEY into a generic endpoint credential.
use super::Connection;

pub fn legacy_key(c: &Connection) -> Option<(&'static str, &'static str)> {
    if !c.key_service.is_empty()
        || !c.key_account.is_empty()
        || !c.executable.is_empty()
        || !c.device.is_empty()
    {
        return None;
    }
    // Require a known built-in ID *and* its fixed protocol and destination.
    // These are deliberately independent of the editable provider list.
    let account = match (c.id.as_str(), c.protocol.as_str(), c.url.as_str()) {
        ("openai", "openai", "https://api.openai.com/v1") => "CODEX_API_KEY",
        ("google", "openai", "https://generativelanguage.googleapis.com/v1beta/openai") => {
            "GEMINI_API_KEY"
        }
        ("anthropic", "anthropic", "https://api.anthropic.com/v1") => "ANTHROPIC_API_KEY",
        ("deepseek", "anthropic", "https://api.deepseek.com/anthropic/v1") => "DEEPSEEK_API_KEY",
        (
            "openrouter",
            "anthropic",
            "https://openrouter.ai/api" | "https://openrouter.ai/api/v1",
        ) => "OPENROUTER_API_KEY",
        _ => return None,
    };
    Some(("local.antigravity.tasks.api-key", account))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Store;

    #[test]
    fn only_direct_defaults_map_to_old_accounts() {
        let st = Store::default();
        let mut keys: Vec<_> = st
            .connections
            .iter()
            .filter_map(|c| legacy_key(c).map(|k| (c.id.as_str(), k)))
            .collect();
        keys.sort();
        let service = "local.antigravity.tasks.api-key";
        assert_eq!(
            keys,
            [
                ("anthropic", (service, "ANTHROPIC_API_KEY")),
                ("deepseek", (service, "DEEPSEEK_API_KEY")),
                ("google", (service, "GEMINI_API_KEY")),
                ("openai", (service, "CODEX_API_KEY")),
                ("openrouter", (service, "OPENROUTER_API_KEY")),
            ]
        );
    }

    #[test]
    fn refuse_retargeted_or_linked_profiles() {
        let st = Store::default();
        for c in st.connections.iter().filter(|c| legacy_key(c).is_some()) {
            for (field, value) in [
                ("id", "custom"),
                ("protocol", "gateway"),
                ("executable", "/tmp/fake"),
                ("baseURL", "https://api.deepseek.com.invalid/anthropic/v1"),
                ("baseURL", "https://api.openai.com/v1?redirect=test"),
                ("baseURL", "https://api.openai.com@localhost/v1"),
                ("device", "other"),
                ("key_account", "old"),
                ("key_service", "old"),
            ] {
                let mut v = serde_json::json!(c);
                v[field] = value.into();
                let changed = serde_json::from_value(v).unwrap();
                assert!(legacy_key(&changed).is_none(), "{field}");
            }
        }
    }
}
