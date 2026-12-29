use super::Connection;
pub fn legacy_key(_: &Connection) -> Option<(&'static str, &'static str)> {
    None
}
