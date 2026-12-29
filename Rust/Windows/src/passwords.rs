use super::*;
use windows_sys::Win32::Security::Credentials::*;
#[derive(Debug)]
pub struct Error(i32);
impl Error {
    pub fn code(&self) -> i32 {
        if self.0 == 1168 {
            -25300
        } else {
            self.0
        }
    }
}
impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        write!(
            f,
            "Windows Credential Manager: {}",
            std::io::Error::from_raw_os_error(self.0)
        )
    }
}
impl std::error::Error for Error {}
fn last() -> Error {
    Error(std::io::Error::last_os_error().raw_os_error().unwrap_or(1))
}
fn target(service: &str, id: &str) -> Result<Vec<u16>, Error> {
    if service != SERVICE || id.contains('\0') {
        return Err(Error(87));
    }
    Ok(format!("Chernushka Rust/{id}\0").encode_utf16().collect())
}
pub fn get_generic_password(service: &str, id: &str) -> Result<Vec<u8>, Error> {
    let t = target(service, id)?;
    let mut ptr = std::ptr::null_mut();
    unsafe {
        if CredReadW(t.as_ptr(), CRED_TYPE_GENERIC, 0, &mut ptr) == 0 {
            return Err(last());
        }
        let n = (*ptr).CredentialBlobSize as usize;
        let value = if n == 0 {
            vec![]
        } else {
            std::slice::from_raw_parts((*ptr).CredentialBlob, n).to_vec()
        };
        CredFree(ptr.cast());
        Ok(value)
    }
}
pub fn delete_generic_password(service: &str, id: &str) -> Result<(), Error> {
    let t = target(service, id)?;
    if unsafe { CredDeleteW(t.as_ptr(), CRED_TYPE_GENERIC, 0) } == 0 {
        return Err(last());
    }
    Ok(())
}
pub(crate) fn choose(c: &Connection, value: &str) -> R<bool> {
    let key = value.trim();
    if key.is_empty() || key.len() > 2560 || key.chars().any(char::is_control) {
        return fail("Проверьте API-ключ");
    }
    let mut t = target(SERVICE, &c.id)?;
    let mut user: Vec<_> = format!("{}\0", c.name).encode_utf16().collect();
    let cred = CREDENTIALW {
        Type: CRED_TYPE_GENERIC,
        TargetName: t.as_mut_ptr(),
        UserName: user.as_mut_ptr(),
        CredentialBlob: key.as_ptr() as *mut u8,
        CredentialBlobSize: key.len() as u32,
        Persist: CRED_PERSIST_LOCAL_MACHINE,
        ..Default::default()
    };
    if unsafe { CredWriteW(&cred, 0) } == 0 {
        return Err(last().into());
    }
    Ok(true)
}
pub(crate) fn open(_: bool) -> R<()> {
    Command::new(
        PathBuf::from(std::env::var_os("SystemRoot").ok_or("SystemRoot")?)
            .join("System32/control.exe"),
    )
    .args(["/name", "Microsoft.CredentialManager"])
    .spawn()?;
    Ok(())
}
