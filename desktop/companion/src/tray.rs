//! Linux SNI: follow Hex's TraySpec / TrayEvent pattern. No icon installation or bus service is required.
use crate::controller::{Action, Playback};
use crate::settings::Settings;
use rune::{AppHandle, Tray, TrayEvent, TrayIcon, TrayItem, TraySpec};

pub fn raise(app: &AppHandle<Settings>, token: Option<String>) {
    if let Some(token) = token {
        app.activate(token);
    } else {
        app.open();
    }
}
pub fn menu(playback: Playback) -> Vec<TrayItem> {
    let mut items = vec![TrayItem::action("open", "Open settings")];
    match playback {
        Playback::Running => items.push(TrayItem::action("pause", "Pause wallpaper")),
        Playback::Paused => items.push(TrayItem::action("resume", "Resume wallpaper")),
        Playback::Idle => (),
    }
    items.extend([
        TrayItem::Separator,
        TrayItem::action("quit", "Quit Papertoy Desktop"),
    ]);
    items
}
pub fn create(app: AppHandle<Settings>) -> Option<Tray> {
    let mut rgba = Vec::with_capacity(24 * 24 * 4);
    for y in 0..24 {
        for x in 0..24 {
            let border = (3..21).contains(&x) && (4..20).contains(&y) && !(5..19).contains(&x)
                || (3..21).contains(&x) && ((4..6).contains(&y) || (18..20).contains(&y));
            let slope = (6..18).contains(&x) && (x + y == 23 || x + y == 24);
            rgba.extend_from_slice(&[235, 235, 235, if border || slope { 255 } else { 0 }]);
        }
    }
    let spec = TraySpec::new(
        "papertoy-desktop",
        "Papertoy Desktop",
        TrayIcon::rgba(24, 24, rgba),
    )
    .icon_name("preferences-desktop-wallpaper-symbolic")
    .tooltip("Papertoy: Idle — no renderer started.")
    .menu(menu(Playback::Idle));
    Tray::new(spec, move |evt| match evt {
        TrayEvent::Activate { token } => raise(&app, token),
        TrayEvent::Menu(id) if id == "open" => raise(&app, None),
        TrayEvent::Menu(id) if id == "pause" => app.update(|s, _| {
            if s.playback == Playback::Running {
                s.send(Action::Pause)
            }
        }),
        TrayEvent::Menu(id) if id == "resume" => app.update(|s, _| {
            if s.playback == Playback::Paused {
                s.send(Action::Resume)
            }
        }),
        TrayEvent::Menu(id) if id == "quit" => {
            let window = app.clone();
            app.update(move |s, tx| {
                if s.editor.dirty() {
                    window.open();
                }
                crate::editor::request_quit(s, tx);
            });
        }
        _ => (),
    })
    .inspect_err(|e| eprintln!("Papertoy tray unavailable: {e}"))
    .ok()
}
