//! Linux SNI: send portable symbolic-style pixels directly to the panel.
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
pub fn menu(playback: Playback, pending: bool) -> Vec<TrayItem> {
    let mut items = vec![TrayItem::action("open", "Open settings")];
    match playback {
        Playback::Running => {
            items.push(TrayItem::action("pause", "Pause wallpaper").enabled(!pending))
        }
        Playback::Paused => {
            items.push(TrayItem::action("resume", "Resume wallpaper").enabled(!pending))
        }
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
    // Some hosts (including Quickshell) prefer any nonempty IconName, even
    // when the application-specific name is missing from their icon theme.
    // The transparent pixels also let panels such as Sitka recolor the dots.
    .tooltip("Papertoy: Idle — no renderer started.")
    .menu(menu(Playback::Idle, false));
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
    use super::*;

    #[test]
    fn pending_playback_keeps_its_menu_item_but_disables_it() {
        for (playback, id, label) in [
            (Playback::Running, "pause", "Pause wallpaper"),
            (Playback::Paused, "resume", "Resume wallpaper"),
        ] {
            assert!(menu(playback, false).contains(&TrayItem::action(id, label)));
            let pending = menu(playback, true);
            assert!(pending.contains(&TrayItem::action(id, label).enabled(false)));
            assert!(pending.contains(&TrayItem::action("quit", "Quit Papertoy Desktop")));
        }
    }

    #[test]
    fn embedded_icon_has_white_dots_on_transparency() {
        let icon = rune::image::png_rgba8(include_bytes!("art/papertoy-tray.png")).unwrap();
        assert_eq!((icon.width(), icon.height()), (24, 24));
        let pixels = icon.into_raw();
        assert_eq!(pixels[3], 0);
        assert!(pixels.chunks_exact(4).any(|p| p[3] >= 220));
        assert!(
            pixels
                .chunks_exact(4)
                .all(|p| p[3] == 0 || p[..3] == [255, 255, 255])
        );
    }
}
