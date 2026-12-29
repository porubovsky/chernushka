//! Manual balance refresh only. No polling, disk cache, or key access in supported().
//! https://api-docs.deepseek.com/api/get-user-balance/
//! https://openrouter.ai/docs/api/api-reference/credits/get-remaining-credits
use super::{api, fail, now, Connection, Job, R};
use serde_json::{json, Value};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Provider {
    DeepSeek,
    OpenRouter,
}

impl Provider {
    fn url(self) -> &'static str {
        match self {
            Self::DeepSeek => "https://api.deepseek.com/user/balance",
            Self::OpenRouter => "https://openrouter.ai/api/v1/credits",
        }
    }

    fn from_connection(c: &Connection) -> Option<Self> {
        // Match complete base URLs. Never infer a provider from a display name,
        // model, URL prefix or key prefix. The two CLI bridges have fixed hosts.
        let base = c.url.strip_suffix('/').unwrap_or(&c.url);
        let custom = c.id == "custom" || uuid::Uuid::parse_str(&c.id).is_ok();
        match (c.protocol.as_str(), base) {
            ("ds-claude", "") if c.url.is_empty() && (c.id == "ds-claude" || custom) => {
                Some(Self::DeepSeek)
            }
            ("or-claude", "") if c.url.is_empty() && (c.id == "or-claude" || custom) => {
                Some(Self::OpenRouter)
            }
            (
                "openai" | "anthropic",
                "https://api.deepseek.com"
                | "https://api.deepseek.com/v1"
                | "https://api.deepseek.com/anthropic"
                | "https://api.deepseek.com/anthropic/v1",
            ) if c.id == "deepseek" || custom => Some(Self::DeepSeek),
            (
                "openai" | "anthropic",
                "https://openrouter.ai/api" | "https://openrouter.ai/api/v1",
            ) if c.id == "openrouter" || custom => Some(Self::OpenRouter),
            _ => None,
        }
    }

    fn parse(self, raw: &Value, updated: u64, english: bool) -> R<Value> {
        let invalid = if english {
            "Invalid account balance response"
        } else {
            "Не удалось разобрать баланс аккаунта"
        };
        let (source, balance) = match self {
            Self::DeepSeek => {
                // total_balance already includes top-ups and promotional credits.
                // Keep its source precision and never add amounts across currencies.
                let items = raw["balance_infos"].as_array().ok_or(invalid)?;
                if !(1..=2).contains(&items.len()) {
                    return fail(invalid);
                }
                let mut parts = Vec::new();
                let mut previous = None;
                for item in items {
                    let currency = item["currency"].as_str().ok_or(invalid)?;
                    if !matches!(currency, "USD" | "CNY") || previous == Some(currency) {
                        return fail(invalid);
                    }
                    previous = Some(currency);
                    let amount = item["total_balance"]
                        .as_str()
                        .filter(|s| decimal(s))
                        .ok_or(invalid)?;
                    parts.push(format!("{amount} {currency}"));
                }
                let mut text = parts.join(" · ");
                if raw["is_available"] == false {
                    text.push_str(if english {
                        " · Insufficient funds"
                    } else {
                        " · Недостаточно средств"
                    });
                }
                ("DeepSeek", text)
            }
            Self::OpenRouter => {
                // Account credits differ from /key's optional per-key spending cap.
                let data = &raw["data"];
                let credits = data["total_credits"].as_f64().ok_or(invalid)?;
                let used = data["total_usage"].as_f64().ok_or(invalid)?;
                let remaining = credits - used;
                if !remaining.is_finite() || remaining.abs() > 1e13 {
                    return fail(invalid);
                }
                let rounded = format!("{remaining:.2}");
                let text = match rounded.as_str() {
                    "0.00" if remaining > 0. => "< 0.01 USD".into(),
                    "-0.00" if remaining < 0. => "< 0.00 USD".into(),
                    "-0.00" => "0.00 USD".into(),
                    _ => format!("{rounded} USD"),
                };
                ("OpenRouter", text)
            }
        };
        Ok(json!({"source":source,"balance":balance,"updated":updated,"windows":[]}))
    }
}

fn decimal(amount: &str) -> bool {
    let unsigned = amount.strip_prefix('-').unwrap_or(amount);
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
    amount.len() <= 40
        && match unsigned.split_once('.') {
            Some((whole, fraction)) => digits(whole) && digits(fraction),
            None => digits(unsigned),
        }
}

pub fn supported(c: &Connection) -> bool {
    Provider::from_connection(c).is_some()
}

/// Called from the refresh button's worker. Check the recipient before consulting Keychain.
pub fn fetch(j: &Job) -> R<Value> {
    j.check()?;
    let english = j.p.english;
    let provider = Provider::from_connection(&j.c).ok_or(if english {
        "Balance unavailable for this connection"
    } else {
        "Баланс недоступен для этого подключения"
    })?;
    let key = j.c.key()?;
    if key.is_empty() || !key.bytes().all(|b| b.is_ascii_graphic()) {
        return fail(if english {
            "Check the API key for this connection"
        } else {
            "Проверьте API-ключ подключения"
        });
    }
    // Both endpoints require Bearer auth even for Anthropic-compatible chats.
    // Avoid gateway redirects and make sure no balance response is sent as chat preview.
    let mut request = j.clone();
    request.root = super::data();
    request.c.protocol = "openai".into();
    request.helper = true;
    request.p.timeout = match j.p.timeout {
        0 => 30,
        n => n.min(30),
    };
    let result = api::http(
        &request,
        provider.url(),
        &key,
        None,
        "application/json",
        false,
        "",
    );
    request.check()?;
    let raw = result.map_err(|error| {
        // Keep remote error bodies and credential material out of app history.
        if provider == Provider::OpenRouter
            && error
                .to_string()
                .to_ascii_lowercase()
                .contains("management")
        {
            if english {
                "This OpenRouter key cannot view account credits."
            } else {
                "У этого ключа OpenRouter нет доступа к балансу аккаунта."
            }
        } else if english {
            "Could not refresh the balance. Check the connection and API key permissions."
        } else {
            "Не удалось обновить баланс. Проверьте сеть и права API-ключа."
        }
    })?;
    provider.parse(&raw, now(), english)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn profile(id: &str, protocol: &str, url: &str) -> Connection {
        Connection {
            id: id.into(),
            protocol: protocol.into(),
            url: url.into(),
            ..Default::default()
        }
    }
    #[test]
    fn exact_recipients() {
        for (c, p) in [
            (
                profile(
                    "deepseek",
                    "anthropic",
                    "https://api.deepseek.com/anthropic/v1",
                ),
                Provider::DeepSeek,
            ),
            (
                profile("openrouter", "anthropic", "https://openrouter.ai/api"),
                Provider::OpenRouter,
            ),
            (profile("ds-claude", "ds-claude", ""), Provider::DeepSeek),
            (profile("or-claude", "or-claude", ""), Provider::OpenRouter),
            (
                profile("custom", "openai", "https://openrouter.ai/api/v1/"),
                Provider::OpenRouter,
            ),
        ] {
            assert_eq!(Provider::from_connection(&c), Some(p));
        }
        for c in [
            profile("deepseek", "openai", "https://api.deepseek.com.invalid"),
            profile("deepseek", "openai", "https://api.deepseek.com@localhost"),
            profile("deepseek", "openai", "https://openrouter.ai/api/v1"),
            profile("openrouter", "gateway", "https://openrouter.ai/api"),
            profile("custom", "openai", "https://openrouter.ai/api?x=1"),
            profile("custom", "openai", "http://api.deepseek.com"),
            profile("ds-claude", "ds-claude", "https://example.org"),
        ] {
            assert!(!supported(&c));
        }
    }
    #[test]
    fn currencies_stay_separate() -> R<()> {
        let result = Provider::DeepSeek.parse(
            &json!({"is_available":true,"balance_infos":[
            {"currency":"USD","total_balance":"1.0050","granted_balance":"1.00"},
            {"currency":"CNY","total_balance":"10.00"}]}),
            123,
            false,
        )?;
        assert_eq!(
            result,
            json!({"source":"DeepSeek","balance":"1.0050 USD · 10.00 CNY","updated":123,"windows":[]})
        );
        let empty=Provider::DeepSeek.parse(&json!({"is_available":false,"balance_infos":[{"currency":"USD","total_balance":"0.00"}]}),123,false)?;
        assert_eq!(empty["balance"], "0.00 USD · Недостаточно средств");
        Ok(())
    }
    #[test]
    fn net_credits_not_key_limit() -> R<()> {
        for (a, b, expected) in [
            (100.5, 25.75, "74.75 USD"),
            (0., 2., "-2.00 USD"),
            (0., 0., "0.00 USD"),
            (0.001, 0., "< 0.01 USD"),
            (0.03, 0.02, "0.01 USD"),
            (0., 0.001, "< 0.00 USD"),
        ] {
            let v = Provider::OpenRouter.parse(
                &json!({"data":{"total_credits":a,"total_usage":b,"limit_remaining":40}}),
                120,
                false,
            )?;
            assert_eq!(v["balance"], expected);
        }
        Ok(())
    }
    #[test]
    fn malformed_payload_does_not_show_a_false_zero() {
        for v in [
            json!({"balance_infos":[]}),
            json!({"data":{"total_credits":150}}),
            json!({"error":{"code":403}}),
            json!({"balance_infos":[{"total_balance":"NaN","currency":"USD"}]}),
        ] {
            for p in [Provider::OpenRouter, Provider::DeepSeek] {
                assert!(p.parse(&v, 120, false).is_err());
            }
        }
    }
}
