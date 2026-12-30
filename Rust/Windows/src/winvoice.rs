//! WinMM records PCM into one bounded buffer, retained until the driver releases it.
use super::*;
use std::mem::size_of;

#[repr(C, packed(1))]
struct Format {
    encoding: u16,
    channels: u16,
    rate: u32,
    bytes_per_sec: u32,
    align: u16,
    bits: u16,
    extra: u16,
}
#[repr(C)]
struct Header {
    data: *mut u8,
    capacity: u32,
    recorded: u32,
    user: usize,
    flags: u32,
    loops: u32,
    next: usize,
    reserved: usize,
}

#[link(name = "winmm")]
extern "system" {
    fn waveInOpen(
        device: *mut usize,
        index: u32,
        format: *const Format,
        callback: usize,
        instance: usize,
        flags: u32,
    ) -> u32;
    fn waveInPrepareHeader(device: usize, h: *mut Header, size: u32) -> u32;
    fn waveInAddBuffer(device: usize, h: *mut Header, size: u32) -> u32;
    fn waveInStart(device: usize) -> u32;
    fn waveInReset(device: usize) -> u32;
    fn waveInUnprepareHeader(device: usize, h: *mut Header, size: u32) -> u32;
    fn waveInClose(device: usize) -> u32;
}
struct Buffer {
    header: Box<Header>,
    data: Box<[u8]>,
}
pub struct Voice {
    pub recording: bool,
    pub start: Instant,
    device: usize,
    prepared: bool,
    buffer: Option<Buffer>,
}
const HEADER: u32 = size_of::<Header>() as u32;
fn check(code: u32) -> R<()> {
    if code == 0 {
        Ok(())
    } else {
        Err(format!("Микрофон недоступен (WinMM {code}). Проверьте устройство ввода и доступ классических приложений к микрофону в Windows.").into())
    }
}
impl Voice {
    pub fn start() -> R<Self> {
        let format = Format {
            encoding: 1,
            channels: 1,
            rate: 16000,
            bytes_per_sec: 32000,
            align: 2,
            bits: 16,
            extra: 0,
        };
        let mut data = vec![0u8; 56 * 32000].into_boxed_slice();
        let mut header = Box::new(Header {
            data: data.as_mut_ptr(),
            capacity: data.len() as u32,
            recorded: 0,
            user: 0,
            flags: 0,
            loops: 0,
            next: 0,
            reserved: 0,
        });
        let h = &mut *header as *mut Header;
        let mut device = 0;
        // CALLBACK_NULL. Both allocations stay at fixed addresses through reset/unprepare.
        unsafe {
            check(waveInOpen(&mut device, u32::MAX, &format, 0, 0, 0))?;
        }
        let mut v = Self {
            recording: true,
            start: Instant::now(),
            device,
            prepared: false,
            buffer: Some(Buffer { data, header }),
        };
        unsafe {
            check(waveInPrepareHeader(device, h, HEADER))?;
            v.prepared = true;
            check(waveInAddBuffer(device, h, HEADER))?;
            check(waveInStart(device))?;
        }
        Ok(v)
    }
    fn release(&mut self) -> R<()> {
        if self.device == 0 {
            return Ok(());
        }
        unsafe {
            if self.prepared {
                check(waveInReset(self.device))?;
                let h = &mut *self.buffer.as_mut().unwrap().header;
                check(waveInUnprepareHeader(self.device, h, HEADER))?;
                self.prepared = false;
            }
            check(waveInClose(self.device))?;
        }
        self.device = 0;
        Ok(())
    }
    pub fn finish(&mut self, j: Job) -> R<()> {
        if !self.recording {
            return Ok(());
        }
        self.recording = false;
        self.release()?;
        let buf = self.buffer.take().unwrap();
        let n = (buf.header.recorded as usize).min(buf.data.len()) & !1;
        if n == 0 {
            return fail("Нет звука с микрофона");
        }
        let bytes = wav(&buf.data[..n]);
        thread::Builder::new().spawn(move || {
            let result = (|| -> R<String> {
                j.check()?;
                let dir = data().join(id());
                fs::create_dir(&dir)?;
                let file = dir.join("speech.wav");
                let r = (|| {
                    fs::write(&file, bytes)?;
                    transcribe(&j, file.to_str().ok_or("Недопустимый путь записи")?)
                })();
                let _ = fs::remove_file(&file);
                let _ = fs::remove_file(dir.join("speech.wav.txt"));
                let _ = fs::remove_dir(dir);
                r
            })();
            let e = match result {
                Ok(t) if t.is_empty() => Event::Error("Речь не распознана".into()),
                Ok(t) => Event::Speech(t),
                Err(e) => Event::Error(e.to_string()),
            };
            let _ = j.tx.send(Event::Voice(j.stop.clone(), Box::new(e)));
        })?;
        Ok(())
    }
}
impl Drop for Voice {
    fn drop(&mut self) {
        if self.release().is_err() && self.prepared {
            // The driver still owns this allocation. Freeing it could corrupt memory.
            std::mem::forget(self.buffer.take());
        }
    }
}
fn wav(samples: &[u8]) -> Vec<u8> {
    let n = samples.len() as u32;
    let mut out = Vec::with_capacity(samples.len() + 44);
    out.extend(b"RIFF");
    out.extend((36 + n).to_le_bytes());
    out.extend(b"WAVEfmt ");
    out.extend(16u32.to_le_bytes());
    out.extend([1, 0, 1, 0]);
    out.extend(16000u32.to_le_bytes());
    out.extend(32000u32.to_le_bytes());
    out.extend([2, 0, 16, 0]);
    out.extend(b"data");
    out.extend(n.to_le_bytes());
    out.extend(samples);
    out
}
pub fn whisper_exe() -> R<String> {
    let mut dirs = vec![data().join("Voice")];
    if let Some(dir) = std::env::current_exe()?.parent() {
        dirs.push(dir.join("Voice"));
        dirs.push(dir.into());
    }
    let exe = dirs
        .into_iter()
        .map(|d| d.join("whisper-cli.exe"))
        .find(|p| p.is_file())
        .or_else(|| runner::resolve_program("whisper-cli.exe"))
        .ok_or(
            "Не найден whisper-cli.exe. Поместите whisper.cpp в папку Voice рядом с программой или выберите «Диктовка Windows» в настройках.",
        )?;
    Ok(exe.display().to_string())
}
pub fn transcribe(j: &Job, file: &str) -> R<String> {
    #[cfg(feature = "dictation")]
    if j.p.voice == "tinyasr" {
        return asr::recognize(file, &j.p.lang, &j.stop);
    }
    let mut cmd = command(
        &whisper_exe()?,
        Path::new(file).parent().ok_or("Нет папки аудио")?,
    );
    cmd.args([
        "-m",
        &j.p.whisper_model,
        "-l",
        j.p.lang.split('-').next().unwrap_or("ru"),
        "-f",
        file,
        "-otxt",
        "-of",
        file,
    ]);
    capture(j, cmd, 1 << 20)?;
    Ok(fs::read_to_string(format!("{file}.txt"))?.trim().to_owned())
}
#[test]
fn mono_16k_pcm_header() {
    let bytes = wav(&[1, 2, 3, 4]);
    assert_eq!(&bytes[..4], b"RIFF");
    assert_eq!(bytes.len(), 48);
    assert_eq!(&bytes[4..8], &40u32.to_le_bytes());
    assert_eq!(&bytes[24..28], &16000u32.to_le_bytes());
    assert_eq!(&bytes[40..], &[4, 0, 0, 0, 1, 2, 3, 4]);
}

pub fn system_dictation(en: bool) -> R<()> {
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::*,
        WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId},
    };
    let key = |vk, flags| INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT { wVk: vk, dwFlags: flags, ..Default::default() },
        },
    };
    let keys = [
        key(VK_LWIN, KEYEVENTF_EXTENDEDKEY),
        key(VK_H, 0),
        key(VK_H, KEYEVENTF_KEYUP),
        key(VK_LWIN, KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP),
    ];
    let mut pid = 0;
    unsafe {
        GetWindowThreadProcessId(GetForegroundWindow(), &mut pid);
        if pid == std::process::id()
            && [VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN, VK_H]
                .iter().all(|vk| GetAsyncKeyState(*vk as i32) >= 0)
            && SendInput(4, keys.as_ptr(), size_of::<INPUT>() as i32) == 4
        {
            return Ok(());
        }
    }
    fail(if en { "Focus the prompt and press Win+H." } else { "Щёлкните в поле запроса и нажмите Win+H." })
}
