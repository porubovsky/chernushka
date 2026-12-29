use super::*;

impl Chat {
    pub fn outgoing(&self, p: &Prefs) -> String {
        if self.original_draft.is_some() {
            self.draft.clone()
        } else {
            p.assembled(&self.draft)
        }
    }

    pub fn override_prompt(&mut self, text: &str) -> R<()> {
        if text.trim().is_empty() || text.chars().count() > 200000 {
            return fail("Нужен текст запроса длиной до 200 000 символов");
        }
        if self.original_draft.is_none() {
            self.original_draft = Some(std::mem::take(&mut self.draft));
        }
        self.draft = text.into();
        Ok(())
    }

    pub fn reset_prompt(&mut self) {
        if let Some(text) = self.original_draft.take() {
            self.draft = text;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn override_roundtrip_and_reset() -> R<()> {
        let mut st = Store::default();
        st.prefs.template = "inspect".into();
        st.chat().draft = "today".into();
        assert_eq!(st.current().outgoing(&st.prefs), "inspect\n\ntoday");
        st.chat().override_prompt("custom")?;
        st.chat().override_prompt("second")?;
        assert!(st.chat().override_prompt(" ").is_err());
        let mut st: Store = serde_json::from_slice(&serde_json::to_vec(&st)?)?;
        assert_eq!(st.current().outgoing(&st.prefs), "second");
        st.chat().reset_prompt();
        assert_eq!(st.current().outgoing(&st.prefs), "inspect\n\ntoday");
        Ok(())
    }
}
