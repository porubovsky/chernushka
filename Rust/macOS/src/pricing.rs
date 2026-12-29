//! USD per million text tokens, as in 4.2.4 AgentRunner.swift
//! (deepSeekEstimate and AppsGateway.estimate). Never a live billing quote.
use super::{now, Connection, Value};

struct Rates {
    input: f64,
    cache: f64,
    output: f64,
    label: &'static str,
}

fn rates(c: &Connection, at: u64) -> Option<Rates> {
    if c.input_rate != 0. || c.output_rate != 0. || c.cache_rate.is_some() {
        let cache = c.cache_rate.unwrap_or(c.input_rate);
        return [c.input_rate, cache, c.output_rate]
            .iter()
            .all(|v| (0.0..=1e9).contains(v))
            .then_some(Rates {
                input: c.input_rate,
                cache,
                output: c.output_rate,
                label: "Тариф подключения",
            });
    }
    let gateway = c.protocol == "gateway";
    if gateway && c.model == "gemini-3.8-flash" {
        let factor = if at < 1_798_761_600 { 1. } else { 2. };
        return Some(Rates {
            input: 0.75 * factor,
            cache: 0.075 * factor,
            output: 3.75 * factor,
            label: "Gemini · текстовый тариф из 4.2.4",
        });
    }
    let direct = matches!(c.protocol.as_str(), "anthropic" | "openai")
        && matches!(
            c.url.trim_end_matches('/'),
            "https://api.deepseek.com"
                | "https://api.deepseek.com/v1"
                | "https://api.deepseek.com/anthropic"
                | "https://api.deepseek.com/anthropic/v1"
        );
    if !gateway && !direct && c.protocol != "ds-claude" {
        return None;
    }
    let (input, cache, output) = match c.model.as_str() {
        "deepseek-flash" | "deepseek-flash[1m]" => (0.30, 0.006, 1.20),
        "deepseek-v4-pro" | "deepseek-v4-pro[1m]" => (1.32, 0.044, 3.96),
        _ => return None,
    };
    Some(Rates {
        input,
        cache,
        output,
        label: "DeepSeek · пиковый тариф из 4.2.4",
    })
}

pub fn source(c: &Connection) -> Option<&'static str> {
    rates(c, now()).map(|r| r.label)
}

impl Rates {
    fn amount(&self, input: u64, output: u64, cached: u64) -> Option<f64> {
        if input == 0 && output == 0 {
            return None;
        }
        let cached = cached.min(input);
        Some(
            ((input - cached) as f64 * self.input
                + cached as f64 * self.cache
                + output as f64 * self.output)
                / 1e6,
        )
    }
}

/// The API caller already includes cache reads and writes in input.
pub fn estimate(c: &Connection, input: u64, output: u64, cached: u64) -> Option<f64> {
    rates(c, now())?.amount(input, output, cached)
}

/// Claude Code reports fresh input, cache reads and cache writes separately.
pub fn claude(c: &Connection, usage: &Value) -> Option<f64> {
    if c.protocol != "ds-claude" {
        return None;
    }
    let hit = usage["cache_read_input_tokens"]
        .as_u64()
        .unwrap_or_default();
    let write = usage["cache_creation_input_tokens"]
        .as_u64()
        .unwrap_or_default();
    let input = usage["input_tokens"]
        .as_u64()?
        .checked_add(hit)?
        .checked_add(write)?;
    estimate(c, input, usage["output_tokens"].as_u64()?, hit)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn exact_route_and_manual_override() {
        let mut c = Connection {
            model: "deepseek-v4-pro[1m]".into(),
            protocol: "anthropic".into(),
            url: "https://api.deepseek.com/anthropic/v1".into(),
            ..Default::default()
        };
        assert!((estimate(&c, 1_000_000, 1_000_000, 500_000).unwrap() - 4.642).abs() < 1e-10);
        c.url = "https://api.deepseek.com.invalid".into();
        assert_eq!(source(&c), None);
        c.input_rate = 1.;
        c.cache_rate = Some(0.25);
        c.output_rate = 4.;
        assert_eq!(estimate(&c, 10_000, 1_000, 4_000), Some(0.011));
        c.input_rate = f64::INFINITY;
        assert!(source(&c).is_none());
    }
    #[test]
    fn gemini_legacy_cutover() {
        let mut c = Connection {
            protocol: "gateway".into(),
            model: "gemini-3.8-flash".into(),
            ..Default::default()
        };
        for (ts, factor) in [(1_798_761_599, 1.), (1_798_761_600, 2.)] {
            let r = rates(&c, ts).unwrap();
            assert_eq!(r.amount(1_000_000, 1_000_000, 0), Some(4.5 * factor));
            assert_eq!(r.amount(1_000_000, 0, 2_000_000), Some(0.075 * factor));
        }
        c.model.push_str("-low");
        assert!(source(&c).is_none());
    }
    #[test]
    fn claude_usage_requires_both_counters() {
        let c = Connection {
            protocol: "ds-claude".into(),
            model: "deepseek-flash".into(),
            ..Default::default()
        };
        assert!(claude(&c, &json!({"input_tokens":10})).is_none());
        let usage = json!({"input_tokens":500000,"cache_creation_input_tokens":500000,"cache_read_input_tokens":1000000,"output_tokens":1000000});
        assert_eq!(claude(&c, &usage), Some(1.506));
    }
}
