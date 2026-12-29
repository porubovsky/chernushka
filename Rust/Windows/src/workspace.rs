use super::*;
impl App {
    pub fn can_leave_editor(&self) -> bool {
        !self.dirty
            || desktop::alert(
                "Закрыть без сохранения?",
                "В редакторе есть несохранённые изменения.",
                "Отбросить правки",
            )
    }
    pub fn clear_editor(&mut self) {
        self.editor = None;
        self.dirty = false;
        self.emit("deskClose", Value::Null);
    }
}
impl Prefs {
    pub fn assembled(&self, text: &str) -> String {
        if self.image_mode {
            return text.into();
        }
        let template = if self.build {
            self.build_template.as_ref().unwrap_or(&self.template)
        } else {
            &self.template
        };
        let mut out = if template.is_empty() {
            text.into()
        } else {
            format!("{template}\n\n{text}")
        };
        if self.build && !self.scope.is_empty() {
            out += &format!("\nГраницы задачи: {}", self.scope)
        }
        out
    }
}
impl Store {
    pub fn roster(&self) -> Vec<Connection> {
        if self.prefs.image_mode || !self.prefs.team_on {
            return vec![];
        }
        if auto::enabled(self.conn(), &self.prefs) {
            auto::candidates(self)
        } else {
            self.helpers()
        }
    }
    pub fn choose_lead(&mut self, key: &str) -> R<()> {
        let (id, model) = key.split_once('|').ok_or("Нет модели")?;
        let source = self
            .available()
            .find(|c| c.id == id)
            .ok_or("Нет подключения")?;
        let (models, current) = team_models(source);
        if !models.iter().any(|m| m == model) {
            return fail("Модель недоступна");
        }
        let mut next = source.clone();
        if model != current {
            if next.protocol == "agy" {
                (next.model, next.effort) = agy::selection(&next, model, "");
            } else {
                next.model = model.into();
                next.effort = effort::select(&next, model, &next.effort);
            }
        }
        let changed = self.selected != id;
        self.activate(id)?;
        next.visible = Some(true);
        *self.connections.iter_mut().find(|c| c.id == id).unwrap() = next;
        self.prefs.team.retain(|v| v != key && v != id);
        self.prefs.team_on = true;
        self.prefs.image_mode = false;
        if changed {
            self.prefs.auto_team = false;
        }
        Ok(())
    }

    pub fn helpers(&self) -> Vec<Connection> {
        let mut result = Vec::new();
        for key in &self.prefs.team {
            let (id, model) = key.split_once('|').unwrap_or((key, ""));
            let Some(mut c) = self.available().find(|c| c.id == id).cloned() else {
                continue;
            };
            if key.contains('|') {
                if c.protocol == "agy" {
                    (c.model, c.effort) = agy::selection(&c, model, "");
                } else {
                    c.model = model.into();
                    c.effort = effort::select(&c, model, &c.effort)
                }
            }
            if c.slot() != self.conn().slot()
                && !result.iter().any(|r: &Connection| r.slot() == c.slot())
            {
                result.push(c)
            }
        }
        result
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn separate_templates() {
        let mut p = Prefs {
            template: "plan".into(),
            build_template: Some("build".into()),
            scope: "lib".into(),
            ..Default::default()
        };
        assert_eq!(p.assembled("test"), "plan\n\ntest");
        p.build = true;
        assert_eq!(p.assembled("test"), "build\n\ntest\nГраницы задачи: lib");
        p.image_mode = true;
        assert_eq!(p.assembled("test"), "test");
    }
    #[test]
    fn other_model_same_engine() {
        let mut st = Store::default();
        st.prefs.team = vec![
            "codex".into(),
            "codex|other".into(),
            "codex|other".into(),
            "agy".into(),
        ];
        let h = st.helpers();
        assert_eq!(h.len(), 1);
        assert_eq!(h[0].model, "other");
    }
}

pub fn team_models(c: &Connection) -> (Vec<String>, String) {
    let (mut models, current) = if c.protocol == "agy" {
        (agy::selectors(c), agy::resolve(c))
    } else {
        (c.models.clone(), c.model.clone())
    };
    if !models.contains(&current) && (!current.is_empty() || c.cli()) {
        models.insert(0, current.clone())
    }
    models.retain(|m| {
        (c.cli() || !m.is_empty())
            && !m.contains('|')
            && !m.starts_with('-')
            && !m.chars().any(char::is_control)
    });
    (models, current)
}
pub struct Repeat {
    pub text: String,
    pub model: String,
    pub effort: String,
    pub prefs: Prefs,
    pub connection: String,
    pub edited: bool,
    pub helpers: Vec<Connection>,
}
#[test]
fn resume_tracks_each_route() {
    let st = Store::default();
    let mut c = Chat::default();
    c.turns.push(Turn {
        route: st.conn().session_slot(true),
        session: "first".into(),
        answer: "seen".into(),
        ..Default::default()
    });
    c.turns.push(Turn {
        route: "other".into(),
        session: "next".into(),
        answer: "new result".into(),
        ..Default::default()
    });
    let (session, context) = c.context(st.conn(), "continue", true);
    assert_eq!(session, "first");
    assert!(context.contains("new result") && !context.contains("seen"));
}
#[test]
fn gateway_is_scoped_and_bounded() {
    let mut st = Store::default();
    st.activate("gateway").unwrap();
    let mut c = Chat::default();
    for _ in 0..15 {
        c.turns.push(Turn {
            route: st.conn().session_slot(true),
            answer: "я".repeat(9000),
            ..Default::default()
        })
    }
    c.turns.push(Turn {
        route: "other".into(),
        answer: "foreign".into(),
        ..Default::default()
    });
    let (_, text) = c.context(st.conn(), "continue", true);
    assert!(text.contains("я") && !text.contains("foreign") && text.len() <= 96 * 1024 + 64);
}

// Keep the last request parameters, never credentials or old permissions.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Replay {
    destination: String,
    #[serde(default)]
    team: Option<String>,
    #[serde(default)]
    helper_files: bool,
    model: String,
    effort: String,
    build: bool,
    fresh: bool,
    timeout: u64,
    max_tokens: u64,
    template: String,
    scope: String,
    edited: bool,
    image: bool,
}
pub(crate) fn destination(c: &Connection) -> String {
    use sha2::{Digest, Sha256};
    let route = json!([
        c.id,
        c.protocol,
        c.url,
        c.use_key,
        c.key_service,
        c.key_account,
        c.executable,
        c.device
    ]);
    format!("{:x}", Sha256::digest(route.to_string()))
}
fn team_signature(p: &Prefs, helpers: &[Connection]) -> Option<String> {
    use sha2::{Digest, Sha256};
    if p.image_mode || !p.team_on {
        return None;
    }
    let members: Vec<_> = helpers
        .iter()
        .map(|h| json!([destination(h), h.slot(), h.effort]))
        .collect();
    Some(format!(
        "{:x}",
        Sha256::digest(json!([p.auto_team, p.team, members]).to_string())
    ))
}
impl Replay {
    pub fn capture(
        p: &Prefs,
        c: &Connection,
        edited: bool,
        helpers: &[Connection],
    ) -> Option<Self> {
        if p.image_mode && !p.reference.is_empty() {
            return None;
        }
        let template = if p.build {
            p.build_template.as_ref().unwrap_or(&p.template)
        } else {
            &p.template
        };
        Some(Self {
            destination: destination(c),
            team: team_signature(p, helpers),
            helper_files: p.team_on && p.helper_files,
            model: if c.protocol == "agy" {
                agy::resolve(c)
            } else {
                c.model.clone()
            },
            effort: c.effort.clone(),
            build: p.build,
            fresh: p.fresh_request,
            timeout: p.timeout,
            max_tokens: p.max_tokens,
            template: if edited || p.image_mode {
                String::new()
            } else {
                template.clone()
            },
            scope: if !edited && p.build && !p.image_mode {
                p.scope.clone()
            } else {
                String::new()
            },
            edited,
            image: p.image_mode,
        })
    }
    fn connection<'a>(&self, st: &'a Store) -> Option<&'a Connection> {
        let p = &st.prefs;
        if self.image != p.image_mode
            || !self.image && (self.build != p.build || self.team.is_some() != p.team_on)
        {
            return None;
        }
        let c = if self.image {
            if !p.reference.is_empty() {
                return None;
            }
            st.connections.iter().find(|c| c.id == p.image_provider)?
        } else {
            st.conn()
        };
        if self.team.is_some()
            && (self.team != team_signature(p, &st.roster())
                || self.model
                    != if c.protocol == "agy" {
                        agy::resolve(c)
                    } else {
                        c.model.clone()
                    })
        {
            return None;
        }
        (self.destination == destination(c)).then_some(c)
    }
    pub fn available(&self, st: &Store) -> bool {
        self.connection(st).is_some()
            && st
                .current()
                .turns
                .last()
                .is_some_and(|t| !t.prompt.trim().is_empty())
    }
    pub fn restore(&self, st: &Store) -> Option<Repeat> {
        let c = self.connection(st)?;
        let mut p = st.prefs.clone();
        p.template = self.template.clone();
        p.build_template = None;
        p.scope = self.scope.clone();
        p.fresh_request |= self.fresh;
        p.timeout = self.timeout;
        p.max_tokens = self.max_tokens;
        p.team_on = self.team.is_some();
        p.auto_team &= p.team_on;
        p.helper_files &= self.helper_files;
        Some(Repeat {
            text: st.current().turns.last()?.prompt.clone(),
            model: self.model.clone(),
            effort: self.effort.clone(),
            prefs: p,
            connection: c.id.clone(),
            edited: self.edited,
            helpers: st.roster(),
        })
    }
}
#[cfg(test)]
mod replay_tests {
    use super::*;
    #[test]
    fn restart_uses_current_permissions_and_original_template() -> R<()> {
        let mut st = Store::default();
        st.prefs.access = "full".into();
        st.prefs.build = true;
        st.prefs.build_template = Some("previous".into());
        st.chat().turns.push(Turn {
            prompt: "test".into(),
            ..Default::default()
        });
        let replay = Replay::capture(&st.prefs, st.conn(), false, &[]).unwrap();
        assert!(!json!(replay).to_string().contains("full"));
        st.chat().replay = Some(replay);
        let tmp = state::Fixture::create();
        let file = tmp.0.join("profile.json");
        st.save(&file)?;
        let mut st = Store::load(&file)?;
        let saved = st.current().replay.clone().unwrap();
        assert!(!saved.available(&st));
        st.prefs.build = true;
        st.prefs.build_template = Some("new".into());
        let r = saved.restore(&st).unwrap();
        assert_eq!(r.prefs.access, "ask");
        assert_eq!(r.prefs.assembled(&r.text), "previous\n\ntest");
        st.connections
            .iter_mut()
            .find(|c| c.id == "codex")
            .unwrap()
            .executable = "/changed".into();
        assert!(!saved.available(&st));
        Ok(())
    }
    #[test]
    fn images_never_restore_a_reference() {
        let mut st = Store::default();
        st.prefs.image_mode = true;
        st.prefs.image_provider = "codex".into();
        let r = Replay::capture(&st.prefs, st.conn(), false, &[]).unwrap();
        st.prefs.reference = "another.png".into();
        assert!(Replay::capture(&st.prefs, st.conn(), false, &[]).is_none());
        assert!(r.connection(&st).is_none());
    }
}

#[test]
fn team_replay_checks_routes_and_current_permissions() -> R<()> {
    let mut st = Store::default();
    let c = st.connections.iter_mut().find(|c| c.id == "codex").unwrap();
    c.models = vec!["one".into(), "two".into()];
    st.prefs.team = vec!["codex|one".into(), "codex|two".into()];
    st.choose_lead("codex|one")?;
    assert_eq!(st.prefs.team, ["codex|two"]);
    assert!(st.choose_lead("codex|invalid").is_err());
    st.chat().turns.push(Turn {
        prompt: "run".into(),
        ..Default::default()
    });
    st.chat().replay = Replay::capture(&st.prefs, st.conn(), false, &st.roster());
    let mut st: Store = serde_json::from_slice(&serde_json::to_vec(&st)?)?;
    let replay = st.current().replay.clone().unwrap();
    st.prefs.helper_files = true;
    let r = replay.restore(&st).unwrap();
    assert_eq!(r.helpers[0].model, "two");
    assert!(!r.prefs.helper_files);
    st.prefs.team.clear();
    assert!(!replay.available(&st));
    Ok(())
}

#[test]
fn team_replay_rejects_replaced_helper_and_changed_account() -> R<()> {
    let mut st = Store::default();
    let mut helper = st.conn().clone();
    helper.id = "other".into();
    helper.visible = Some(true);
    helper.model = "example".into();
    st.connections.push(helper);
    st.prefs.team_on = true;
    st.prefs.team = vec!["other|example".into()];
    st.chat().turns.push(Turn {
        prompt: "run".into(),
        ..Default::default()
    });
    let replay = Replay::capture(&st.prefs, st.conn(), false, &st.roster()).unwrap();
    assert!(replay.available(&st));
    st.connections.last_mut().unwrap().key_account = "new-account".into();
    assert!(!replay.available(&st));
    st.connections.pop();
    assert!(!replay.available(&st));
    Ok(())
}
