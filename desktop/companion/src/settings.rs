use crate::catalog::{Command, Listing};
use crate::controller::{Action, Job, Playback, Report, name};
use papertoy_profile_store::{AudioMode, AudioRecipe, DisplayTarget};
use rune::tok::{space, type_};
use rune::{Cx, El, LiveRegion, ScrollSpec, Tx, col, row, text};
use rune_kit::{Button, ButtonVariant, ControlSize, Kit};
use std::{
    path::PathBuf,
    sync::{
        Arc,
        mpsc::{Sender, SyncSender},
    },
};

#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub(super) enum StatusKind {
    #[default]
    Notice,
    Pending,
    PlaybackPending,
    PlaybackResult,
}
impl StatusKind {
    fn pending(self) -> bool {
        matches!(self, Self::Pending | Self::PlaybackPending)
    }
    fn describes_playback(self) -> bool {
        matches!(self, Self::PlaybackPending | Self::PlaybackResult)
    }
}

pub(super) struct BrightnessDraft(rune::TextEdit);
impl Default for BrightnessDraft {
    fn default() -> Self {
        Self(rune::TextEdit::new(
            papertoy_profile_store::FULL_BRIGHTNESS.to_string(),
        ))
    }
}
impl BrightnessDraft {
    fn percent(&self) -> Result<u8, &'static str> {
        let text = &self.0.text;
        let value = text
            .bytes()
            .all(|b| b.is_ascii_digit())
            .then(|| text.parse().ok())
            .flatten()
            .ok_or("Enter a whole brightness percentage from 0 to 100.")?;
        papertoy_profile_store::validate_brightness(value)?;
        Ok(value)
    }
}

#[derive(Default)]
pub struct Settings {
    pub(super) editor: crate::editor::Editor,
    pub validator: Option<SyncSender<Arc<str>>>,
    pub(super) saved_shader_notice: String,
    pub(super) preserve_empty_draft: bool,
    pub(super) brightness_open: bool,
    pub(super) brightness: BrightnessDraft,
    pub output: Option<DisplayTarget>,
    pub outputs: Vec<String>,
    pub display_draft: crate::displays::Draft,
    pub override_drafts: std::collections::BTreeMap<String, crate::displays::Draft>,
    pub editing_overrides: bool,
    pub editing_name: Option<String>,
    pub audio: AudioMode,
    pub recipe: AudioRecipe,
    pub(super) listing: Arc<Listing>,
    pub tidelines_still: Option<rune::Pixels>,
    pub library: PathBuf,
    pub folders: crate::folders::Folders,
    pub(super) draft: Option<PathBuf>,
    pub catalog_worker: Option<Sender<Command>>,
    pub worker: Option<SyncSender<Job>>,
    pub stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    pub tray: Option<rune::Tray>,
    pub status: String,
    pub(super) status_kind: StatusKind,
    pub(super) playback_focused: bool,
    pub generation: u64,
    pub retry: bool,
    pub playback: Playback,
    pub login: crate::login::Login,
    pub login_notice: String,
}
impl Settings {
    pub fn catalog_command(&self, command: Command) {
        if let Some(tx) = &self.catalog_worker {
            let _ = tx.send(command);
        }
    }
    pub fn refresh(&mut self, listing: Arc<Listing>) -> bool {
        if listing.epoch != self.folders.epoch || self.listing == listing {
            return false;
        }
        if self.draft.is_none() && !self.preserve_empty_draft {
            self.draft = listing.picker_files().next().cloned();
        }
        self.listing = listing;
        true
    }
    fn available(&self) -> Option<&PathBuf> {
        self.draft.as_ref().filter(|p| {
            self.listing.epoch == self.folders.epoch && self.listing.files.binary_search(p).is_ok()
        })
    }
    fn status(&mut self, value: String) {
        self.set_status(StatusKind::Notice, value);
    }
    fn set_status(&mut self, kind: StatusKind, value: String) {
        self.status_kind = kind;
        eprintln!("Papertoy: {value}");
        if let Some(tray) = &self.tray {
            tray.set_tooltip(format!("Papertoy: {value}"));
            tray.set_menu(crate::tray::menu(if kind.pending() {
                Playback::Idle
            } else {
                self.playback
            }));
        }
        self.status = value;
    }
    pub fn send(&mut self, action: Action) {
        if self.status_kind.pending() {
            return;
        }
        let Some(worker) = &self.worker else { return };
        let Some(id) = self.generation.checked_add(1) else {
            self.status("Request IDs exhausted. Restart Settings.".into());
            return;
        };
        let pending = match action {
            Action::Pause | Action::Resume => StatusKind::PlaybackPending,
            _ => StatusKind::Pending,
        };
        if worker.try_send(Job(id, action)).is_err() {
            self.status("Worker unavailable. Restart Settings.".into());
            return;
        }
        self.generation = id;
        self.set_status(pending, "Waiting for renderer…".into());
    }
    pub fn report(&mut self, r: Report) {
        if r.id != self.generation {
            return;
        }
        let kind = if self.status_kind == StatusKind::PlaybackPending
            && self.playback_focused
            && r.playback != Playback::Idle
        {
            StatusKind::PlaybackResult
        } else {
            StatusKind::Notice
        };
        self.retry = r.retry;
        self.playback = r.playback;
        if let Some(brightness) = r.restored_brightness {
            self.brightness = BrightnessDraft(rune::TextEdit::new(brightness.to_string()));
        }
        if let Some((target, prefs, audio, recipe, overrides)) = r.restored {
            self.output = Some(target);
            self.display_draft = prefs.into();
            self.editing_overrides = false;
            self.editing_name = None;
            self.override_drafts = overrides.into_iter().map(|(n, p)| (n, p.into())).collect();
            self.audio = audio;
            self.recipe = recipe;
        }
        self.set_status(kind, r.text);
    }
    fn apply(&mut self, _: &mut Tx) {
        // Bootstrap must observe the saved revision before any draft is submitted.
        if self.status_kind.pending() || self.generation == 0 || self.playback == Playback::Paused {
            return;
        }
        let Some(path) = self.available() else {
            return;
        };
        let Some(output) = &self.output else {
            self.status("Choose All Displays or a named display.".into());
            return;
        };
        let mut overrides = papertoy_profile_store::OutputOverrides::new();
        let brightness = match self.brightness.percent() {
            Ok(value) => value,
            Err(message) => {
                self.status(message.into());
                return;
            }
        };
        for (name, draft) in &self.override_drafts {
            match draft.preferences() {
                Ok(p) if p != Default::default() => {
                    overrides.insert(name.clone(), p);
                }
                Ok(_) => (),
                Err(why) => {
                    self.status(format!("Override for {name}: {why}"));
                    return;
                }
            }
        }
        match self.display_draft.preferences() {
            Ok(p) => self.send(Action::Apply(
                path.clone(),
                output.clone(),
                p,
                self.audio,
                self.recipe,
                overrides,
                brightness,
            )),
            Err(why) => self.status(why.into()),
        }
    }
    pub fn ready(&mut self) {
        self.catalog_command(Command::Open);
        // Rune calls this again when a hidden window reopens. Bootstrap the
        // session once; only an explicit Retry should restore it afterward.
        self.outputs = crate::displays::names(&rune::displays());
        if self.output.is_none() {
            self.output = self.outputs.first().cloned().map(DisplayTarget::Named);
        }
        if self.generation != 0 {
            return;
        }
        self.send(Action::Restore);
    }
}
fn button(
    k: &Kit,
    label: &'static str,
    skin: ButtonVariant,
    act: fn(&mut Settings, &mut Tx),
) -> El {
    Button::new(label)
        .variant(skin)
        .control_size(ControlSize::Large)
        .on_press_tx(act)
        .build(k)
        .key(label)
        .press_on_return()
}
fn audio_controls(s: &Settings, k: &Kit) -> El {
    let mut modes = row().flex_wrap().gap(space::S2);
    for (label, mode) in [
        ("Off", AudioMode::Off),
        ("System playback", AudioMode::SystemPlayback),
    ] {
        modes = modes.child(
            crate::displays::choice(k, label, s.audio == mode, move |s| {
                s.audio = mode;
                if mode == AudioMode::Off {
                    s.recipe = AudioRecipe::ShaderOnly;
                }
            })
            .key(format!("audio-choice:{label}")),
        );
    }
    // Keep the mode buttons under the same parent when recipes appear. Moving
    // a focused toggle into a new subtree makes keyboard focus skip the recipes.
    let controls = col().gap(space::S2).child(modes);
    if s.audio == AudioMode::Off {
        return controls;
    }
    let mut recipes = row().flex_wrap().gap(space::S2);
    for (label, recipe) in [
        ("Shader only", AudioRecipe::ShaderOnly),
        ("Soft Glow", AudioRecipe::SoftGlow),
    ] {
        recipes = recipes.child(
            crate::displays::choice(k, label, s.recipe == recipe, move |s| s.recipe = recipe)
                .key(format!("recipe-choice:{label}")),
        );
    }
    controls
        .child(
            text("Playback effect")
                .font(k.ty.body_medium)
                .color(k.c.text_base),
        )
        .child(recipes)
}

pub fn view(s: &Settings, cx: &mut Cx<Settings>) -> El {
    // Rune lays out the entire view in zoomed points, including Kit controls
    // and editable text. Output DPI is already accounted for by the host.
    cx.zoom(cx.system_text_scale());
    let (width, height) = cx.window_size();
    let compact = width < 520. || height < 300.;
    let split = width >= 740.;
    let k = crate::appearance::kit(cx.system_dark(), cx.system_reduced_transparency());
    let caption = |v: &str| text(v).wrap().font(k.ty.ui).color(k.c.text_muted);
    let heading = |v: &str| {
        text(v)
            .role("heading")
            .font(k.ty.body_medium)
            .color(k.c.text_base)
    };
    let gutter = if width >= 520. { space::S6 } else { space::S3 };
    if s.editor.open {
        return crate::editor::view(s, k, gutter);
    }
    if s.folders.open {
        return crate::folders::view(s, k, gutter);
    }
    let mut library = col()
        .gap(space::S2)
        .child(
            text("Shader library")
                .role("heading")
                .font(type_::TITLE)
                .color(k.c.text_base),
        )
        .child(caption(
            "Choose a shader. Your wallpaper stays as it is until you apply.",
        ));
    if !s.listing.unavailable.is_empty() {
        library = library.child(caption("Some folders are unavailable. Check Manage folders; the library will retry automatically."));
    }
    let preview = s.tidelines_still.as_ref().filter(|_| {
        s.available()
            .is_some_and(|path| s.listing.tidelines.contains(path))
    });
    if let Some(still) = preview {
        // Give the uncropped picture room on wide layouts, but leave the
        // draft, footer and library choices usable with enlarged text.
        library = library.child(
            col()
                .gap(space::S1)
                .w_full()
                .child(
                    rune::el()
                        .w_full()
                        .max_w((height * 0.45).min(384.))
                        .aspect_ratio(16. / 9.)
                        .pixels_fit(still, rune::SurfaceFit::Fit),
                )
                .child(caption(
                    "Tidelines · Silent still. Brightness and playback effects not shown.",
                )),
        );
    }
    if s.listing.files.is_empty() {
        library = library.child(
            text(format!(
                "Add .glsl files to {}. They will appear here.{}",
                s.library.display(),
                if crate::catalog::EXAMPLES.is_some() {
                    " Or add the bundled shaders in Manage folders."
                } else {
                    ""
                }
            ))
            .wrap()
            .font(k.ty.body_medium)
            .color(k.c.text_base),
        );
    }
    for path in s.listing.picker_files() {
        let selected = s.draft.as_ref() == Some(path);
        let chosen = path.clone();
        library = library.child(
            Button::new(
                s.listing
                    .labels
                    .get(path)
                    .map(String::as_str)
                    .unwrap_or_else(|| name(path)),
            )
            .control_size(ControlSize::Large)
            .variant(if selected {
                ButtonVariant::Neutral
            } else {
                ButtonVariant::GhostMuted
            })
            .pressed(selected)
            .on_press(move |s: &mut Settings| s.draft = Some(chosen.clone()))
            .build(k)
            .w_full()
            .justify_start()
            .key(path.to_string_lossy().into_owned())
            .press_on_return(),
        );
    }
    library = library.child(button(k, "New Shader", ButtonVariant::Neutral, |s, tx| {
        s.saved_shader_notice.clear();
        s.editor.open = true;
        tx.focus("shader-name", true);
    }));
    if !s.saved_shader_notice.is_empty() {
        library = library.child(caption(&s.saved_shader_notice).live_region(LiveRegion::Polite));
    }
    library = library.child(button(
        k,
        "Manage folders",
        ButtonVariant::Neutral,
        |s, tx| {
            s.folders.open = true;
            tx.focus("choose-folder", true);
        },
    ));
    let mut brightness = col().w_full().gap(space::S1).child(
        button(k, "Wallpaper brightness", ButtonVariant::Neutral, |s, _| {
            s.brightness_open = !s.brightness_open
        })
        .expanded(s.brightness_open),
    );
    if s.brightness_open {
        brightness = brightness
            .child(caption(
                "Wallpaper RGB, 0–100%. Monitor brightness and opacity stay unchanged.",
            ))
            .child(
                row()
                    .gap(space::S2)
                    .flex_wrap()
                    .child(
                        rune_kit::TextInput::new(&s.brightness.0)
                            .label("Wallpaper brightness percent")
                            .width(Some(72.))
                            .on_edit(|s: &mut Settings| &mut s.brightness.0)
                            .build(k)
                            .key("brightness-percent"),
                    )
                    .child(button(
                        k,
                        "Reset to 100%",
                        ButtonVariant::Neutral,
                        |s, _| s.brightness = Default::default(),
                    )),
            );
    }
    let draft = s
        .draft
        .as_ref()
        .map(|p| {
            s.listing
                .labels
                .get(p)
                .map(String::as_str)
                .unwrap_or_else(|| name(p))
        })
        .unwrap_or("None");
    let mut behavior = row().gap(space::S2).flex_wrap();
    if s.playback != Playback::Idle {
        // This is one control. Keep it mounted while the worker replies;
        // send() ignores a second activation while the request is pending.
        let label = if s.playback == Playback::Running {
            "Pause wallpaper"
        } else {
            "Resume wallpaper"
        };
        let playback = button(k, label, ButtonVariant::Neutral, |s, _| match s.playback {
            Playback::Running => s.send(Action::Pause),
            Playback::Paused => s.send(Action::Resume),
            Playback::Idle => (),
        })
        .key("playback")
        .on_focus_change(|s: &mut Settings, focused, _| {
            s.playback_focused = focused;
            if !focused && s.status_kind == StatusKind::PlaybackResult {
                s.status_kind = StatusKind::Notice;
            }
        });
        behavior = behavior.child(if s.status_kind.describes_playback() {
            // Readers re-present a renamed focused button and can cancel a
            // simultaneous live message, or skip its changed description.
            // Keep the visible action first and its feedback in one utterance.
            playback
                .busy(s.status_kind.pending())
                .label(format!("{label}. {}", s.status))
        } else {
            playback
        });
    }
    behavior = behavior.child(button(
        k,
        if s.login.enabled {
            "Disable login restore"
        } else {
            "Enable login restore"
        },
        ButtonVariant::Neutral,
        |s, _| {
            s.login_notice = s
                .login
                .toggle()
                .map(str::to_owned)
                .unwrap_or_else(|e| format!("Login restore: {e}"));
        },
    ));
    let mut actions = row().gap(space::S2).flex_wrap();
    if s.playback != Playback::Paused {
        actions = actions.child(
            Button::new("Apply wallpaper")
                .variant(ButtonVariant::Contrast)
                .control_size(ControlSize::Large)
                .disabled(s.available().is_none())
                .on_press_tx(Settings::apply)
                .build(k)
                .key("Apply wallpaper")
                .press_on_return(),
        );
    }
    if s.retry {
        actions = actions.child(button(k, "Retry", ButtonVariant::Neutral, |s, _| {
            s.send(Action::Retry)
        }));
    }
    let window_actions = row()
        .gap(space::S2)
        .flex_wrap()
        .child(button(
            k,
            "Hide settings",
            ButtonVariant::GhostMuted,
            |_, tx| tx.close_window(),
        ))
        .child(button(
            k,
            "Quit Papertoy Desktop",
            ButtonVariant::GhostMuted,
            crate::editor::request_quit,
        ));
    let section = || col().w_full().gap(space::S1);
    let options = col().grow(1.).min_w(0.).gap(space::S3).px(gutter).py(space::S3)
        .child(crate::displays::view(s, k))
        .child(brightness)
        .child(section().child(heading("Audio")).child(audio_controls(s, k))
            .child(caption("System playback uses output audio, never a microphone. Capture may be unavailable.")))
        .child(section().child(heading("Playback and startup")).child(behavior)
            .child(text(&s.login_notice).wrap().live_region(LiveRegion::Polite).font(k.ty.ui).color(k.c.text_base)));
    let library = library.px(gutter).py(space::S3).fill(k.c.bg_deep);
    let editor = if split {
        row()
            .w_full()
            .items_stretch()
            .child(library.w(248.))
            .child(options)
    } else {
        col().w_full().child(library.w_full()).child(options)
    };
    let scroll = || col().grow(1.).min_h(0.).scroll(ScrollSpec::default());
    let target = s.output.as_ref().map_or("None", DisplayTarget::label);
    let mut draft = col()
        .gap(space::S1)
        .child(
            text(format!("Draft: {draft}"))
                .wrap()
                .font(type_::TITLE)
                .color(k.c.text_base),
        )
        .child(caption(&format!(
            "Display: {target} · Brightness: {}%",
            s.brightness.0.text
        )));
    if let Some(missing) = s.draft.as_ref().filter(|_| s.available().is_none()) {
        draft = draft.child(caption(&format!(
            "Cannot read {} from the library. Restore the file, add its folder again, or choose another shader to apply.",
            missing.display()
        )));
    }
    let current = col()
        .gap(space::S1)
        .child(heading(if s.status_kind.pending() {
            "Wallpaper status"
        } else {
            match s.playback {
                Playback::Running => "Wallpaper running",
                Playback::Paused => "Wallpaper paused",
                Playback::Idle => "Wallpaper status",
            }
        }))
        .child(
            text(&s.status)
                .key("renderer-status")
                .w_full()
                .wrap()
                // Don't broadcast a routine playback wait. The button exposes
                // it immediately; results not on that control use this region.
                .live_region(if s.status_kind.describes_playback() {
                    LiveRegion::Off
                } else {
                    LiveRegion::Polite
                })
                .font(k.ty.ui)
                .color(k.c.text_base),
        );
    let summary = if width >= 520. {
        row()
            .w_full()
            .gap(space::S6)
            .child(draft.w(0.).grow(1.).min_w(0.))
            .child(current.w(0.).grow(1.).min_w(0.))
    } else {
        col().w_full().gap(space::S2).child(draft).child(current)
    };
    let footer = col().w_full().px(gutter).py(space::S3).gap(space::S2)
        .fill(k.c.bg_base).border_sides([1.,0.,0.,0.],k.c.border_muted)
        .child(summary)
        .child(caption("Display, audio or brightness changes restart the renderer and may briefly interrupt the wallpaper."));
    let controls = row()
        .w_full()
        .justify_between()
        .gap(space::S2)
        .flex_wrap()
        .child(actions)
        .child(window_actions);
    // When text or the window leaves too little headroom, scroll the whole
    // page, including Apply, so a tall summary cannot cover a focused field.
    let window = col().key("settings").w_full().h_full().fill(k.c.page);
    if compact && preview.is_some() && height >= 260. {
        // At enlarged text sizes scroll the tall summary, not the action row.
        window.child(scroll().child(editor).child(footer)).child(
            controls
                .px(gutter)
                .py(space::S2)
                .fill(k.c.bg_base)
                .border_sides([1., 0., 0., 0.], k.c.border_muted),
        )
    } else if compact {
        window.child(scroll().child(editor).child(footer.child(controls)))
    } else {
        window
            .child(scroll().child(editor))
            .child(footer.child(controls))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn missing_draft_cannot_submit_or_be_replaced_by_a_new_index() {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            worker: Some(tx),
            generation: 1,
            output: Some(DisplayTarget::Named("display".into())),
            ..Default::default()
        };
        let listing = |paths: &[&str]| {
            Arc::new(Listing {
                files: paths.iter().map(PathBuf::from).collect(),
                ..Default::default()
            })
        };
        assert!(s.refresh(listing(&["/cyan"])));
        assert!(!s.refresh(listing(&["/cyan"])));
        s.refresh(listing(&["/amber"]));
        assert_eq!(s.available(), None);
        s.apply(&mut Tx::default());
        assert!(rx.try_recv().is_err());
        s.refresh(listing(&["/amber", "/cyan"]));
        s.apply(&mut Tx::default());
        assert!(
            matches!(rx.try_recv(), Ok(Job(2, Action::Apply(p, ..))) if p == std::path::Path::new("/cyan"))
        );
    }
    #[test]
    fn playback_status_stays_with_control_unless_it_disappears() {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            worker: Some(tx),
            playback_focused: true,
            ..Default::default()
        };
        for (action, playback) in [
            (Action::Pause, Playback::Paused),
            (Action::Resume, Playback::Idle),
        ] {
            s.send(action);
            let Job(id, _) = rx.try_recv().unwrap();
            assert!(s.status_kind.pending() && s.status_kind.describes_playback());
            s.report(Report {
                id,
                text: "result".into(),
                restored: None,
                restored_brightness: None,
                retry: false,
                playback,
            });
            assert!(!s.status_kind.pending());
            assert_eq!(
                s.status_kind.describes_playback(),
                playback != Playback::Idle
            );
        }
    }
    #[test]
    fn pending_submission_and_old_result_cannot_target_new_draft() {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            worker: Some(tx),
            ..Settings::default()
        };
        s.send(Action::Apply(
            "/first".into(),
            DisplayTarget::Named("A".into()),
            Default::default(),
            AudioMode::Off,
            AudioRecipe::ShaderOnly,
            Default::default(),
            100,
        ));
        s.draft = Some("/second".into());
        s.send(Action::Retry);
        assert!(
            matches!(rx.try_recv(),Ok(Job(1,Action::Apply(p,_,_,AudioMode::Off,AudioRecipe::ShaderOnly,_,100))) if p==std::path::Path::new("/first"))
        );
        assert!(rx.try_recv().is_err());
        s.report(Report {
            id: 0,
            text: "stale".into(),
            restored: None,
            restored_brightness: None,
            retry: true,
            playback: Playback::Idle,
        });
        assert!(s.status_kind == StatusKind::Pending && !s.retry && s.status != "stale");
        s.report(Report {
            id: 1,
            text: "confirmed first".into(),
            restored: None,
            restored_brightness: None,
            retry: false,
            playback: Playback::Running,
        });
        assert!(
            !s.status_kind.pending()
                && s.draft.as_deref() == Some(std::path::Path::new("/second"))
                && s.status == "confirmed first"
        );
    }
}
