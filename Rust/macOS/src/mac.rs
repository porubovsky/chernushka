// The Cocoa objects below live on the main thread. All workers communicate through Event.
use super::*;
use block::ConcreteBlock;
use objc::{
    declare::ClassDecl,
    runtime::{Object, Sel, BOOL, NO, YES},
    Encode, Encoding,
};
use std::{
    cell::RefCell,
    ffi::CStr,
    sync::{
        mpsc::{self, Sender},
        OnceLock,
    },
};
#[link(name = "AppKit", kind = "framework")]
#[link(name = "WebKit", kind = "framework")]
#[link(name = "AVFoundation", kind = "framework")]
#[link(name = "Speech", kind = "framework")]
extern "C" {}
pub type Obj = *mut Object;
const NIL: Obj = std::ptr::null_mut();
#[derive(Clone, Copy)]
#[repr(C)]
struct Rect(f64, f64, f64, f64);
unsafe impl Encode for Rect {
    fn encode() -> Encoding {
        unsafe { Encoding::from_str("{CGRect={CGPoint=dd}{CGSize=dd}}") }
    }
}
#[derive(Clone, Copy)]
#[repr(C)]
struct Size(f64, f64);
unsafe impl Encode for Size {
    fn encode() -> Encoding {
        unsafe { Encoding::from_str("{CGSize=dd}") }
    }
}
pub static BUS: OnceLock<Sender<Event>> = OnceLock::new();
thread_local! {static APP:RefCell<Option<App>>=const{RefCell::new(None)};}
unsafe fn ns(s: &str) -> Obj {
    let a: Obj = msg_send![class!(NSString), alloc];
    let a: Obj = msg_send![a,initWithBytes:s.as_ptr() length:s.len() encoding:4usize];
    msg_send![a, autorelease]
}
unsafe fn text(o: Obj) -> String {
    if o.is_null() {
        return String::new();
    }
    let ptr: *const libc::c_char = msg_send![o, UTF8String];
    if ptr.is_null() {
        return String::new();
    }
    CStr::from_ptr(ptr).to_string_lossy().to_string()
}
pub fn eval(web: Obj, kind: &str, data: Value) {
    unsafe {
        let script = format!("receive({})", json!([kind, data]));
        let _: () = msg_send![web,evaluateJavaScript:ns(&script) completionHandler:NIL];
    }
}
extern "C" fn message(_: &Object, _: Sel, _ctrl: Obj, msg: Obj) {
    unsafe {
        let frame: Obj = msg_send![msg, frameInfo];
        let main: BOOL = msg_send![frame, isMainFrame];
        if main == NO {
            return;
        }
        let body: Obj = msg_send![msg, body];
        let ok: BOOL = msg_send![body,isKindOfClass:class!(NSString)];
        if ok == NO {
            return;
        }
        if let Ok(v) = serde_json::from_str(&text(body)) {
            send(Event::Ui(v))
        }
    }
}
fn send(e: Event) {
    if let Some(bus) = BUS.get() {
        let _ = bus.send(e);
    }
}
extern "C" fn tick(_: &Object, _: Sel, _timer: Obj) {
    APP.with(|cell| {
        if let Ok(mut a) = cell.try_borrow_mut() {
            if let Some(app) = a.as_mut() {
                app.tick()
            }
        }
    })
}
extern "C" fn may_close(_: &Object, _: Sel, _: Obj) -> BOOL {
    APP.with(|cell| {
        if cell
            .try_borrow()
            .is_ok_and(|a| a.as_ref().is_none_or(|app| app.can_leave_editor()))
        {
            YES
        } else {
            NO
        }
    })
}
extern "C" fn may_quit(o: &Object, s: Sel, a: Obj) -> usize {
    if may_close(o, s, a) == YES {
        1
    } else {
        0
    }
}
extern "C" fn closed(_: &Object, _: Sel, _: Obj) -> BOOL {
    APP.with(|cell| {
        if let Ok(mut a) = cell.try_borrow_mut() {
            if let Some(x) = a.as_mut() {
                x.dirty = false;
                x.close()
            }
        }
    });
    YES
}
extern "C" fn terminating(obj: &Object, sel: Sel, n: Obj) {
    closed(obj, sel, n);
}
unsafe fn menu(app: Obj) {
    let bar: Obj = msg_send![class!(NSMenu), new];
    for (title, items) in [
        (
            "Чернушка",
            vec![("Скрыть", "hide:", "h"), ("Завершить", "terminate:", "q")],
        ),
        (
            "Правка",
            vec![
                ("Отменить", "undo:", "z"),
                ("Повторить", "redo:", "Z"),
                ("Вырезать", "cut:", "x"),
                ("Копировать", "copy:", "c"),
                ("Вставить", "paste:", "v"),
                ("Выделить всё", "selectAll:", "a"),
            ],
        ),
        (
            "Окно",
            vec![
                ("Свернуть", "performMiniaturize:", "m"),
                ("Закрыть", "performClose:", "w"),
            ],
        ),
    ] {
        let root: Obj = msg_send![class!(NSMenuItem), new];
        let sub: Obj = msg_send![class!(NSMenu), alloc];
        let sub: Obj = msg_send![sub,initWithTitle:ns(title)];
        for (label, action, key) in items {
            let _: Obj = msg_send![sub,addItemWithTitle:ns(label) action:Sel::register(action) keyEquivalent:ns(key)];
        }
        let _: () = msg_send![root,setSubmenu:sub];
        let _: () = msg_send![bar,addItem:root];
    }
    let _: () = msg_send![app,setMainMenu:bar];
}
pub fn run(store: Store) -> R<()> {
    unsafe {
        let pool: Obj = msg_send![class!(NSAutoreleasePool), new];
        let app: Obj = msg_send![class!(NSApplication), sharedApplication];
        let _: BOOL = msg_send![app,setActivationPolicy:0isize];
        let mut decl = ClassDecl::new("ChernushkaBridge", class!(NSObject)).unwrap();
        decl.add_method(
            sel!(userContentController:didReceiveScriptMessage:),
            message as extern "C" fn(&Object, Sel, Obj, Obj),
        );
        decl.add_method(sel!(pollRust:), tick as extern "C" fn(&Object, Sel, Obj));
        decl.add_method(
            sel!(applicationShouldTerminateAfterLastWindowClosed:),
            closed as extern "C" fn(&Object, Sel, Obj) -> BOOL,
        );
        decl.add_method(
            sel!(applicationWillTerminate:),
            terminating as extern "C" fn(&Object, Sel, Obj),
        );
        decl.add_method(
            sel!(windowShouldClose:),
            may_close as extern "C" fn(&Object, Sel, Obj) -> BOOL,
        );
        decl.add_method(
            sel!(applicationShouldTerminate:),
            may_quit as extern "C" fn(&Object, Sel, Obj) -> usize,
        );
        let delegate: Obj = msg_send![decl.register(), new];
        let _: () = msg_send![app,setDelegate:delegate];
        let config: Obj = msg_send![class!(WKWebViewConfiguration), new];
        let controller: Obj = msg_send![config, userContentController];
        let _: () = msg_send![controller,addScriptMessageHandler:delegate name:ns("app")];
        let temp: Obj = msg_send![class!(WKWebsiteDataStore), nonPersistentDataStore];
        let _: () = msg_send![config,setWebsiteDataStore:temp];
        let rect = Rect(0., 0., 1320., 790.);
        let w: Obj = msg_send![class!(NSWindow), alloc];
        let win: Obj =
            msg_send![w,initWithContentRect:rect styleMask:15usize backing:2usize defer:NO];
        let _: () = msg_send![win,setDelegate:delegate];
        let _: () = msg_send![win,setContentMinSize:Size(680.,520.)];
        let _: () = msg_send![win,setTitle:ns("Чернушка · Rust")];
        let _: () = msg_send![win,setReleasedWhenClosed:NO];
        let _: () = msg_send![win,setTitlebarAppearsTransparent:YES];
        let _: () = msg_send![win,setTitleVisibility:1isize];
        let web: Obj = msg_send![class!(WKWebView), alloc];
        let web: Obj = msg_send![web,initWithFrame:rect configuration:config];
        let _: () = msg_send![web,setAllowsMagnification:NO];
        let _: () = msg_send![win,setContentView:web];
        let _: () = msg_send![win, center];
        let (tx, rx) = mpsc::channel();
        BUS.set(tx.clone()).ok();
        APP.with(|cell| *cell.borrow_mut() = Some(App::new(web, win, store, tx, rx)));
        let _: Obj = msg_send![class!(NSTimer),scheduledTimerWithTimeInterval:0.06f64 target:delegate selector:sel!(pollRust:) userInfo:NIL repeats:YES];
        menu(app);
        let _: Obj = msg_send![web,loadHTMLString:ns(include_str!("view.html")) baseURL:NIL];
        let _: () = msg_send![win,makeKeyAndOrderFront:NIL];
        let _: () = msg_send![app,activateIgnoringOtherApps:YES];
        let _: () = msg_send![app, run];
        let _: () = msg_send![pool, drain];
        Ok(())
    }
}
pub fn dark(win: Obj, dark: bool) {
    unsafe {
        let style: Obj = msg_send![class!(NSAppearance),appearanceNamed:ns(if dark{"NSAppearanceNameDarkAqua"}else{"NSAppearanceNameAqua"})];
        let _: () = msg_send![win,setAppearance:style];
    }
}
pub fn choose(folder: bool, save: Option<&str>) -> Option<String> {
    unsafe {
        let panel: Obj = if let Some(name) = save {
            let p: Obj = msg_send![class!(NSSavePanel), savePanel];
            let _: () = msg_send![p,setNameFieldStringValue:ns(name)];
            p
        } else {
            let p: Obj = msg_send![class!(NSOpenPanel), openPanel];
            let _: () = msg_send![p,setCanChooseDirectories:if folder{YES}else{NO}];
            let _: () = msg_send![p,setCanChooseFiles:if folder{NO}else{YES}];
            p
        };
        let status: isize = msg_send![panel, runModal];
        if status != 1 {
            return None;
        }
        let url: Obj = msg_send![panel, URL];
        Some(text(msg_send![url, path]))
    }
}
pub fn recover(chats: usize) -> bool {
    unsafe {
        let pool: Obj = msg_send![class!(NSAutoreleasePool), new];
        let app: Obj = msg_send![class!(NSApplication), sharedApplication];
        let _: BOOL = msg_send![app,setActivationPolicy:0isize];
        let ok=alert("Восстановить профиль из резервной копии?",&format!("Основной профиль не читается. В копии чатов — {chats}. Последние изменения могут отсутствовать. Повреждённый файл сохранится отдельно в папке данных Чернушки."),"Восстановить");
        let _: () = msg_send![pool, drain];
        ok
    }
}
pub fn alert(title: &str, details: &str, button: &str) -> bool {
    unsafe {
        let a: Obj = msg_send![class!(NSAlert), new];
        let _: () = msg_send![a,setMessageText:ns(title)];
        let _: () = msg_send![a,setInformativeText:ns(details)];
        let _: Obj = msg_send![a,addButtonWithTitle:ns("Отмена")];
        let _: Obj = msg_send![a,addButtonWithTitle:ns(button)];
        let code: isize = msg_send![a, runModal];
        let _: () = msg_send![a, release];
        code == 1001
    }
}
pub fn reveal(path: &str) {
    unsafe {
        let w: Obj = msg_send![class!(NSWorkspace), sharedWorkspace];
        let _: BOOL = msg_send![w,selectFile:ns(path) inFileViewerRootedAtPath:ns("")];
    }
}
fn voice_event(token: &Arc<AtomicBool>, event: Event) {
    send(Event::Voice(token.clone(), Box::new(event)))
}
pub fn permissions(apple: bool, token: Arc<AtomicBool>) {
    unsafe {
        let recording_token = token.clone();
        let microphone = move || {
            let token = recording_token.clone();
            let callback = ConcreteBlock::new(move |yes: BOOL| {
                if yes == YES {
                    voice_event(&token, Event::Ready)
                } else {
                    voice_event(
                        &token,
                        Event::Error("Разрешите микрофон в настройках macOS".into()),
                    )
                }
            })
            .copy();
            let _: () = msg_send![class!(AVCaptureDevice),requestAccessForMediaType:ns("soun") completionHandler:&*callback];
        };
        if apple {
            let callback = ConcreteBlock::new(move |status: isize| {
                if token.load(Ordering::Relaxed) {
                    return;
                }
                if status == 3 {
                    microphone()
                } else {
                    voice_event(
                        &token,
                        Event::Error("Разрешите распознавание речи в macOS".into()),
                    )
                }
            })
            .copy();
            let _: () = msg_send![class!(SFSpeechRecognizer),requestAuthorization:&*callback];
        } else {
            microphone()
        }
    }
}
pub struct Voice {
    rec: Obj,
    task: Obj,
    pub path: PathBuf,
    pub start: std::time::Instant,
    pub recording: bool,
}
impl Voice {
    pub fn start() -> R<Self> {
        unsafe {
            let dir = data().join(id());
            private(&dir)?;
            let path = dir.join("speech.wav");
            let url: Obj = msg_send![class!(NSURL),fileURLWithPath:ns(&path.to_string_lossy())];
            let settings: Obj = msg_send![class!(NSMutableDictionary), dictionary];
            for (k, v) in [
                ("AVFormatIDKey", 0x6c70636di32),
                ("AVSampleRateKey", 16000),
                ("AVNumberOfChannelsKey", 1),
                ("AVLinearPCMBitDepthKey", 16),
            ] {
                let num: Obj = msg_send![class!(NSNumber),numberWithInt:v];
                let _: () = msg_send![settings,setObject:num forKey:ns(k)];
            }
            let rec: Obj = msg_send![class!(AVAudioRecorder), alloc];
            let rec: Obj = msg_send![rec,initWithURL:url settings:settings error:NIL];
            if rec.is_null() {
                let _ = fs::remove_dir_all(&dir);
                return fail("Не удалось открыть микрофон");
            }
            let ok: BOOL = msg_send![rec,recordForDuration:55f64];
            if ok == NO {
                let _: () = msg_send![rec, release];
                let _ = fs::remove_dir_all(&dir);
                return fail("Ошибка записи");
            }
            Ok(Self {
                rec,
                task: NIL,
                path,
                start: std::time::Instant::now(),
                recording: true,
            })
        }
    }
    pub fn finish(&mut self, j: Job) -> R<()> {
        unsafe {
            if !self.recording {
                return Ok(());
            }
            self.recording = false;
            let _: () = msg_send![self.rec, stop];
            if j.p.voice != "apple" {
                let file = self.path.to_string_lossy().to_string();
                thread::spawn(move || match transcribe(&j, &file) {
                    Ok(t) => voice_event(&j.stop, Event::Speech(t)),
                    Err(e) => voice_event(&j.stop, Event::Error(e.to_string())),
                });
                return Ok(());
            }
            let loc: Obj = msg_send![class!(NSLocale),localeWithLocaleIdentifier:ns(&j.p.lang)];
            let speech: Obj = msg_send![class!(SFSpeechRecognizer), alloc];
            let speech: Obj = msg_send![speech,initWithLocale:loc];
            if speech.is_null() {
                return fail("Недоступен язык");
            }
            let url: Obj =
                msg_send![class!(NSURL),fileURLWithPath:ns(&self.path.to_string_lossy())];
            let req: Obj = msg_send![class!(SFSpeechURLRecognitionRequest), alloc];
            let req: Obj = msg_send![req,initWithURL:url];
            let _: () = msg_send![req,setRequiresOnDeviceRecognition:if j.p.local{YES}else{NO}];
            let _: () = msg_send![req,setShouldReportPartialResults:NO];
            let cb = ConcreteBlock::new(move |result: Obj, error: Obj| {
                if !error.is_null() {
                    voice_event(
                        &j.stop,
                        Event::Error(text(msg_send![error, localizedDescription])),
                    )
                } else if !result.is_null() {
                    let ok: BOOL = msg_send![result, isFinal];
                    if ok == YES {
                        let tr: Obj = msg_send![result, bestTranscription];
                        voice_event(&j.stop, Event::Speech(text(msg_send![tr, formattedString])))
                    }
                }
            })
            .copy();
            let task: Obj = msg_send![speech,recognitionTaskWithRequest:req resultHandler:&*cb];
            self.task = msg_send![task, retain];
            let _: () = msg_send![speech, release];
            let _: () = msg_send![req, release];
            Ok(())
        }
    }
}
impl Drop for Voice {
    fn drop(&mut self) {
        unsafe {
            if self.recording {
                let _: () = msg_send![self.rec, stop];
            }
            let _: () = msg_send![self.rec, release];
            if !self.task.is_null() {
                let _: () = msg_send![self.task, cancel];
                let _: () = msg_send![self.task, release];
            }
            if let Some(dir) = self.path.parent() {
                let _ = fs::remove_dir_all(dir);
            }
        }
    }
}
pub fn whisper_exe() -> R<String> {
    use std::os::unix::fs::PermissionsExt;
    for path in [
        home().join("Library/Application Support/Chernushka/Voice/whisper-cli"),
        PathBuf::from("/opt/homebrew/bin/whisper-cli"),
        PathBuf::from("/usr/local/bin/whisper-cli"),
        home().join(".local/bin/whisper-cli"),
    ] {
        if path
            .metadata()
            .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        {
            return Ok(path.display().to_string());
        }
    }
    fail("Не найден whisper-cli. Установите whisper.cpp и повторите запись.")
}
pub fn transcribe(j: &Job, file: &str) -> R<String> {
    #[cfg(feature = "dictation")]
    if j.p.voice == "tinyasr" {
        return asr::recognize(file, &j.p.lang, &j.stop);
    }
    let exe = whisper_exe()?;
    let mut cmd = command(&exe, Path::new(file).parent().ok_or("Нет папки аудио")?);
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
pub fn copy(value: &str) {
    unsafe {
        let p: Obj = msg_send![class!(NSPasteboard), generalPasteboard];
        let _: isize = msg_send![p, clearContents];
        let _: BOOL = msg_send![p,setString:ns(value) forType:ns("public.utf8-plain-text")];
    }
}
