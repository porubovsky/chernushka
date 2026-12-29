use super::*;
pub fn binding(_: &Connection) -> R<(String, String)> {
    fail("Связка ключей macOS недоступна на Windows")
}
