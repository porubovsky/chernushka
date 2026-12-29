//! Read only an explicit allowlist from the current user's old application
//! domain. Avoid parsing entire preference files or falling back to global keys.
use crate::{fail, Prefs, R};
use std::ffi::c_void;
use std::ptr::null;

type Ref = *const c_void;
#[repr(C)]
struct Range {
    location: isize,
    length: isize,
}

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    static kCFPreferencesCurrentUser: Ref;
    static kCFPreferencesAnyHost: Ref;
    fn CFPreferencesCopyValue(key: Ref, application: Ref, user: Ref, host: Ref) -> Ref;
    fn CFStringCreateWithBytes(
        allocator: Ref,
        bytes: *const u8,
        count: isize,
        encoding: u32,
        external: u8,
    ) -> Ref;
    fn CFStringGetLength(value: Ref) -> isize;
    fn CFStringGetCharacters(value: Ref, range: Range, output: *mut u16);
    fn CFGetTypeID(value: Ref) -> usize;
    fn CFStringGetTypeID() -> usize;
    fn CFBooleanGetTypeID() -> usize;
    fn CFBooleanGetValue(value: Ref) -> u8;
    fn CFNumberGetTypeID() -> usize;
    fn CFNumberGetValue(value: Ref, kind: isize, output: *mut c_void) -> u8;
    fn CFRelease(value: Ref);
}
struct Owned(Ref);
impl Owned {
    fn string(s: &str) -> Option<Self> {
        // kCFStringEncodingUTF8
        let r =
            unsafe { CFStringCreateWithBytes(null(), s.as_ptr(), s.len() as isize, 0x08000100, 0) };
        (!r.is_null()).then(|| Self(r))
    }
}
impl Drop for Owned {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0) }
    }
}

enum Item {
    Text(String),
    Number(u64),
    Flag(bool),
}

fn read(domain: &Owned, name: &str) -> Option<Item> {
    let key = Owned::string(name)?;
    unsafe {
        let v = CFPreferencesCopyValue(
            key.0,
            domain.0,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost,
        );
        if v.is_null() {
            return None;
        }
        let value = Owned(v);
        let ty = CFGetTypeID(value.0);
        if ty == CFStringGetTypeID() {
            let length = CFStringGetLength(value.0);
            if !(1..=32).contains(&length) {
                return None;
            }
            let mut chars = [0u16; 32];
            CFStringGetCharacters(
                value.0,
                Range {
                    location: 0,
                    length,
                },
                chars.as_mut_ptr(),
            );
            return String::from_utf16(&chars[..length as usize])
                .ok()
                .map(Item::Text);
        }
        if ty == CFBooleanGetTypeID() {
            return Some(Item::Flag(CFBooleanGetValue(value.0) != 0));
        }
        if ty == CFNumberGetTypeID() {
            let mut n = 0i64;
            // kCFNumberSInt64Type, with loss detection. CFBoolean is a separate type.
            if CFNumberGetValue(value.0, 4, (&mut n as *mut i64).cast()) != 0 {
                return u64::try_from(n).ok().map(Item::Number);
            }
        }
        None
    }
}

// AgentDesk used the agent engine name for images. Resolve only its
// image route, never the active connection or authentication settings.
fn image_route(
    get: &impl Fn(&str) -> Option<Item>,
) -> Option<(&'static str, &'static str, &'static str)> {
    let Item::Text(engine) = get("imageEngine")? else {
        return None;
    };
    match engine.as_str() {
        "Antigravity" => {
            let model = match get("googleImageModel") {
                None => "gemini-nano-banana-3",
                Some(Item::Text(v)) => match v.as_str() {
                    "gemini-nano-banana-3" => "gemini-nano-banana-3",
                    "gemini-nano-banana-2.1" => "gemini-nano-banana-2.1",
                    "gemini-3.1-flash-image" => "gemini-3.1-flash-image",
                    _ => return None,
                },
                _ => return None,
            };
            Some(("google", model, "Google API"))
        }
        "Codex" => match get("codexCLIAccount") {
            Some(Item::Flag(true)) => Some(("codex", "", "ChatGPT через Codex")),
            Some(Item::Flag(false)) => Some(("openai", "gpt-image-2.6-flare", "OpenAI API")),
            _ => None,
        },
        _ => None,
    }
}

fn preview(
    old: &Prefs,
    source: &str,
    get: impl Fn(&str) -> Option<Item>,
) -> Option<(Prefs, String)> {
    let mut next = old.clone();
    let mut lines = vec![];
    let mut known = false;
    if let Some(Item::Text(v)) = get("workspaceAppearance") {
        let mapped = match v.as_str() {
            "dusk" | "dark" => Some((true, "", "Сумерки")),
            "paper" | "light" => Some((false, "", "Бумага")),
            "mono" => Some((true, "mono", "Графит")),
            "system" => Some((old.dark, "system", "Системная")),
            _ => None,
        };
        if let Some((dark, theme, label)) = mapped {
            known = true;
            if old.dark != dark || old.theme != theme {
                next.dark = dark;
                next.theme = theme.into();
                lines.push(format!("Тема · {label}"));
            }
        }
    }
    if let Some(Item::Text(v)) = get("workspaceAccent") {
        let mapped = match v.as_str() {
            "clay" => Some(("", "Терракота")),
            "blue" => Some(("blue", "Синий")),
            "green" => Some(("green", "Зелёный")),
            "indigo" => Some(("purple", "Фиолетовый вместо индиго")),
            "gray" => Some(("gray", "Серый")),
            _ => None,
        };
        if let Some((accent, label)) = mapped {
            known = true;
            if old.accent != accent {
                next.accent = accent.into();
                lines.push(format!("Акцент · {label}"));
            }
        }
    }
    if let Some(Item::Text(v)) = get("interfaceLanguage") {
        if matches!(v.as_str(), "ru" | "en") {
            known = true;
            next.english = v == "en";
            if next.english != old.english {
                lines.push(format!(
                    "Интерфейс · {}",
                    if next.english {
                        "English"
                    } else {
                        "Русский"
                    }
                ))
            }
        }
    }
    if let Some(Item::Text(v)) = get("voiceLocale") {
        if matches!(v.as_str(), "ru-RU" | "en-US") {
            known = true;
            if old.lang != v {
                lines.push(format!("Диктовка · {v}"));
                next.lang = v
            }
        }
    }
    if let Some(Item::Number(n @ 0..=7200)) =
        get("agentTimeoutSeconds").or_else(|| get("runTimeout"))
    {
        known = true;
        if old.timeout != n {
            next.timeout = n;
            lines.push(if n == 0 {
                "Время · без ограничения".into()
            } else {
                format!("Время · {n} с")
            });
        }
    }
    if let Some(Item::Number(n @ 256..=16384)) = get("deepSeekMaxTokens") {
        known = true;
        if old.max_tokens != n {
            next.max_tokens = n;
            lines.push(format!("Лимит токенов для всех API · {n}"));
        }
    }
    // Never opt into online speech recognition or enable web tools on import.
    let offline = matches!(get("voiceOffline"), Some(Item::Flag(true)));
    if offline {
        known = true;
        if !old.local {
            next.local = true;
            lines.push("Apple Speech · только на этом Mac".into());
        }
    }
    let voice = match get("voiceWhisper") {
        Some(Item::Flag(true)) => Some(("whisper", "Whisper")),
        Some(Item::Flag(false)) if offline => Some(("apple", "Apple Speech · локально")),
        _ => None,
    };
    if let Some((id, label)) = voice {
        known = true;
        if old.voice != id {
            next.voice = id.into();
            lines.push(format!("Движок диктовки · {label}"));
        }
    }
    if matches!(get("allowAgentWeb"), Some(Item::Flag(false))) {
        known = true;
        if old.web {
            next.web = false;
            lines.push("Веб-инструменты · выключить".into());
        }
    }
    // A selected reference must never be redirected to another service.
    if old.reference.is_empty() && !old.image_mode {
        if let Some((provider, model, label)) = image_route(&get) {
            known = true;
            if old.image_provider != provider || old.image_model != model {
                next.image_provider = provider.into();
                next.image_model = model.into();
                let suffix = if model.is_empty() {
                    String::new()
                } else {
                    format!(" · {model}")
                };
                lines.push(format!("Картинки · {label}{suffix}"));
            }
        }
    }
    if !known {
        return None;
    }
    let summary = if lines.is_empty() {
        String::new()
    } else {
        format!(
            "Источник · {source}\n\n{}\n\nОстальные настройки не изменятся.",
            lines.join("\n")
        )
    };
    Some((next, summary))
}

pub fn preferences(old: &Prefs) -> R<(Prefs, String)> {
    // Do not mix values from multiple versions when a preference is missing.
    for source in [
        "local.antigravity.tasks",
        "local.chernushka",
        "local.chernushka.rs",
    ] {
        let domain = Owned::string(source).ok_or("Не удалось открыть настройки macOS")?;
        if let Some((next, summary)) = preview(old, source, |name| read(&domain, name)) {
            if summary.is_empty() {
                return fail("Совместимые настройки уже совпадают");
            }
            return Ok((next, summary));
        }
    }
    fail("В настройках старых версий Чернушки нет совместимых параметров")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_allowed_keys_and_preview_before_apply() {
        let old = Prefs {
            timeout: 300,
            voice: "whisper".into(),
            access: "ask".into(),
            ..Default::default()
        };
        let (next, details) = preview(&old, "fixture", |key| {
            if matches!(
                key,
                "voiceWhisper" | "voiceOffline" | "imageEngine" | "allowAgentWeb"
            ) {
                return None;
            }
            Some(match key {
                "workspaceAppearance" => Item::Text("dusk".into()),
                "workspaceAccent" => Item::Text("clay".into()),
                "voiceLocale" => Item::Text("en-US".into()),
                "interfaceLanguage" => Item::Text("en".into()),
                "agentTimeoutSeconds" => Item::Number(0),
                "deepSeekMaxTokens" => Item::Number(16384),
                _ => panic!("unexpected preference {key}"),
            })
        })
        .unwrap();
        assert!(!old.dark && old.timeout == 300);
        assert!(next.dark && next.english);
        assert_eq!(next.lang, "en-US");
        assert_eq!(next.voice, "whisper");
        assert_eq!(next.access, "ask");
        assert_eq!(next.timeout, 0);
        assert!(
            details.contains("без ограничения")
                && details.contains("16384")
                && !details.contains("Акцент")
        );
    }
    #[test]
    fn invalid_fields_are_ignored_and_legacy_timeout_is_bounded() {
        let old = Prefs::default();
        let data = |k: &str| match k {
            "runTimeout" => Some(Item::Number(180)),
            "deepSeekMaxTokens" => Some(Item::Number(17000)),
            "workspaceAppearance" => Some(Item::Text("unexpected".into())),
            _ => None,
        };
        let (next, details) = preview(&old, "fixture", data).unwrap();
        assert_eq!(next.timeout, 180);
        assert_eq!(next.max_tokens, old.max_tokens);
        assert!(!details.contains("unexpected"));
        assert!(preview(&next, "fixture", data).unwrap().1.is_empty());
        assert!(preview(&old, "fixture", |_| Some(Item::Number(u64::MAX))).is_none());
    }

    #[test]
    fn legacy_flags_can_restrict_access_but_never_allow_online_speech_or_web() {
        let old = Prefs {
            voice: "whisper".into(),
            web: true,
            local: false,
            ..Default::default()
        };
        let (next, details) = preview(&old, "fixture", |k| match k {
            "voiceWhisper" | "allowAgentWeb" => Some(Item::Flag(false)),
            "voiceOffline" => Some(Item::Flag(true)),
            _ => None,
        })
        .unwrap();
        assert_eq!(next.voice, "apple");
        assert!(
            next.local
                && !next.web
                && details.contains("Apple Speech")
                && details.contains("Веб-инструменты")
        );
        assert!(old.web && !old.local);
        let restricted = Prefs {
            voice: "whisper".into(),
            web: false,
            local: false,
            ..Default::default()
        };
        assert!(preview(&restricted, "fixture", |k| match k {
            "voiceWhisper" | "voiceOffline" => Some(Item::Flag(false)),
            "allowAgentWeb" => Some(Item::Flag(true)),
            _ => None,
        })
        .is_none());
        assert!(preview(&restricted, "fixture", |k| (k == "voiceWhisper")
            .then_some(Item::Number(1)))
        .is_none());
    }

    #[test]
    fn images_use_only_known_routes_and_never_redirect_attached_files() {
        for (engine, account, provider, model) in [
            ("Antigravity", false, "google", "gemini-nano-banana-2.1"),
            ("Codex", true, "codex", ""),
            ("Codex", false, "openai", "gpt-image-2.6-flare"),
        ] {
            let src = |k: &str| match k {
                "imageEngine" => Some(Item::Text(engine.into())),
                "codexCLIAccount" => Some(Item::Flag(account)),
                "googleImageModel" => Some(Item::Text("gemini-nano-banana-2.1".into())),
                _ => None,
            };
            let mut before = Prefs::default();
            let (after, summary) = preview(&before, "fixture", src).unwrap();
            assert_eq!(after.image_provider, provider);
            assert_eq!(after.image_model, model);
            assert!(!after.image_mode && summary.contains("Картинки"));
            assert!(preview(&after, "fixture", src).unwrap().1.is_empty());
            before.reference = "/tmp/example.jpg".into();
            assert!(preview(&before, "fixture", src).is_none());
            before.reference.clear();
            before.image_mode = true;
            assert!(preview(&before, "fixture", src).is_none());
        }
        assert!(preview(&Prefs::default(), "fixture", |k| match k {
            "imageEngine" => Some(Item::Text("Antigravity".into())),
            "googleImageModel" => Some(Item::Text("custom".into())),
            "customGoogleImageModel" => panic!("custom text should not be read"),
            _ => None,
        })
        .is_none());
    }
}
