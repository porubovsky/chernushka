use crate::{fail, Prefs, R};
pub fn preferences(_: &Prefs) -> R<(Prefs, String)> {
    fail("Импорт UserDefaults доступен только на macOS")
}
