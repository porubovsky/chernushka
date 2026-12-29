//! Extract a plain-text excerpt. No DOM, script execution or subrequests.
use super::{fail, short, R};

pub(super) fn excerpt(response: &[u8]) -> R<String> {
    let raw = std::str::from_utf8(response).map_err(|_| "Страница не в UTF-8")?;
    // The final line is curl --write-out, never a header supplied in the body.
    let (body, meta) = raw
        .strip_suffix('\n')
        .and_then(|r| r.rsplit_once('\n'))
        .ok_or("Нет статуса HTTP")?;
    let (status, content) = meta.split_once(' ').ok_or("Нет типа страницы")?;
    if status != "200" {
        return fail("Нужна прямая ссылка на страницу с ответом HTTP 200");
    }
    let mime = content
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if body.len() > 1 << 20 {
        return fail("Страница больше 1 МиБ");
    }
    if body
        .chars()
        .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
    {
        return fail("Ответ содержит двоичные данные");
    }
    let body = body.trim_start_matches('\u{feff}').trim();
    let text = match mime.as_str() {
        "text/html" | "application/xhtml+xml" => html(body),
        "application/json" | "text/json" => {
            // Validate, but keep the original spelling of numbers and strings.
            serde_json::from_str::<serde_json::Value>(body).map_err(|_| "Некорректный JSON")?;
            body.to_owned()
        }
        m if m.starts_with("text/") && m.len() > 5 => body.to_owned(),
        _ => return fail("Поддерживаются только текстовые страницы и JSON"),
    };
    if text.trim().is_empty() {
        return fail("На странице нет доступного текста");
    }
    Ok(short(&text, 8000))
}

fn entity(name: &str) -> Option<char> {
    Some(match name {
        "amp" | "AMP" => '&',
        "lt" | "LT" => '<',
        "gt" | "GT" => '>',
        "quot" | "QUOT" => '"',
        "apos" => '\'',
        "nbsp" | "ensp" | "emsp" | "thinsp" => ' ',
        "laquo" => '«',
        "raquo" => '»',
        "mdash" => '—',
        "ndash" => '–',
        "hellip" => '…',
        "copy" => '©',
        "ldquo" => '“',
        "rdquo" => '”',
        "rsquo" => '’',
        _ => {
            let n = name.strip_prefix('#')?;
            let code = if let Some(hex) = n.strip_prefix(['x', 'X']) {
                u32::from_str_radix(hex, 16).ok()?
            } else {
                n.parse().ok()?
            };
            let ch = char::from_u32(code)?;
            if ch.is_control() {
                ' '
            } else {
                ch
            }
        }
    })
}
fn append(out: &mut String, mut s: &str) {
    while let Some((before, rest)) = s.split_once('&') {
        out.push_str(before);
        if let Some(i) = rest.bytes().take(17).position(|b| b == b';') {
            if let Some(c) = entity(&rest[..i]) {
                out.push(c);
                s = &rest[i + 1..];
                continue;
            }
        }
        out.push('&');
        s = rest;
    }
    out.push_str(s)
}
fn tag_end(tag: &str) -> Option<usize> {
    let mut quote = 0;
    for (i, b) in tag.bytes().enumerate() {
        match b {
            b'>' if quote == 0 => return Some(i + 1),
            b'"' | b'\'' if quote == 0 => quote = b,
            _ if b == quote => quote = 0,
            _ => {}
        }
    }
    None
}
fn html(body: &str) -> String {
    let lower = body.to_ascii_lowercase();
    let mut out = String::new();
    let mut pos = 0;
    while let Some(i) = lower[pos..].find('<') {
        let start = pos + i;
        append(&mut out, &body[pos..start]);
        let rest = &lower[start..];
        if let Some(comment) = rest.strip_prefix("<!--") {
            pos = comment
                .find("-->")
                .map_or(body.len(), |i| start + 4 + i + 3);
            continue;
        }
        let closing = rest.starts_with("</");
        let name = &rest[if closing { 2 } else { 1 }..];
        if !name.starts_with(|c: char| c.is_ascii_alphabetic() || matches!(c, '!' | '?')) {
            out.push('<');
            pos = start + 1;
            continue;
        }
        let name = name
            .split([' ', '\t', '\n', '\r', '/', '>'])
            .next()
            .unwrap_or("");
        let Some(end) = tag_end(rest) else {
            pos = body.len();
            break;
        };
        pos = start + end;
        if !closing && matches!(name, "script" | "style" | "noscript" | "template") {
            let close = format!("</{name}");
            loop {
                let Some(offset) = lower[pos..].find(&close) else {
                    pos = body.len();
                    break;
                };
                pos += offset + close.len();
                if lower[pos..]
                    .starts_with(|c: char| c == '>' || c.is_ascii_whitespace() || c == '/')
                {
                    pos += tag_end(&lower[pos..]).unwrap_or(body.len() - pos);
                    break;
                }
            }
        }
        if !matches!(
            name,
            "a" | "span" | "strong" | "em" | "b" | "i" | "code" | "small" | "sup" | "sub" | "u"
        ) {
            out.push(' ')
        }
    }
    append(&mut out, &body[pos..]);
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn html_without_active_content() {
        let raw = r#"<p data-tip=">">Раз<b>мет</b>ка &amp; &#x41; &#1041;<!--hidden--></p><SCRIPT>1 < 3; "</scripted>"</script><style>css</style><noscript>hidden</noscript>8 < 10<script>ignored"#;
        assert_eq!(html(raw), "Разметка & A Б 8 < 10");
        assert_eq!(
            excerpt(b"<p>Hello</p>\n200 TEXT/HTML; charset=UTF-8\n").unwrap(),
            "Hello"
        );
    }
    #[test]
    fn refuses_redirects_nontext_and_bad_bytes() {
        for raw in [
            b"body\n200 text/html\n302 text/html\n".as_slice(),
            b"body\n200 image/png\n",
            b"\x00\n200 text/plain\n",
            b"\xff\n200 text/plain\n",
            b"bad\n200 application/json\n",
            b"<script>bad</script>\n200 text/html\n",
        ] {
            assert!(excerpt(raw).is_err())
        }
    }
    #[test]
    fn preserves_json_and_limits_plain_text() {
        let json = r#"{"note":"<p>  example","value":12.340}"#;
        assert_eq!(
            excerpt(format!("{json}\n200 application/json\n").as_bytes()).unwrap(),
            json
        );
        assert_eq!(
            excerpt(format!("{}\n200 text/plain\n", "я".repeat(9000)).as_bytes())
                .unwrap()
                .chars()
                .count(),
            8000
        )
    }
}
