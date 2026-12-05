//! Linux SNI: send the icon pixels directly so the tray doesn't need an installed icon theme.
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
    let pixmap = rune::image::png_rgba8(include_bytes!("art/papertoy-tray.png"))
        .inspect_err(|e| eprintln!("Papertoy tray icon unavailable: {e}"))
        .ok()?;
    let spec = TraySpec::new(
        "papertoy-desktop",
        "Papertoy Desktop",
        TrayIcon::rgba(pixmap.width(), pixmap.height(), pixmap.into_raw()),
    )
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

#[cfg(test)]
mod tests {
    #[test]
    fn embedded_icon_has_bright_dots_on_opaque_black() {
        let icon = rune::image::png_rgba8(include_bytes!("art/papertoy-tray.png")).unwrap();
        assert_eq!((icon.width(), icon.height()), (24, 24));
        let pixels = icon.into_raw();
        assert_eq!(&pixels[..4], &[0, 0, 0, 255]);
        // At 24 px, antialiasing can leave even the brightest dot below 255.
        assert!(pixels.chunks_exact(4).any(|p| p[0] >= 220));
        assert!(
            pixels
                .chunks_exact(4)
                .all(|p| p[0] == p[1] && p[1] == p[2] && p[3] == 255)
        );
    }
}
