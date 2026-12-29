// WebKit ranges count UTF-16 code units. Case folds can expand to several code points.
pub fn matches(text: &str, needle: &str) -> Vec<(usize, usize)> {
    let needle = needle.trim().to_lowercase();
    if needle.is_empty() {
        return vec![];
    }
    let mut lower = String::new();
    let mut at = Vec::new();
    let mut pos = 0;
    for ch in text.chars() {
        at.push((lower.len(), pos));
        lower.extend(ch.to_lowercase());
        pos += ch.len_utf16()
    }
    at.push((lower.len(), pos));
    let offset = |byte| {
        at.binary_search_by_key(&byte, |x| x.0)
            .ok()
            .map(|n| at[n].1)
    };
    lower
        .match_indices(&needle)
        .filter_map(|(start, _)| Some((offset(start)?, offset(start + needle.len())?)))
        .take(2000)
        .collect()
}
#[test]
fn russian() {
    assert_eq!(matches("🐈 Тест, тест!", "ТЕСТ"), [(3, 7), (9, 13)]);
    assert!(matches("abc", " ").is_empty());
    assert!(matches("abc", "z").is_empty())
}
