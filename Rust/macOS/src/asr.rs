use super::*;
use std::io::Read;
use tinyasr::{Files, Models, Transcription};

fn pcm(wav: &[u8]) -> R<Vec<f32>> {
    if !wav.starts_with(b"RIFF") || wav.get(8..12) != Some(b"WAVE") {
        return fail("Ожидается запись WAV");
    }
    let mut rest = &wav[12..];
    let mut valid = false;
    while rest.len() >= 8 {
        let n = u32::from_le_bytes(rest[4..8].try_into()?) as usize;
        let chunk = rest.get(8..8 + n).ok_or("Неполная запись WAV")?;
        match &rest[..4] {
            b"fmt " if n >= 16 => {
                valid = (chunk[..2] == [1, 0]
                    || (chunk[..2] == [254, 255] && n >= 40 && chunk[24..26] == [1, 0]))
                    && chunk[2..4] == [1, 0]
                    && chunk[4..8] == 16000u32.to_le_bytes()
                    && chunk[14..16] == [16, 0];
            }
            b"data" if valid && n > 0 && n % 2 == 0 => {
                return Ok(chunk
                    .chunks_exact(2)
                    .map(|p| i16::from_le_bytes([p[0], p[1]]) as f32 / 32768.)
                    .collect());
            }
            _ => {}
        }
        rest = rest.get(8 + n + (n % 2)..).unwrap_or_default();
    }
    fail("Нужна запись PCM 16 бит, моно, 16 кГц")
}

fn unpack(bytes: &[u8]) -> R<Vec<u8>> {
    let mut buf = Vec::new();
    flate2::read::GzDecoder::new(bytes).read_to_end(&mut buf)?;
    Ok(buf)
}

pub fn recognize(file: &str, locale: &str, stop: &AtomicBool) -> R<String> {
    let samples = pcm(&fs::read(file)?)?;
    let check = || -> R<()> {
        if stop.load(Ordering::Relaxed) {
            fail("Остановлено")
        } else {
            Ok(())
        }
    };
    check()?;
    let mut models = Models::load(Files {
        asr: &unpack(include_bytes!("../vendor/tinyasr/models/en-ru-uk.tzf.gz"))?,
        vad: &unpack(include_bytes!(
            "../vendor/tinyasr/models/silero_vad.onnx.gz"
        ))?,
    })?;
    check()?;
    models.set_threads(std::thread::available_parallelism().map_or(2, |n| n.get().min(4)));
    let lang = locale.split('-').next().unwrap_or("ru");
    let mut decoder = Transcription::new(&models, lang, tinyasr::DEFAULT_BEAM)?;
    decoder.push(&samples);
    decoder.finish();
    let mut text = String::new();
    for words in decoder {
        check()?;
        for word in words {
            if !word.join && !text.is_empty() {
                text.push(' ')
            }
            text.push_str(&word.text);
        }
    }
    if text.trim().is_empty() {
        return fail("Речь не распознана. Попробуйте ещё раз.");
    }
    Ok(text)
}

#[test]
fn rejects_broken_audio() {
    assert!(pcm(b"RIFF0000WAVEdata1234").is_err());
    assert!(pcm(&[]).is_err());
}
#[test]
#[ignore = "requires TEST_WAV"]
fn russian_dictation() -> R<()> {
    let text = recognize(
        &std::env::var("TEST_WAV")?,
        "ru-RU",
        &AtomicBool::new(false),
    )?;
    println!("TinyASR: {text}");
    assert!(text.to_lowercase().contains("код"));
    Ok(())
}
