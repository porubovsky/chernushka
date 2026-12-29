use super::*;
impl Connection {
    pub fn account_supported(&self) -> bool {
        matches!(self.protocol.as_str(), "codex" | "claude" | "agy")
    }
    pub fn custom(&self) -> bool {
        uuid::Uuid::parse_str(&self.id).is_ok()
    }
    pub fn enabled(&self) -> bool {
        self.visible == Some(true)
    }
    pub fn linked(&self) -> bool {
        !self.key_service.is_empty() && !self.key_account.is_empty()
    }
    pub fn unlink(&mut self) {
        self.key_service.clear();
        self.key_account.clear();
    }
    pub fn source(&self) -> &'static str {
        if self.account_supported() && !self.use_key {
            "Аккаунт CLI"
        } else if self.linked() {
            "Связка ключей"
        } else if self.protocol == "gateway" {
            "Gateway"
        } else if self.cli() || self.use_key {
            "API-ключ"
        } else {
            "API"
        }
    }
    pub fn price(&self, input: u64, output: u64, cached: u64) -> f64 {
        pricing::estimate(self, input, output, cached).unwrap_or_default()
    }
}
impl Store {
    pub fn migrate_engines(&mut self) {
        for c in &mut self.connections {
            if c.visible.is_none() {
                c.visible = Some(
                    c.custom()
                        || c.use_key
                        || !c.executable.is_empty()
                        || self.prefs.team.contains(&c.id)
                        || (!c.cli() && !c.model.is_empty())
                        || self.chats.iter().any(|chat| {
                            chat.turns
                                .iter()
                                .any(|t| t.route.split('|').next() == Some(&c.id))
                        }),
                );
            }
            if self.selected == c.id {
                c.visible = Some(true)
            }
        }
    }
    pub fn available(&self) -> impl Iterator<Item = &Connection> {
        self.connections
            .iter()
            .filter(|c| c.enabled() || c.id == self.selected)
    }
    pub fn activate(&mut self, k: &str) -> R<()> {
        let c = self
            .connections
            .iter_mut()
            .find(|c| c.id == k)
            .ok_or("Движок не найден")?;
        c.visible = Some(true);
        if k != self.selected {
            self.selected = k.into();
            self.reset_access()
        }
        Ok(())
    }
    pub fn duplicate(&mut self) -> R<()> {
        let mut c = self.conn().clone();
        let base = c.name.split(" · ").next().unwrap_or(&c.name);
        c.name = (2u32..)
            .map(|i| format!("{base} · {i}"))
            .find(|v| !self.connections.iter().any(|x| &x.name == v))
            .unwrap();
        c.id = id();
        c.fallback.clear();
        c.unlink();
        c.visible = Some(true);
        self.selected = c.id.clone();
        self.connections.push(c);
        self.reset_access();
        Ok(())
    }
    pub fn exclude(&mut self, k: &str, delete: bool) -> R<()> {
        let index = self
            .connections
            .iter()
            .position(|c| c.id == k)
            .ok_or("Движок не найден")?;
        if delete && !self.connections[index].custom() {
            return fail("Встроенный движок можно скрыть");
        }
        if k == self.selected {
            let other = self
                .available()
                .find(|c| c.id != k)
                .map(|c| c.id.clone())
                .or_else(|| {
                    if delete {
                        self.connections
                            .iter()
                            .find(|c| c.id != k)
                            .map(|c| c.id.clone())
                    } else {
                        None
                    }
                })
                .ok_or("Сначала добавьте ещё один движок")?;
            self.activate(&other)?;
        }
        self.prefs.team.retain(|v| v.split('|').next() != Some(k));
        for c in &mut self.connections {
            if c.fallback == k {
                c.fallback.clear()
            }
        }
        if delete {
            self.connections.remove(index);
            self.rights
                .retain(|key, _| !key.starts_with(&format!("{k}:")));
        } else {
            self.connections[index].visible = Some(false)
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn migrate_and_delete_duplicate() -> R<()> {
        let mut st = Store::default();
        for c in &mut st.connections {
            c.visible = None;
        }
        st.selected = "agy".into();
        st.duplicate()?;
        let copy = st.selected.clone();
        st.chat().draft = "оставить".into();
        st.prefs.team.push(copy.clone());
        st.rights.insert(format!("{copy}:/tmp"), "auto".into());
        st.migrate_engines();
        assert!(st.available().any(|c| c.id == copy));
        st.exclude(&copy, true)?;
        assert!(!st.connections.iter().any(|c| c.id == copy));
        assert!(st.prefs.team.is_empty() && st.rights.is_empty());
        assert_eq!(st.current().draft, "оставить");
        assert!(st.conn().enabled());
        assert!(st.exclude("agy", true).is_err());
        Ok(())
    }
    #[test]
    fn picker_filters_hidden_and_unlinks_copies() -> R<()> {
        let mut st = Store::default();
        assert_eq!(st.available().count(), 1);
        assert!(st.exclude("codex", false).is_err());
        st.activate("agy")?;
        st.exclude("codex", false)?;
        assert_eq!(st.available().count(), 1);
        let c = st.connections.iter_mut().find(|c| c.id == "agy").unwrap();
        c.key_service = "svc".into();
        c.key_account = "id".into();
        st.duplicate()?;
        assert!(!st.conn().linked());
        let tmp = Fixture::create();
        let file = tmp.0.join("profile.json");
        st.save(&file)?;
        let read = Store::load(&file)?;
        assert_eq!(read.available().count(), 2);
        Ok(())
    }
    #[test]
    fn separate_cache_price() {
        let mut c = Connection {
            input_rate: 2.,
            output_rate: 5.,
            ..Default::default()
        };
        assert_eq!(c.price(1_000_000, 1_000_000, 500_000), 7.);
        c.cache_rate = Some(0.5);
        assert_eq!(c.price(1_000_000, 1_000_000, 500_000), 6.25);
    }
}
