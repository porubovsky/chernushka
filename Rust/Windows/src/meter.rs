use super::*;
use ui::e;

pub fn claude(v: &Value) -> Option<Value> {
    let info = &v["rate_limit_info"];
    let reset = info["resetsAt"].as_u64()?;
    if reset <= now() || reset > 253402300799 {
        return None;
    }
    let name = match s(&info["rateLimitType"]) {
        "five_hour" => "5 часов",
        "seven_day" => "Неделя",
        _ => "Claude Code",
    };
    let remaining = info["utilization"]
        .as_f64()
        .filter(|n| (0.0..=1.0).contains(n))
        .map(|n| (1. - n) * 100.);
    let status = match s(&info["status"]) {
        "rejected" => "Лимит исчерпан",
        "allowed_warning" => "Близко к лимиту",
        "allowed" => "Доступно",
        _ => "",
    };
    if remaining.is_none() && status.is_empty() {
        return None;
    }
    Some(
        json!({"source":"Claude Code","updated":now(),"windows":[{"name":name,"remaining":remaining,"status":status,"reset":reset}]}),
    )
}
fn local(c: &Connection) -> bool {
    c.protocol == "codex" && !c.use_key
}
fn meter(c: &Connection, v: &Value, loading: bool, en: bool) -> Value {
    let tr = |ru: &'static str, us: &'static str| if en { us } else { ru };
    let label = |s: &str| {
        if en {
            match s {
                "5 часов" => "5 hours".to_string(),
                "Неделя" => "Week".to_string(),
                "Аккаунт CLI" => "CLI account".to_string(),
                "Связка ключей" => "Keychain".to_string(),
                "API-ключ" => "API key".to_string(),
                "Доступно" => "Available".to_string(),
                "Лимит исчерпан" => "Limit reached".to_string(),
                "Близко к лимиту" => "Near limit".to_string(),
                _ => e(s),
            }
        } else {
            e(s)
        }
    };
    let mut least: Option<f64> = None;
    let mut panel = format!("<b class='cut'>{} · {}</b>", e(&c.name), label(c.source()));
    let windows = v["windows"].as_array();
    for row in windows.into_iter().flatten() {
        let reset = row["reset"].as_u64().unwrap_or(0);
        let expired = reset != 0 && reset <= now();
        let pct = row["remaining"]
            .as_f64()
            .filter(|p| (0.0..=100.0).contains(p));
        let remaining = if expired {
            tr("Данные устарели", "Out of date").into()
        } else if let Some(p) = pct {
            least = Some(least.map_or(p, |old| old.min(p)));
            format!("{} {p:.0}%", tr("Осталось", "Remaining"))
        } else {
            label(s(&row["status"]))
        };
        panel += &format!(
            "<section><div class='stats'><span>{}</span><b>{remaining}</b></div>",
            label(s(&row["name"]))
        );
        if let Some(p) = pct.filter(|_| !expired) {
            panel += &format!("<div class='gauge'><div style='width:{p:.1}%'></div></div>")
        }
        if reset != 0 {
            panel += &format!(
                "<small>{} · <time data-epoch='{reset}'></time></small>",
                tr("Сброс", "Reset")
            );
        }
        panel += "</section>";
    }
    if let Some(amount) = v["balance"].as_str() {
        panel += &format!("<div class='balance'>{}</div>", e(amount))
    }
    if let Some(at) = v["updated"].as_u64() {
        panel += &format!(
            "<p class='hint'>{} <time data-epoch='{at}'></time></p>",
            tr("Данные на", "Updated")
        );
    }
    if v["blocked"] == true {
        panel += tr(
            "<p>Обычные запросы недоступны</p>",
            "<p>Regular requests are unavailable</p>",
        );
        least = None;
    }
    let network = balances::supported(c);
    let hint = if loading {
        tr("Обновляю…", "Updating…")
    } else if let Some(err) = v["error"].as_str() {
        err
    } else if local(c) {
        tr("Последняя локальная сессия Codex. После смены аккаунта данные могут относиться к предыдущему входу.","Latest local Codex session. After switching accounts this may reflect the previous account.")
    } else if agy::supported(c) {
        tr(
            "Лимиты аккаунта Antigravity запрашиваются через CLI по кнопке.",
            "Refresh to request account limits from the Antigravity CLI.",
        )
    } else if network {
        tr(
            "Баланс запрашивается у провайдера по кнопке. Доступ зависит от прав ключа.",
            "Refresh to request the balance. Access depends on API key permissions.",
        )
    } else if c.protocol == "claude" && !c.use_key {
        tr(
            "Данные появятся, когда Claude Code сообщит лимит при выполнении запроса.",
            "Usage appears when Claude Code reports a limit during a request.",
        )
    } else {
        tr(
            "Движок не сообщает остаток лимита для этого подключения.",
            "This engine does not report remaining usage for this connection.",
        )
    };
    panel += &format!("<p class='hint'>{}</p>", e(hint));
    if (network || local(c) || agy::supported(c)) && !loading {
        panel += &format!(
            "<button data-a='refreshLimits'>{}</button>",
            if network {
                tr("Обновить баланс", "Refresh balance")
            } else {
                tr("Обновить", "Refresh")
            }
        );
    }
    panel += tr(
        "<button data-a='show' data-x='engines'>Мои движки</button>",
        "<button data-a='show' data-x='engines'>My engines</button>",
    );
    let val = least.unwrap_or_default();
    let tail = least.map(|x| format!("{x:.0}%")).unwrap_or_else(|| {
        if loading {
            "…"
        } else if v["balance"].is_string() {
            tr("Баланс", "Balance")
        } else {
            ""
        }
        .into()
    });
    let color = if least.is_some_and(|x| x <= 15.) {
        "var(--red)"
    } else {
        "var(--hi)"
    };
    let title = tr("Лимиты", "Limits");
    let button=format!("<svg viewBox='0 0 32 32' aria-hidden='true'><circle cx='16' cy='16' r='13' stroke='var(--muted)' stroke-opacity='.35' stroke-width='2.4'/><circle cx='16' cy='16' r='13' pathLength='100' stroke='{color}' stroke-width='2.6' stroke-dasharray='{val} 100' transform='rotate(-90 16 16)'/><rect x='11.8' y='11.8' width='8.4' height='8.4' rx='2' transform='rotate(45 16 16)' fill='currentColor' stroke='none'/></svg>{title}<small>{tail}</small>");
    json!({"button":button,"panel":panel})
}
impl App {
    pub fn draw_meter(&self) {
        let key = &self.st.selected;
        let current = now();
        self.meter_deadline.set(
            self.quotas
                .get(key)
                .and_then(|v| v["windows"].as_array())
                .and_then(|rows| {
                    rows.iter()
                        .filter_map(|row| row["reset"].as_u64())
                        .filter(|t| *t > current)
                        .min()
                }),
        );
        self.emit(
            "meter",
            meter(
                self.st.conn(),
                self.quotas.get(key).unwrap_or(&Value::Null),
                self.loading.contains_key(key),
                self.st.prefs.english,
            ),
        );
    }
    pub fn load_meter(&mut self, explicit: bool) {
        let c = self.st.conn();
        let id = c.id.clone();
        let is_local = local(c);
        if (!is_local && (!explicit || !(balances::supported(c) || agy::supported(c))))
            || self.loading.contains_key(&id)
        {
            self.draw_meter();
            return;
        }
        let mut j = self.job();
        j.stop = Arc::new(AtomicBool::new(false));
        j.root = data();
        self.loading.insert(id.clone(), j.stop.clone());
        self.draw_meter();
        thread::spawn(move || {
            let result = if is_local {
                limits::codex()
            } else if agy::supported(&j.c) {
                j.p.timeout = 12;
                agy::fetch(&j)
            } else {
                balances::fetch(&j)
            };
            let value = result.unwrap_or_else(|e| json!({"error":e.to_string()}));
            if !j.stop.load(Ordering::Relaxed) {
                let _ = j.tx.send(Event::Quota(id, value, Some(j.stop)));
            }
        });
    }
    pub fn clear_meter(&mut self, key: &str) {
        self.quotas.remove(key);
        if let Some(stop) = self.loading.remove(key) {
            stop.store(true, Ordering::Relaxed)
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn outdated_does_not_show_percentage() {
        let c = Store::default();
        let stale = json!({"windows":[{"reset":1,"remaining":75}]});
        let ui = meter(c.conn(), &stale, false, false);
        assert!(s(&ui["panel"]).contains("устарели"));
        assert!(!s(&ui["button"]).contains("75%"));
    }
    #[test]
    fn most_restrictive_window() {
        let c = Store::default();
        let v = json!({"windows":[{"reset":now()+60,"remaining":75},{"reset":now()+500,"remaining":13}]});
        let ui = meter(c.conn(), &v, false, false);
        assert!(s(&ui["button"]).contains("13%"))
    }
    #[test]
    fn claude_does_not_invent_percent() {
        let v =
            claude(&json!({"rate_limit_info":{"status":"allowed","resetsAt":now()+300}})).unwrap();
        assert_eq!(v["windows"][0]["remaining"], Value::Null);
    }
}
