//! Codex account image generation over private stdio. No API fallback.
use super::*;
use std::ffi::c_void;
use std::os::unix::fs::DirBuilderExt;
use std::process::ChildStdin;
use std::ptr::null;
type Ref = *const c_void;
#[link(name = "ImageIO", kind = "framework")]
#[link(name = "CoreFoundation", kind = "framework")]
#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CFDataCreate(a: Ref, b: *const u8, n: isize) -> Ref;
    fn CFRelease(v: Ref);
    fn CGImageSourceCreateWithData(data: Ref, options: Ref) -> Ref;
    fn CGImageSourceGetStatus(source: Ref) -> i32;
    fn CGImageSourceGetStatusAtIndex(source: Ref, index: usize) -> i32;
    fn CGImageSourceCreateImageAtIndex(source: Ref, index: usize, options: Ref) -> Ref;
    fn CGImageGetWidth(image: Ref) -> usize;
    fn CGImageGetHeight(image: Ref) -> usize;
}
fn validate(bytes: &[u8]) -> R<&'static str> {
    let ext = api::format(bytes)?;
    unsafe {
        let data = CFDataCreate(null(), bytes.as_ptr(), bytes.len() as isize);
        if data.is_null() {
            return fail("Недостаточно памяти для изображения");
        }
        let source = CGImageSourceCreateWithData(data, null());
        CFRelease(data);
        if source.is_null() {
            return fail("Не удалось прочитать изображение");
        }
        let image = CGImageSourceCreateImageAtIndex(source, 0, null());
        let valid = !image.is_null()
            && (1..=8192).contains(&CGImageGetWidth(image))
            && (1..=8192).contains(&CGImageGetHeight(image))
            && CGImageSourceGetStatus(source) == 0
            && CGImageSourceGetStatusAtIndex(source, 0) == 0;
        if !image.is_null() {
            CFRelease(image)
        }
        CFRelease(source);
        if !valid {
            return fail("Повреждённое изображение или размер больше 8192 пикселей");
        }
    }
    Ok(ext)
}
struct Temp(PathBuf);
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn send(j: &Job, w: &mut Option<ChildStdin>, v: Value) -> R<()> {
    let stdin = w.as_mut().ok_or("Codex закрыл канал")?;
    let buf = format!("{v}\n");
    let mut rest = buf.as_bytes();
    while !rest.is_empty() {
        j.check()?;
        match stdin.write(rest) {
            Ok(0) => return fail("Codex закрыл ввод"),
            Ok(n) => rest = &rest[n..],
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted
                ) =>
            {
                thread::sleep(std::time::Duration::from_millis(8))
            }
            Err(e) => return Err(e.into()),
        }
    }
    Ok(())
}
const MAX: u64 = 24 << 20;
fn result(item: &Value, temp: &Path, thread_id: &str) -> R<Vec<u8>> {
    if let Some(b64) = item["result"].as_str() {
        if b64.len() <= ((MAX as usize + 2) / 3) * 4 {
            if let Ok(bytes) = B64.decode(b64) {
                if !bytes.is_empty() && bytes.len() <= MAX as usize {
                    return Ok(bytes);
                }
            }
        }
    }
    let path = Path::new(s(&item["savedPath"]));
    if !path.is_absolute() || !fs::symlink_metadata(path)?.is_file() {
        return fail("Нет файла картинки");
    }
    let path = path.canonicalize()?;
    let base = std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| home().join(".codex"));
    let generated = base.join("generated_images").join(thread_id);
    if !path.starts_with(temp.canonicalize()?) && !path.starts_with(&generated) {
        return fail("Неожиданный путь к результату Codex");
    }
    read(&path, MAX)
}
pub fn generate(j: &Job, prompt: &str) -> R<Turn> {
    if j.helper || j.c.protocol != "codex" || j.c.use_key || !j.p.image_mode {
        return fail("Для изображений Codex нужен вход через ChatGPT");
    }
    j.check()?;
    let exe = if j.c.executable.is_empty() {
        "codex"
    } else {
        j.c.executable.as_str()
    };
    if exe.contains('/') && !Path::new(exe).is_absolute() {
        return fail("Укажите полный путь Codex");
    }
    let dir = std::env::temp_dir().join(format!("chernushka-image-{}", id()));
    fs::DirBuilder::new().mode(0o700).create(&dir)?;
    let temp = Temp(dir);
    let mut input = vec![json!({"type":"text","text":prompt,"text_elements":[]})];
    if !j.p.reference.is_empty() {
        let bytes = read(Path::new(&j.p.reference), 10 << 20)?;
        let ext = validate(&bytes)?;
        let file = temp.0.join(format!("reference.{ext}"));
        write(&file, &bytes, None)?;
        input.push(json!({"type":"localImage","path":file}));
    }
    let mut cmd = command(exe, &temp.0);
    cmd.args([
        "app-server",
        "-c",
        r#"model_provider="openai""#,
        "--enable",
        "image_generation",
        "--disable",
        "shell_tool",
        "--disable",
        "computer_use",
        "-c",
        "mcp_servers={}",
        "-c",
        r#"web_search="disabled""#,
    ]);
    let init = json!({"id":1,"method":"initialize","params":{"clientInfo":{"name":"chernushka","title":"Chernushka","version":env!("CARGO_PKG_VERSION")},"capabilities":{"experimentalApi":false}}});
    let mut expected = 1u64;
    let mut tid = String::new();
    let mut image = None;
    let mut done = false;
    j.progress("Codex · проверка входа ChatGPT");
    process(
        j,
        cmd,
        format!("{init}\n").into_bytes(),
        true,
        96 << 20,
        |line, w| {
            if done || line.is_empty() {
                return Ok(());
            }
            let v: Value = serde_json::from_slice(line)?;
            if v["id"].is_number() && v["method"].is_null() && v["id"] == expected {
                if !v["error"].is_null() {
                    return fail("Codex отклонил запрос. Проверьте версию CLI и доступность генерации по подписке.");
                }
                let response = &v["result"];
                match expected {
                    1 => {
                        send(j, w, json!({"method":"initialized"}))?;
                        send(
                            j,
                            w,
                            json!({"id":2,"method":"account/read","params":{"refreshToken":false}}),
                        )?;
                    }
                    2 => {
                        if !matches!(
                            s(&response["account"]["type"]),
                            "chatgpt" | "chatgptAuthTokens"
                        ) {
                            return fail(
                                "Войдите в ChatGPT через Codex. Запрос по API не отправлен.",
                            );
                        }
                        send(
                            j,
                            w,
                            json!({"id":3,"method":"thread/start","params":{"cwd":temp.0,"sandbox":"read-only","ephemeral":true,"approvalPolicy":"never","developerInstructions":"Generate exactly one image with the built-in image generation tool. Use the supplied reference if present. The app saves the result. Do not call other tools, read files, run shell commands or access external services."}}),
                        )?;
                    }
                    3 => {
                        tid = s(&response["thread"]["id"]).to_owned();
                        if uuid::Uuid::parse_str(&tid).is_err() {
                            return fail("Нет идентификатора сессии Codex");
                        }
                        j.progress("Codex · создание изображения");
                        send(
                            j,
                            w,
                            json!({"id":4,"method":"turn/start","params":{"threadId":tid,"input":input}}),
                        )?;
                    }
                    _ => {}
                }
                expected += 1;
            } else if !v["id"].is_null() && v["method"].is_string() {
                return fail("Внешние инструменты при генерации отключены");
            } else if !tid.is_empty() && v["params"]["threadId"] == tid {
                let p = &v["params"];
                match s(&v["method"]) {
                    "item/completed" if p["item"]["type"] == "imageGeneration" => {
                        image = Some(result(&p["item"], &temp.0, &tid)?)
                    }
                    "turn/completed" => {
                        if p["turn"]["status"] != "completed" {
                            return fail("Codex не завершил генерацию изображения");
                        }
                        done = true;
                        w.take();
                    }
                    _ => {}
                }
            }
            Ok(())
        },
    )?;
    if !done {
        return fail("Codex прервал генерацию");
    }
    let bytes = image.ok_or("Codex завершил запрос без изображения")?;
    let ext = validate(&bytes)?;
    let path = j.root.join(format!("Chernushka-{}.{ext}", id()));
    j.check()?;
    write(&path, &bytes, None)?;
    Ok(Turn {
        answer: format!("Сохранено · {}", path.display()),
        image: path.display().to_string(),
        ..Default::default()
    })
}
