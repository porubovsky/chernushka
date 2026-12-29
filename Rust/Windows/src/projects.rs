use super::*;
use std::collections::{BTreeMap, HashSet};

/// Group only folders named like Codex scratch workspaces. The original path
/// remains the identity used for approval, restoration, and process execution.
pub fn codex(path: &str) -> bool {
    let p = Path::new(path);
    p.file_name()
        .is_some_and(|x| x.to_string_lossy().starts_with("new-chat"))
        && p.ancestors()
            .skip(1)
            .any(|p| p.file_name().is_some_and(|v| v == "Codex"))
}

pub fn test_workspace(path: &str) -> bool {
    let normalized = path.replace('\\', "/");
    let path = normalized.as_str();
    let temporary = Path::new(path).starts_with(std::env::temp_dir())
        || [
            "/private/var/folders/",
            "/var/folders/",
            "/tmp/",
            "/private/tmp/",
        ]
        .iter()
        .any(|prefix| path.starts_with(prefix));
    if temporary
        && path
            .split('/')
            .any(|part| uuid::Uuid::parse_str(part).is_ok())
    {
        return true;
    }
    path.split("/work/").skip(1).any(|tail| {
        let file = tail.split('/').next().unwrap_or_default();
        let Some((name, nonce)) = file.rsplit_once("-live.") else {
            return false;
        };
        let suite = matches!(name, "deepseek" | "routing")
            || name.strip_prefix("pytest-").is_some_and(|n| {
                !n.is_empty() && n.bytes().all(|b| b.is_ascii_lowercase() || b == b'-')
            });
        suite && nonce.len() == 6 && nonce.bytes().all(|b| b.is_ascii_alphanumeric())
    })
}

fn title(root: &str) -> String {
    let p = Path::new(root);
    let name = p.file_name().unwrap_or_default().to_string_lossy();
    let parent = p
        .parent()
        .and_then(Path::file_name)
        .unwrap_or_default()
        .to_string_lossy();
    if codex(root) {
        format!("{parent} · {name}")
    } else {
        name.to_string()
    }
}

pub fn grouped<'a>(paths: impl Iterator<Item = &'a str>, rows: &[Chat]) -> Value {
    let mut folders = vec![];
    let mut groups: BTreeMap<&str, Vec<Value>> = BTreeMap::new();
    let mut seen = HashSet::new();
    for c in rows.iter().filter(|c| !c.hidden) {
        groups.entry(&c.root).or_default().push(info(c))
    }
    let mut auto = vec![];
    let mut counts = HashMap::new();
    for root in paths.filter(|r| !r.is_empty() && seen.insert(*r)) {
        let name = title(root);
        *counts.entry(name.clone()).or_insert(0) += 1;
        let mut chats = groups.remove(root).unwrap_or_default();
        chats.sort_by_key(|x| std::cmp::Reverse(x["updated"].as_u64()));
        let v = json!({"name":name,"root":root,"items":chats});
        if codex(root) {
            auto.push(v)
        } else {
            folders.push(v)
        }
    }
    for folder in folders.iter_mut().chain(auto.iter_mut()) {
        if counts[s(&folder["name"])] > 1 {
            folder["name"] = folder["root"].clone()
        }
    }
    auto.sort_by(|a, b| s(&b["root"]).cmp(s(&a["root"])));
    if !auto.is_empty() {
        folders.push(json!({"name":format!("Codex ({})",auto.len()),"folders":auto}))
    }
    Value::Array(folders)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn groups_by_root_never_basename() {
        let roots = [
            "/Users/a/app",
            "/Users/b/app",
            "/Users/a/Codex/2026-12-27/new-chat-3",
            "/Users/a/Codex/2026-12-28/new-chat",
            "/Users/a/app",
            "/Users/a/Codex/real",
            "/Users/a/new-chat-3",
            "/Users/a/Codex/2026-12-28/new-chat/src",
        ];
        let mut chats: Vec<_> = roots
            .iter()
            .enumerate()
            .map(|(i, r)| Chat {
                id: i.to_string(),
                root: r.to_string(),
                updated: i as u64,
                ..Default::default()
            })
            .collect();
        chats.push(Chat {
            hidden: true,
            root: roots[0].into(),
            ..Default::default()
        });
        let v = grouped(roots.iter().copied(), &chats);
        assert_eq!(v.as_array().unwrap().len(), 6);
        assert_eq!(v[0]["name"], roots[0]);
        assert_eq!(v[1]["name"], roots[1]);
        assert_eq!(v[0]["items"][0]["id"], "4");
        assert_eq!(v[0]["items"][1]["id"], "0");
        assert_eq!(v[0]["items"].as_array().unwrap().len(), 2);
        assert_eq!(v[1]["items"][0]["id"], "1");
        assert_eq!(v[5]["name"], "Codex (2)");
        assert_eq!(v[5]["folders"][0]["name"], "2026-12-28 · new-chat");
        assert_eq!(v[5]["folders"][1]["items"][0]["root"], roots[2]);
    }
    #[test]
    fn only_fixture_workspaces_are_hidden() {
        assert!(!test_workspace("/private/tmp/real-work"));
        assert!(test_workspace(
            "/private/tmp/00000000-0000-0000-0000-000000000001/sample"
        ));
        assert!(test_workspace(
            "/Users/a/work/pytest-check-live.abc123/tree"
        ));
        assert!(!test_workspace("/Users/a/work/pytest-check-live.abc1234"));
    }
}

// Moving a folder never changes individual chat visibility or workspace files.
fn move_projects(root: &str, from: &mut Vec<String>, to: &mut Vec<String>) -> R<()> {
    let mut moved = Vec::new();
    from.retain(|p| {
        if p == root || (root == "@codex" && codex(p)) {
            moved.push(p.clone());
            false
        } else {
            true
        }
    });
    if moved.is_empty() {
        return fail("Проект не найден");
    }
    to.splice(..0, moved);
    Ok(())
}

impl Store {
    pub fn is_archived(&self, root: &str) -> bool {
        self.archived_projects.iter().any(|p| p == root)
    }

    pub fn archive_project(&mut self, root: &str) -> R<()> {
        move_projects(root, &mut self.projects, &mut self.archived_projects)?;
        self.leave_archived_project();
        Ok(())
    }

    pub fn restore_project(&mut self, root: &str) -> R<()> {
        move_projects(root, &mut self.archived_projects, &mut self.projects)
    }

    pub(crate) fn leave_archived_project(&mut self) {
        if !self.is_archived(&self.current().root) {
            return;
        }
        if let Some(chat) = self.chats.iter().find(|c| {
            c.root.is_empty()
                && c.draft.is_empty()
                && c.turns.is_empty()
                && !c.hidden
                && c.native.is_empty()
                && c.imported.is_empty()
                && c.replay.is_none()
        }) {
            self.active = chat.id.clone();
            self.reset_access();
        } else {
            self.new_chat("");
        }
    }
}

#[cfg(test)]
mod archive_tests {
    use super::*;

    #[test]
    fn archive_survives_reload_and_preserves_chat_flags() -> R<()> {
        let tmp = state::Fixture::create();
        let profile = tmp.0.join("profile.json");
        let mut st = Store::default();
        let a = "/Users/demo/a/app";
        let b = "/Users/demo/b/app";
        st.new_chat(b);
        st.new_chat(a);
        st.chat().hidden = true;
        let hidden = st.active.clone();
        st.new_chat(a);
        st.chat().draft = "черновик".into();
        let active = st.active.clone();
        st.archive_project(a)?;
        assert!(st.current().root.is_empty());
        assert!(st.projects.iter().any(|p| p == b));
        assert!(!st.projects.iter().any(|p| p == a));
        st.active = active.clone();
        st.projects.push(a.into());
        st.save(&profile)?;
        let mut st = Store::load(&profile)?;
        assert!(st.current().root.is_empty());
        assert!(st.is_archived(a));
        assert!(!st.projects.iter().any(|p| p == a));
        st.restore_project(a)?;
        assert_eq!(st.projects[0], a);
        assert!(st.chats.iter().any(|c| c.id == hidden && c.hidden));
        assert!(st
            .chats
            .iter()
            .any(|c| c.id == active && !c.hidden && c.draft == "черновик"));
        Ok(())
    }

    #[test]
    fn codex_group_and_single_reopen() -> R<()> {
        let mut st = Store::default();
        let a = "/Users/demo/Codex/one/new-chat";
        let b = "/Users/demo/Codex/two/new-chat-2";
        let real = "/Users/demo/Codex/real";
        for root in [a, b, real] {
            st.new_chat(root);
        }
        st.archive_project("@codex")?;
        assert!(st.is_archived(a) && st.is_archived(b));
        assert_eq!(st.current().root, real);
        assert!(st.archive_project(a).is_err());
        st.new_chat(b);
        assert!(st.is_archived(a) && !st.is_archived(b));
        st.restore_project("@codex")?;
        assert!(st.archived_projects.is_empty());
        assert_eq!(st.current().root, b);
        Ok(())
    }
}
