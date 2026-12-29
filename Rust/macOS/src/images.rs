//! Image selectors for the native generators supported by the 4.2.4 profile.
use super::*;

fn presets(provider: &str) -> &'static [&'static str] {
    match provider {
        "google" => &[
            "gemini-3.1-flash-image",
            "gemini-nano-banana-3",
            "gemini-nano-banana-2.1",
        ],
        "openai" => &["gpt-image-2.6-flare"],
        _ => &[],
    }
}

pub fn caption(p: &Prefs) -> &str {
    match p.image_provider.as_str() {
        "google" => "Google",
        "openai" => "OpenAI",
        "codex" => "ChatGPT",
        _ => &p.image_provider,
    }
}

pub fn filename(path: &str) -> &str {
    Path::new(path)
        .file_name()
        .and_then(|v| v.to_str())
        .unwrap_or(path)
}

pub fn selected(provider: &str, value: &str) -> R<String> {
    let Some(default) = presets(provider).first() else {
        return fail("Этот сервис не поддерживает выбор модели изображения");
    };
    let id = value.trim();
    if id.is_empty() {
        return Ok((*default).into());
    }
    let id = if provider == "google" {
        id.strip_prefix("models/").unwrap_or(id)
    } else {
        id
    };
    if id.is_empty()
        || id.len() > 256
        || id.starts_with('-')
        || id.contains('|')
        || id.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return fail("Проверьте ID модели изображения");
    }
    Ok(id.into())
}

/// Keep an explicit ID available even if it is absent from the model catalog.
pub fn choices(st: &Store) -> Vec<String> {
    let p = &st.prefs;
    let provider = &p.image_provider;
    let mut list = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut add = |id: &str| {
        if let Ok(model) = selected(provider, id) {
            if seen.insert(model.clone()) {
                list.push(model);
            }
        }
    };
    for m in presets(provider) {
        add(m);
    }
    add(&p.image_model);
    if let Some(c) = st.connections.iter().find(|c| &c.id == provider) {
        for m in &c.models {
            let lower = m.to_ascii_lowercase();
            if lower.contains("image") || lower.contains("banana") || lower.contains("dall-e") {
                add(m);
            }
        }
    }
    list
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn catalog_keeps_presets_and_custom_id() -> R<()> {
        let mut st = Store::default();
        st.prefs.image_provider = "google".into();
        st.prefs.image_model = "my-selector".into();
        st.connections
            .iter_mut()
            .find(|c| c.id == "google")
            .unwrap()
            .models = vec![
            "models/gemini-nano-banana-3".into(),
            "models/new-image".into(),
            "new-image".into(),
            "text-only".into(),
            "image\r\ninvalid".into(),
        ];
        assert_eq!(
            choices(&st),
            [
                "gemini-3.1-flash-image",
                "gemini-nano-banana-3",
                "gemini-nano-banana-2.1",
                "my-selector",
                "new-image"
            ]
        );
        assert_eq!(selected("google", " models/new-image ")?, "new-image");
        assert_eq!(selected("openai", "")?, "gpt-image-2.6-flare");
        assert!(selected("codex", "other").is_err());
        assert!(selected("google", "models/").is_err());
        assert!(selected("openai", "name\r\nother").is_err());
        Ok(())
    }
    #[test]
    fn reference_and_model_are_escaped_in_picture_controls() {
        let mut st = Store::default();
        st.prefs.image_provider = "openai".into();
        st.prefs.image_model = "model'<>".into();
        st.prefs.reference = "/tmp/a<photo>.png".into();
        assert_eq!(filename(&st.prefs.reference), "a<photo>.png");
        let html = ui::screen(&st);
        let panel = html
            .split("<dialog id='picture'")
            .nth(1)
            .unwrap()
            .split("</dialog>")
            .next()
            .unwrap();
        assert!(panel.contains("a&lt;photo&gt;.png"));
        assert!(panel.contains("data-a='unsample'") && panel.contains("data-a='sample'"));
        assert!(panel.contains("model&#39;&lt;&gt;") && !panel.contains("model'<>"));
        st.prefs.image_provider = "codex".into();
        let html = ui::screen(&st);
        assert!(!html.contains("data-a='imageModel'"));
    }
}
