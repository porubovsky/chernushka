//! Native, user-initiated password entry. The web view never receives the key.
//! An ad-hoc app cannot claim the providers' associated webcredentials domains.
//! Use AppKit's Password AutoFill field and let the user choose a source.
use super::{api, fail, runner, Connection, R, SERVICE};
use objc::{
    runtime::{Object, BOOL, NO},
    Encode, Encoding,
};
use std::{os::unix::fs::PermissionsExt, path::Path};

type Obj = *mut Object;
const UTF8: usize = 4;
#[link(name = "AppKit", kind = "framework")]
extern "C" {
    static NSTextContentTypePassword: Obj;
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Size(f64, f64);
unsafe impl Encode for Size {
    fn encode() -> Encoding {
        unsafe { Encoding::from_str("{CGSize=dd}") }
    }
}

fn tr(english: bool, ru: &'static str, en: &'static str) -> &'static str {
    if english {
        en
    } else {
        ru
    }
}

unsafe fn ns(text: &str) -> Obj {
    let a: Obj = msg_send![class!(NSString), alloc];
    let a: Obj = msg_send![a,initWithBytes:text.as_ptr() length:text.len() encoding:UTF8];
    msg_send![a, autorelease]
}

fn main_thread() -> R<()> {
    let main: BOOL = unsafe { msg_send![class!(NSThread), isMainThread] };
    if main == NO {
        return fail("AppKit requires the main thread");
    }
    Ok(())
}

/// Open the OS-owned app on Sequoia and later, or Passwords settings on older systems.
pub fn open(english: bool) -> R<()> {
    main_thread()?;
    unsafe {
        let workspace: Obj = msg_send![class!(NSWorkspace), sharedWorkspace];
        let path = "/System/Applications/Passwords.app";
        let url: Obj = if Path::new(path).is_dir() {
            msg_send![class!(NSURL),fileURLWithPath:ns(path)]
        } else {
            msg_send![class!(NSURL),URLWithString:ns("x-apple.systempreferences:com.apple.Passwords")]
        };
        if !url.is_null() {
            let opened: BOOL = msg_send![workspace,openURL:url];
            if opened != NO {
                return Ok(());
            }
        }
    }
    fail(tr(
        english,
        "Не удалось открыть «Пароли». Откройте раздел «Пароли» в Системных настройках.",
        "Unable to open Passwords. Open Passwords in System Settings.",
    ))
}

// Mirror runner's effective PATH. Never run the executable to obtain its identity.
fn destination(c: &Connection, english: bool) -> R<String> {
    if !c.cli() {
        if !api::endpoint(&c.url) {
            return fail(tr(
                english,
                "Сначала сохраните адрес API.",
                "Save the API URL first.",
            ));
        }
        return Ok(format!("API · {}", c.url));
    }
    let exe = if !c.executable.is_empty() {
        if !Path::new(&c.executable).is_absolute() {
            return fail(tr(
                english,
                "Укажите полный путь CLI.",
                "Use an absolute CLI path.",
            ));
        }
        c.executable.clone()
    } else {
        let name = match c.protocol.as_str() {
            "codex" => "codex",
            "agy" => "agy",
            _ => "claude",
        };
        let cmd = runner::command(name, Path::new("/"));
        let path = cmd
            .get_envs()
            .find_map(|(k, v)| if k == "PATH" { v } else { None });
        path.and_then(|path| {
            std::env::split_paths(path).map(|p| p.join(name)).find(|p| {
                p.metadata()
                    .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
            })
        })
        .map(|p| p.display().to_string())
        .unwrap_or_else(|| {
            format!(
                "{name} · {}",
                tr(english, "не найден в PATH", "not found in PATH")
            )
        })
    };
    let provider = match c.protocol.as_str() {
        "ds-claude" => "\nAPI · https://api.deepseek.com/anthropic",
        "or-claude" => "\nAPI · https://openrouter.ai/api",
        _ => "",
    };
    Ok(format!("CLI · {exe}{provider}"))
}

fn validate(raw: &str, english: bool) -> R<&str> {
    let value = raw.trim();
    if value.is_empty() || value.len() > 16384 || value.chars().any(char::is_control) {
        return fail(tr(
            english,
            "Укажите непустой однострочный API-ключ.",
            "Enter a nonempty single-line API key.",
        ));
    }
    Ok(value)
}

// Borrow NSString's UTF-8 buffer only for the synchronous Keychain operation.
// Do not use the clipboard or expose credentials to logs, events, or app state.
unsafe fn store(field: Obj, account: &str, english: bool) -> R<()> {
    let string: Obj = msg_send![field, stringValue];
    let len: usize = msg_send![string,lengthOfBytesUsingEncoding:UTF8];
    let ptr: *const u8 = msg_send![string, UTF8String];
    if ptr.is_null() {
        return fail(tr(english, "Ошибка чтения поля.", "Cannot read the field."));
    }
    let raw = std::str::from_utf8(std::slice::from_raw_parts(ptr, len))?;
    security_framework::passwords::set_generic_password(
        SERVICE,
        account,
        validate(raw, english)?.as_bytes(),
    )?;
    Ok(())
}

/// Only call in response to a user gesture, with the saved connection.
/// True means the app's own generic password was saved. False means cancelled.
pub fn choose(c: &Connection, english: bool) -> R<bool> {
    main_thread()?;
    let target = destination(c, english)?;
    let info=tr(english,
        "Выберите API-ключ через автозаполнение macOS, если оно доступно, или вставьте его вручную. Сохранение заменит ключ этого подключения в Связке ключей.",
        "Choose an API key with macOS AutoFill if available, or paste it here. Saving replaces this connection’s key in Keychain.");
    let details = format!("{target}\n\n{info}");
    let title = format!("{} · {}", tr(english, "Ключ API", "API key"), c.name);
    unsafe {
        let alert: Obj = msg_send![class!(NSAlert), new];
        let field: Obj = msg_send![class!(NSSecureTextField), new];
        let _: () = msg_send![field,setFrameSize:Size(360.,26.)];
        let _: () = msg_send![field,setContentType:NSTextContentTypePassword];
        let _: () = msg_send![field,setPlaceholderString:ns(tr(english,"Ключ API","API key"))];
        let _: () = msg_send![alert,setMessageText:ns(&title)];
        let _: () = msg_send![alert,setInformativeText:ns(&details)];
        let _: () = msg_send![alert,setAccessoryView:field];
        let _: Obj = msg_send![alert,addButtonWithTitle:ns(tr(english,"Сохранить","Save"))];
        let cancel: Obj = msg_send![alert,addButtonWithTitle:ns(tr(english,"Отмена","Cancel"))];
        let _: () = msg_send![cancel,setKeyEquivalent:ns("\u{1b}")];
        let _: Obj =
            msg_send![alert,addButtonWithTitle:ns(tr(english,"Открыть «Пароли»","Open Passwords"))];
        let win: Obj = msg_send![alert, window];
        let _: () = msg_send![win,setInitialFirstResponder:field];
        let result = loop {
            let code: isize = msg_send![alert, runModal];
            match code {
                1000 => break store(field, &c.id, english).map(|_| true),
                1002 => {
                    if let Err(err) = open(english) {
                        break Err(err);
                    }
                }
                _ => break Ok(false),
            }
        };
        let _: () = msg_send![field,setStringValue:ns("")];
        let _: () = msg_send![field, release];
        let _: () = msg_send![alert, release];
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_empty_multiline_and_embedded_nul() {
        assert_eq!(validate("  example\n", false).unwrap(), "example");
        for bad in ["", "  ", "a\nb", "a\0b"] {
            assert!(validate(bad, true).is_err());
        }
    }
    #[test]
    fn shows_actual_destination() {
        let mut c = Connection {
            protocol: "openai".into(),
            url: "https://example.org/v1".into(),
            ..Default::default()
        };
        assert_eq!(
            destination(&c, false).unwrap(),
            "API · https://example.org/v1"
        );
        c.protocol = "ds-claude".into();
        c.executable = "/example/claude".into();
        let label = destination(&c, false).unwrap();
        assert!(label.contains("/example/claude") && label.contains("api.deepseek.com"));
        c.executable = "relative".into();
        assert!(destination(&c, false).is_err());
    }
}
