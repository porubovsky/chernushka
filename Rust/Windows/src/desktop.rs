// Windows host for the shared Rust UI and event bridge.
use super::*;
use rfd::{FileDialog, MessageButtons, MessageDialog, MessageDialogResult};
use std::cell::RefCell;
use tao::{
    dpi::LogicalSize,
    event::{Event as WindowEventLoop, WindowEvent},
    event_loop::{ControlFlow, EventLoop},
    window::WindowBuilder,
};
use wry::{WebContext, WebView, WebViewBuilder, WebViewBuilderExtWindows};
pub type Obj = ();
thread_local! {static VIEW:RefCell<Option<WebView>>=const{RefCell::new(None)};}
pub fn eval(_: Obj, k: &str, v: Value) {
    VIEW.with(|cell| {
        if let Some(view) = cell.borrow().as_ref() {
            let _ = view.evaluate_script(&format!("receive({})", json!([k, v])));
        }
    });
}
pub fn dark(_: Obj, _: bool) {}
pub fn alert(title: &str, details: &str, button: &str) -> bool {
    let answer = MessageDialog::new()
        .set_title(title)
        .set_description(details)
        .set_buttons(MessageButtons::OkCancelCustom(
            button.into(),
            "Отмена".into(),
        ))
        .show();
    answer == MessageDialogResult::Ok || answer == MessageDialogResult::Custom(button.into())
}
pub fn recover(n: usize) -> bool {
    alert(
        "Восстановить профиль?",
        &format!("В резервной копии чатов: {n}"),
        "Восстановить",
    )
}
pub fn choose(folder: bool, save: Option<&str>) -> Option<String> {
    let f = FileDialog::new();
    let p = if folder {
        f.pick_folder()
    } else if let Some(name) = save {
        f.set_file_name(name).save_file()
    } else {
        f.pick_file()
    }?;
    Some(p.to_string_lossy().into())
}
pub fn copy(value: &str) {
    if let Ok(mut cb) = arboard::Clipboard::new() {
        let _ = cb.set_text(value.to_owned());
    }
}
pub fn reveal(path: &str) {
    if let Some(dir) = Path::new(path).parent() {
        let _ = Command::new("explorer.exe").arg(dir).spawn();
    }
}
pub fn run(st: Store) -> R<()> {
    let events = EventLoop::new();
    let icon = image::load_from_memory(include_bytes!("../PaperCat.iconset/icon_128x128.png"))?
        .into_rgba8();
    let icon = tao::window::Icon::from_rgba(icon.to_vec(), icon.width(), icon.height()).ok();
    let window = WindowBuilder::new()
        .with_title("Чернушка · Rust")
        .with_window_icon(icon)
        .with_inner_size(LogicalSize::new(1180., 790.))
        .with_min_inner_size(LogicalSize::new(680., 520.))
        .build(&events)?;
    let (tx, rx) = std::sync::mpsc::channel();
    let mut app = App::new((), (), st, tx.clone(), rx);
    let mut ctx = WebContext::new(Some(data().join("WebView2")));
    let view = WebViewBuilder::new_with_web_context(&mut ctx)
        .with_html(include_str!("view.html"))
        .with_devtools(false)
        .with_browser_accelerator_keys(false)
        .with_navigation_handler(|s| s == "about:blank")
        .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny)
        .with_ipc_handler(move |req| {
            if let Ok(v) = serde_json::from_str(req.body()) {
                let _ = tx.send(Event::Ui(v));
            }
        })
        .build(&window)?;
    VIEW.with(|cell| *cell.borrow_mut() = Some(view));
    let mut next = Instant::now();
    events.run(move |e, _, flow| {
        let _keep = (&window, &ctx);
        if let WindowEventLoop::WindowEvent {
            event: WindowEvent::CloseRequested,
            ..
        } = e
        {
            if app.can_leave_editor() {
                app.close();
                VIEW.with(|c| c.borrow_mut().take());
                *flow = ControlFlow::Exit;
                return;
            }
        }
        if Instant::now() >= next {
            app.tick();
            next = Instant::now() + Duration::from_millis(45);
        }
        *flow = ControlFlow::WaitUntil(next);
    })
}
