mod appearance;
mod catalog;
mod controller;
mod displays;
mod editor;
mod folders;
mod live_preview;
mod lock_export;
mod lock_still;
mod login;
mod quiet;
mod render_preferences;
mod screensaver;
mod screensaver_settings;
mod session;
mod settings;
mod shader_preferences;
mod tray;
mod validator;
mod wire;

use rune::{App, AppSpec};
use settings::Settings;
use std::{
    env, fs, io,
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc::sync_channel,
    },
};

const HELP: &str = "papertoy-companion [--background | --tray-only] [--renderer PATH] [--validator PATH] [--output NAME] [--profile-dir DIR] [--shader-dir DIR]\nOpen Settings and restore the saved wallpaper unless Quiet mode is on. --background restores without opening Settings. --tray-only starts in the tray without restoring wallpaper, even when Settings opens later. A managed tray startup configuration also suppresses automatic restore. Both flags leave an existing controller alone. App-managed login restore is off by default.";
fn xdg(key: &str, fallback: &str) -> io::Result<PathBuf> {
    if let Some(p) = env::var_os(key)
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
    {
        return Ok(p);
    }
    Ok(
        PathBuf::from(env::var_os("HOME").ok_or_else(|| io::Error::other("missing HOME"))?)
            .join(fallback),
    )
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Launch {
    Settings,
    Background,
    TrayOnly,
}

#[derive(Debug)]
struct Options {
    renderer: PathBuf,
    validator: Option<PathBuf>,
    output: Option<String>,
    dir: Option<PathBuf>,
    library: Option<PathBuf>,
    launch: Launch,
}

fn parse_options(
    mut args: impl Iterator<Item = std::ffi::OsString>,
) -> Result<Option<Options>, Box<dyn std::error::Error>> {
    let mut renderer = PathBuf::from("papertoy");
    let mut validator = None;
    let mut output = None;
    let mut dir = None;
    let mut library = None;
    let mut launch = Launch::Settings;

    while let Some(key) = args.next() {
        let mode = match key.to_str() {
            Some("--background") => Some(Launch::Background),
            Some("--tray-only") => Some(Launch::TrayOnly),
            _ => None,
        };
        if let Some(mode) = mode {
            if launch != Launch::Settings && launch != mode {
                return Err("--background and --tray-only are mutually exclusive".into());
            }
            launch = mode;
            continue;
        }
        if matches!(key.to_str(), Some("--help" | "-h")) {
            return Ok(None);
        }
        let value = args
            .next()
            .filter(|v| !v.is_empty())
            .ok_or_else(|| format!("Missing value for {key:?}"))?;
        match key.to_str() {
            Some("--renderer") => renderer = value.into(),
            Some("--validator") if validator.is_some() => {
                return Err("--validator may only be specified once".into());
            }
            Some("--validator") => validator = Some(PathBuf::from(value)),
            Some("--profile-dir") => dir = Some(std::path::absolute(value)?),
            Some("--shader-dir") => library = Some(std::path::absolute(value)?),
            Some("--output") => {
                output = Some(
                    value
                        .into_string()
                        .ok()
                        .filter(|v| wire::valid_output(v))
                        .ok_or("--output requires one literal name")?,
                )
            }
            _ => return Err(format!("Unknown option {key:?}\n{HELP}").into()),
        }
    }
    Ok(Some(Options {
        renderer,
        validator,
        output,
        dir,
        library,
        launch,
    }))
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = env::args_os().skip(1).peekable();
    if args.peek().is_some_and(|arg| arg == "--launch-screensaver") {
        args.next();
        return screensaver::launch(args).map_err(Into::into);
    }
    let Some(Options {
        renderer,
        validator,
        output,
        dir,
        library,
        launch,
    }) = parse_options(args)?
    else {
        println!("{HELP}");
        return Ok(());
    };
    let runtime = PathBuf::from(env::var_os("XDG_RUNTIME_DIR").ok_or("no XDG_RUNTIME_DIR")?);
    let display = env::var_os("WAYLAND_DISPLAY").ok_or("no WAYLAND_DISPLAY")?;
    use std::os::unix::fs::FileTypeExt;
    if !fs::metadata(runtime.join(&display)).is_ok_and(|m| m.file_type().is_socket()) {
        return Err("WAYLAND_DISPLAY does not name a Wayland session socket".into());
    }
    let Some(primary) = session::claim(&runtime, &display, launch == Launch::Settings)? else {
        return Ok(());
    };
    let primary = Arc::new(primary);
    let session_endpoint = primary.clone();
    let config = xdg("XDG_CONFIG_HOME", ".config")?;
    let data = xdg("XDG_DATA_HOME", ".local/share")?;
    let dir = dir.unwrap_or(config.join("papertoy"));
    let library = library.unwrap_or(data.join("papertoy/shaders"));
    let login = login::Login::discover(config, data)?;
    let folders = folders::Folders::load(&dir, &library);
    let render_preferences = render_preferences::Store::load(&dir);
    let roots = folders.roots(&library);
    let (catalog_tx, catalog_rx) = std::sync::mpsc::channel();
    let catalog_stop = catalog_tx.clone();
    let stop = Arc::new(AtomicBool::new(false));
    let quitting = stop.clone();
    let compiler = validator.unwrap_or_else(|| renderer.clone());
    // Only the package supplies a sandbox for preview. An unpackaged
    // renderer is never chosen as a fallback for this optional feature.
    let preview_helper = env::var_os("PAPERTOY_PREVIEW_HELPER")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute());
    let preview_enabled = preview_helper.is_some();
    let (validate_tx, validate_rx) = sync_channel::<validator::Request>(1);
    let (export_tx, export_rx) = sync_channel::<lock_export::Request>(1);
    let export_dir = dir.clone();
    let owned = controller::Controller::new(renderer, runtime, dir, stop.clone());
    let quiet = owned.quiet();
    let (tx, rx) = sync_channel(1);
    let app = App::new(AppSpec {
        min_size: Some((540., 350.)),
        fonts: rune_theme_opencode::FONTS,
        families: rune_theme_opencode::FAMILIES,
        ..AppSpec::new(
            "Papertoy Settings",
            (900., 650.),
            Settings::default,
            settings::view,
        )
    })
    .init(move || {
        let mut settings = Settings {
            // Decode the trusted static asset once, never inside layout or a rescan.
            tidelines_still: rune::image::png_rgba8(include_bytes!("art/tidelines.png"))
                .ok()
                .map(|p| rune::Pixels::from_rgba(p.width(), p.height(), p.into_raw())),
            worker: Some(tx),
            validator: Some(validate_tx),
            preview_enabled,
            quiet,
            preview_needs_choice: quiet.blocks_playback(),
            stop: quitting,
            output: output.map(papertoy_profile_store::DisplayTarget::Named),
            catalog_worker: Some(catalog_tx),
            library,
            folders,
            display_draft: render_preferences
                .wallpaper()
                .map(|w| w.defaults.into())
                .unwrap_or_default(),
            render_policy: render_preferences
                .wallpaper()
                .map(|w| w.policy)
                .unwrap_or_default(),
            screensaver_settings: render_preferences.screensaver().into(),
            render_preferences,
            login,
            session_endpoint: Some(session_endpoint),
            ..Default::default()
        };
        if launch == Launch::TrayOnly || settings.login.managed_tray || quiet.blocks_playback() {
            settings.send(controller::Action::LoadDraft);
        } else if launch == Launch::Background {
            settings.send(controller::Action::LoginRestore);
        }
        settings.lock_export.sender = preview_enabled.then_some(export_tx);
        settings
            .lock_export
            .load_size(settings.render_preferences.lock_still());
        // Ordinary Settings launches restore on the first window-ready event.
        settings
    })
    .args([])
    .app_id("io.github.bigFin.PapertoyDesktop")
    .window_options(rune::WindowOptions {
        transparent: true,
        ..Default::default()
    })
    .keep_running()
    .release_gpu_when_closed()
    .on_close(|s, _| {
        s.lock_export.cancel();
        s.editor.invalidate();
        s.preview_window_closed();
        s.catalog_command(catalog::Command::Close);
    })
    .on_quit(|s, _| {
        s.lock_export.cancel();
        s.stop.store(true, Ordering::Release);
        s.worker.take();
        s.validator.take();
        s.tray.take();
        // Rune's normal quit exits directly instead of returning from try_run.
        if let Some(primary) = &s.session_endpoint {
            primary.remove_endpoint();
        }
    });
    let app = if launch == Launch::Settings {
        app
    } else {
        app.windowless()
    };
    let opener = app.handle();
    let listener = primary.listener.try_clone()?;
    std::thread::Builder::new()
        .name("papertoy-activation".into())
        .spawn(move || session::serve(listener, |token| tray::raise(&opener, token)))?;
    let events = app.handle();
    let worker = std::thread::Builder::new()
        .name("papertoy-transactions".into())
        .spawn(move || owned.run(rx, |r| events.update(move |s, _| s.report(r))))?;
    let lookup = app.handle();
    let watch = app.handle();
    let app = app.on_displays(move |_, displays| {
        let names = displays::names(displays);
        watch.update(move |s, _| s.outputs = names);
    });
    let app = app.on_ready(move |_| lookup.update(|s, _| s.ready()));
    let icon = tray::create(app.handle(), quiet);
    app.handle().update(move |s, _| {
        s.tray = icon;
        s.refresh_tray();
    });
    let ui = app.handle();
    let live = if let Some(helper) = preview_helper.clone() {
        match live_preview::new(helper, app.handle(), stop.clone()) {
            Ok((control, worker)) => {
                app.handle().update(move |s, _| {
                    s.live_preview = Some(control);
                    s.sync_live_preview();
                });
                Some(worker)
            }
            Err(error) => {
                eprintln!("PaperToy: Live preview unavailable; using still previews: {error}");
                None
            }
        }
    } else {
        None
    };
    let updates = app.handle();
    let still_updates = app.handle();
    let still_helper = preview_helper.clone();
    let stopping_export = stop.clone();
    let still_export = std::thread::Builder::new()
        .name("papertoy-lock-still".into())
        .spawn(move || {
            while !stopping_export.load(Ordering::Acquire) {
                match export_rx.recv_timeout(std::time::Duration::from_millis(100)) {
                    Ok(request) => {
                        let result = still_helper
                            .as_ref()
                            .ok_or_else(|| {
                                io::Error::other("still export needs the packaged sandbox")
                            })
                            .and_then(|helper| lock_export::run(helper, &export_dir, &request));
                        still_updates
                            .update(move |s, _| s.lock_export.finish(&request.cancelled, result));
                    }
                    Err(std::sync::mpsc::RecvTimeoutError::Timeout) => continue,
                    Err(_) => break,
                }
            }
        })?;
    let stopping = stop.clone();
    let validation = std::thread::Builder::new()
        .name("papertoy-validator".into())
        .spawn(move || {
            while !stopping.load(Ordering::Acquire) {
                match validate_rx.recv_timeout(std::time::Duration::from_millis(100)) {
                    Ok(validator::Request::Validate(source)) => {
                        let result = validator::validate(&compiler, &source);
                        updates.update(move |s, _| {
                            s.editor.validated(source, result);
                            s.sync_still_preview();
                        });
                    }
                    Ok(validator::Request::Preview(request)) => {
                        let result = preview_helper
                            .as_ref()
                            .ok_or_else(|| "Preview needs the packaged sandbox.".into())
                            .and_then(|helper| validator::preview(helper, &request));
                        updates.update(move |s, _| s.preview_finished(request, result));
                    }
                    Ok(validator::Request::Format(source)) => {
                        let result = preview_helper
                            .as_ref()
                            .ok_or_else(|| "Formatting needs the packaged sandbox.".into())
                            .and_then(|helper| validator::format(helper, &source));
                        updates.update(move |s, _| {
                            if s.editor.formatted(source, result) {
                                s.sync_live_preview();
                            } else {
                                s.sync_still_preview();
                            }
                        });
                    }
                    Err(std::sync::mpsc::RecvTimeoutError::Timeout) => continue,
                    Err(_) => break,
                }
            }
        })?;
    let catalog = std::thread::Builder::new()
        .name("papertoy-library".into())
        .spawn(move || catalog::watch(roots, catalog_rx, ui))?;
    let result = app.try_run().map_err(io::Error::other);
    stop.store(true, Ordering::Release);
    let _ = catalog_stop.send(catalog::Command::Stop);
    catalog.join().map_err(|_| "library worker panicked")?;
    validation.join().map_err(|_| "validator worker panicked")?;
    still_export
        .join()
        .map_err(|_| "still export worker panicked")?;
    if let Some(worker) = live {
        worker.join().map_err(|_| "live preview worker panicked")?;
    }
    worker.join().map_err(|_| "transaction worker panicked")?;
    drop(primary);
    result?;
    Ok(())
}
fn main() -> std::process::ExitCode {
    match run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("Papertoy: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod argument_tests {
    use super::*;

    #[test]
    fn launch_flags_are_idempotent_but_mutually_exclusive() {
        let parse = |args: &[&str]| parse_options(args.iter().map(std::ffi::OsString::from));
        assert_eq!(parse(&[]).unwrap().unwrap().launch, Launch::Settings);
        for (flag, mode) in [
            ("--background", Launch::Background),
            ("--tray-only", Launch::TrayOnly),
        ] {
            assert_eq!(parse(&[flag]).unwrap().unwrap().launch, mode);
            assert_eq!(parse(&[flag, flag]).unwrap().unwrap().launch, mode);
        }
        for args in [
            ["--background", "--tray-only"],
            ["--tray-only", "--background"],
        ] {
            assert_eq!(
                parse(&args).unwrap_err().to_string(),
                "--background and --tray-only are mutually exclusive"
            );
        }
    }

    #[test]
    fn validator_option_is_optional_and_single_use() {
        let parse = |args: &[&str]| parse_options(args.iter().map(std::ffi::OsString::from));
        assert!(parse(&[]).unwrap().unwrap().validator.is_none());
        assert_eq!(
            parse(&["--validator", "one"]).unwrap().unwrap().validator,
            Some("one".into())
        );
        for second in ["one", "two"] {
            let err =
                parse(&["--validator", "one", "--background", "--validator", second]).unwrap_err();
            assert_eq!(err.to_string(), "--validator may only be specified once");
        }
    }
}
