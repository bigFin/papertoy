use crate::catalog::{Command, Listing};
use crate::controller::{Action, Job, Playback, Quiet, Report, ShaderSource, name};
use crate::live_preview::{Document, Generation};
use crate::render_preferences::{Policy, Store, Wallpaper};
use crate::validator::{self, Request, StillPreview};
use papertoy_profile_store::{AudioMode, AudioRecipe, DisplayTarget};
use rune::tok::{space, type_};
use rune::{Cx, El, LiveRegion, ScrollSpec, Tx, col, row, text};
use rune_kit::{Button, ButtonVariant, ControlSize, Kit, SegmentedControl};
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

#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub(super) enum Page {
    #[default]
    Library,
    Settings,
}
impl Page {
    fn panel(self) -> El {
        let (key, label) = match self {
            Self::Library => ("library-page", "Library"),
            Self::Settings => ("settings-page", "Settings"),
        };
        col()
            .key(key)
            .role("tabpanel")
            .label(label)
            .w_full()
            .min_w(0.)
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

#[derive(Clone, Copy)]
pub(super) enum Preference {
    Target,
    Render,
    Overrides,
    Audio,
    Brightness,
}
type PreferenceEdits = [u64; 5];

#[derive(Default)]
pub(super) struct PreferenceDraftState {
    current: PreferenceEdits,
    confirmed: PreferenceEdits,
    submitted: std::collections::BTreeMap<u64, PreferenceEdits>,
}

#[derive(Default)]
pub struct Settings {
    pub(super) page: Page,
    pub(super) editor: crate::editor::Editor,
    pub validator: Option<SyncSender<Request>>,
    pub preview_enabled: bool,
    pub live_preview: Option<crate::live_preview::Control>,
    pub(super) live_generation: Option<Arc<Generation>>,
    pub(super) still_only: bool,
    pub(super) window_open: bool,
    pub(super) preview_request: Option<Arc<StillPreview>>,
    pub(super) still_attempt: Option<Arc<StillPreview>>,
    pub(super) preview_needs_choice: bool,
    pub(super) preview_image: Option<rune::Pixels>,
    pub(super) preview_notice: String,
    pub(super) screensaver_notice: String,
    pub(super) screensaver_pending: bool,
    pub(super) screensaver_settings: crate::screensaver_settings::Draft,
    pub(super) lock_export: crate::lock_export::Export,
    pub(super) saved_shader_notice: String,
    pub(super) copy_request: Option<Arc<PathBuf>>,
    pub(super) copy_focus: bool,
    pub(super) copy_notice: String,
    pub(super) preserve_empty_draft: bool,
    pub(super) brightness_open: bool,
    pub(super) brightness: BrightnessDraft,
    pub output: Option<DisplayTarget>,
    pub outputs: Vec<String>,
    pub display_draft: crate::displays::Draft,
    pub render_preferences: Store,
    pub render_policy: Policy,
    pub shader_preferences: crate::shader_preferences::Editor,
    pub override_drafts: std::collections::BTreeMap<String, crate::displays::Draft>,
    pub editing_overrides: bool,
    pub editing_name: Option<String>,
    pub audio: AudioMode,
    pub recipe: AudioRecipe,
    pub(super) preference_draft: PreferenceDraftState,
    pub(super) listing: Arc<Listing>,
    pub tidelines_still: Option<rune::Pixels>,
    pub library: PathBuf,
    pub folders: crate::folders::Folders,
    pub(super) draft: Option<PathBuf>,
    pub(super) confirmed_shader: Option<PathBuf>,
    pub(super) draft_explicit: bool,
    pub catalog_worker: Option<Sender<Command>>,
    pub worker: Option<SyncSender<Job>>,
    pub stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    pub session_endpoint: Option<Arc<crate::session::Primary>>,
    pub tray: Option<rune::Tray>,
    pub status: String,
    pub(super) status_kind: StatusKind,
    pub(super) playback_focused: bool,
    pub generation: u64,
    pub retry: bool,
    pub playback: Playback,
    pub quiet: Quiet,
    pub(super) quiet_epoch: u64,
    pub(super) quiet_starting: bool,
    pub login: crate::login::Login,
    pub login_notice: String,
}
impl Settings {
    pub(super) fn edit_preference(&mut self, field: Preference) {
        let edit = &mut self.preference_draft.current[field as usize];
        *edit = edit.wrapping_add(1);
    }

    fn preference_edited(&self, field: Preference) -> bool {
        self.preference_draft.current[field as usize]
            != self.preference_draft.confirmed[field as usize]
    }

    pub fn catalog_command(&self, command: Command) {
        if let Some(tx) = &self.catalog_worker {
            let _ = tx.send(command);
        }
    }
    pub fn refresh(&mut self, listing: Arc<Listing>) -> bool {
        if listing.epoch != self.folders.epoch || self.listing == listing {
            return false;
        }
        if self.draft.is_none() && self.confirmed_shader.is_none() && !self.preserve_empty_draft {
            self.draft = listing.picker_files().next().cloned();
        }
        self.listing = listing;
        self.sync_editor(false);
        if self.available().is_none() && self.live_generation.is_none() {
            self.reset_preview();
        }
        self.sync_live_preview();
        true
    }
    pub fn reset_preview(&mut self) {
        if let Some(live) = &self.live_preview {
            live.set(None);
        }
        self.live_generation = None;
        self.still_attempt = None;
        self.preview_image = None;
        self.preview_notice.clear();
    }
    pub fn preview_window_closed(&mut self) {
        self.window_open = false;
        self.copy_request = None;
        self.copy_focus = false;
        self.reset_preview();
    }
    pub(super) fn sync_editor(&mut self, focus: bool) {
        if !self.window_open || self.page != Page::Library || self.folders.open {
            return;
        }
        let available = self.available().cloned();
        if self.editor.open {
            if self.editor.dirty()
                || !self.editor.is_copy()
                || available
                    .as_ref()
                    .is_some_and(|path| self.editor.matches(path))
            {
                return;
            }
            self.editor = Default::default();
        }
        let Some(path) = available else {
            self.copy_request = None;
            self.copy_notice.clear();
            return;
        };
        if self.copy_request.as_deref() == Some(&path) {
            self.copy_focus |= focus;
            return;
        }
        if self.catalog_worker.is_some() {
            let path = Arc::new(path);
            self.copy_request = Some(path.clone());
            self.copy_focus = focus;
            self.copy_notice = "Loading shader source…".into();
            self.catalog_command(Command::EditCopy(path));
        }
    }
    pub(super) fn choose_shader(&mut self, path: PathBuf) {
        self.copy_request = None;
        self.copy_notice.clear();
        self.reset_preview();
        self.draft = Some(path);
        self.draft_explicit = true;
        self.confirmed_shader = None;
        self.editor = Default::default();
        self.sync_editor(false);
        self.request_preview();
    }
    fn request_preview(&mut self) {
        if !self.quiet.blocks_playback() && !self.quiet_starting {
            self.preview_needs_choice = false;
        }
        self.sync_live_preview();
    }
    fn suspend_previews(&mut self) {
        if let Some(request) = &self.preview_request {
            request.cancel();
        }
        self.reset_preview();
    }
    fn previews_suppressed(&self) -> bool {
        self.quiet.blocks_playback() || self.quiet_starting || self.preview_needs_choice
    }
    pub fn sync_live_preview(&mut self) {
        let target = if !self.still_only && self.preview_visible() {
            self.editor
                .live_source(self.selected(), self.available())
                .map(|(document, source)| (document, Some(source)))
                .or_else(|| {
                    self.available()
                        .map(|path| (Document::Library(path.clone()), None))
                })
        } else {
            None
        };
        let next = self.live_preview.as_ref().and_then(|live| live.set(target));
        let unchanged = match (&self.live_generation, &next) {
            (Some(a), Some(b)) => Arc::ptr_eq(a, b),
            (None, None) => true,
            _ => false,
        };
        if !unchanged {
            let same_document = self
                .live_generation
                .as_ref()
                .zip(next.as_ref())
                .is_some_and(|(old, new)| old.document == new.document);
            self.live_generation = next;
            self.still_attempt = None;
            if !same_document {
                self.preview_image = None;
            }
            self.preview_notice = if same_document {
                "Updating silent live preview…".into()
            } else if self.live_generation.is_some() {
                "Starting silent live preview…".into()
            } else {
                String::new()
            };
        }
        self.sync_still_preview();
    }
    pub fn live_frame(
        &mut self,
        generation: Arc<Generation>,
        frame: Result<Vec<u8>, String>,
    ) -> bool {
        if !self
            .live_generation
            .as_ref()
            .is_some_and(|active| Arc::ptr_eq(active, &generation))
        {
            return false;
        }
        match frame {
            Ok(bytes) => {
                const LIVE: &str = "Live preview · Silent; wallpaper unchanged.";
                let rebuild = self.preview_image.is_none() || self.preview_notice != LIVE;
                self.preview_image
                    .get_or_insert_with(rune::Pixels::new)
                    .set(validator::PREVIEW_WIDTH, validator::PREVIEW_HEIGHT, bytes);
                if rebuild {
                    self.preview_notice = LIVE.into();
                }
                rebuild
            }
            Err(message) => {
                self.preview_notice = if self.preview_image.is_some() {
                    format!("{message} Showing the previous frame.")
                } else {
                    message
                };
                true
            }
        }
    }
    fn preview_visible(&self) -> bool {
        !self.previews_suppressed()
            && self.window_open
            && self.page == Page::Library
            && !self.folders.open
    }
    pub(super) fn sync_still_preview(&mut self) {
        let target = ((self.still_only || self.live_preview.is_none())
            && self.preview_enabled
            && self.preview_visible())
        .then(|| self.available().cloned())
        .flatten();
        if self.still_attempt.as_deref().map(StillPreview::as_path) != target.as_deref() {
            self.still_attempt = None;
            self.preview_image = None;
            self.preview_notice.clear();
        }
        if self.still_attempt.is_some() || self.preview_request.is_some() {
            return;
        }
        let Some(request) = target.map(|path| Arc::new(StillPreview::new(path))) else {
            return;
        };
        if self
            .validator
            .as_ref()
            .is_some_and(|worker| worker.try_send(Request::Preview(request.clone())).is_ok())
        {
            self.preview_request = Some(request.clone());
            self.still_attempt = Some(request);
            self.preview_notice = "Rendering a silent preview…".into();
        }
    }
    pub fn preview_finished(
        &mut self,
        request: Arc<StillPreview>,
        result: Result<Vec<u8>, String>,
    ) {
        if !self
            .preview_request
            .as_ref()
            .is_some_and(|active| Arc::ptr_eq(active, &request))
        {
            return;
        }
        self.preview_request = None;
        if request.cancelled()
            || !self
                .still_attempt
                .as_ref()
                .is_some_and(|active| Arc::ptr_eq(active, &request))
        {
            self.sync_still_preview();
            return;
        }
        match result {
            Ok(bytes) => {
                self.preview_image = Some(rune::Pixels::from_rgba(
                    validator::PREVIEW_WIDTH,
                    validator::PREVIEW_HEIGHT,
                    bytes,
                ));
                self.preview_notice = "Preview ready. Silent still; wallpaper unchanged.".into();
            }
            Err(message) => self.preview_notice = message,
        }
    }
    pub(super) fn selected(&self) -> Option<&PathBuf> {
        self.draft.as_ref().or(self.confirmed_shader.as_ref())
    }
    pub(super) fn available(&self) -> Option<&PathBuf> {
        self.selected().filter(|p| {
            self.listing.epoch == self.folders.epoch && self.listing.files.binary_search(p).is_ok()
        })
    }
    fn status(&mut self, value: String) {
        self.set_status(StatusKind::Notice, value);
    }
    fn set_status(&mut self, kind: StatusKind, value: String) {
        self.status_kind = kind;
        eprintln!("Papertoy: {value}");
        self.status = value;
        self.refresh_tray();
    }
    pub fn refresh_tray(&self) {
        if let Some(tray) = &self.tray {
            let quiet = self.quiet.status();
            let tooltip = if self.status.starts_with(quiet) {
                format!("Papertoy: {}", self.status)
            } else if self.status.is_empty() {
                format!("Papertoy: {quiet}")
            } else {
                format!("Papertoy: {quiet} {}", self.status)
            };
            tray.set_tooltip(tooltip);
            tray.set_menu(crate::tray::menu(
                self.playback,
                self.quiet,
                self.quiet_toggle_disabled(),
            ));
        }
    }
    fn pending(&self) -> bool {
        self.status_kind.pending() || self.screensaver_pending
    }
    fn quiet_toggle_disabled(&self) -> bool {
        // A tray event can arrive before the first window-ready callback.
        // Don't let it displace the transaction that loads the saved revision.
        self.generation == 0 || self.pending()
    }
    pub fn toggle_quiet(&mut self) {
        if !self.quiet_toggle_disabled() {
            self.send(Action::SetQuiet(self.quiet != Quiet::On));
        }
    }
    pub fn send(&mut self, action: Action) {
        if self.pending()
            || (self.quiet.blocks_playback()
                && matches!(action, Action::Apply(..) | Action::Resume | Action::Retry))
        {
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
        let is_apply = matches!(action, Action::Apply(..));
        let is_screensaver = matches!(action, Action::UseAsScreensaver(_));
        let starting_quiet = matches!(action, Action::SetQuiet(true));
        let message = match action {
            Action::LoadDraft => "Reading saved wallpaper…",
            Action::SetQuiet(true) => "Turning on Quiet mode…",
            Action::SetQuiet(false) => "Turning off Quiet mode…",
            Action::Retry => "Retrying…",
            _ => "Waiting for renderer…",
        };
        if worker.try_send(Job(id, action, self.quiet_epoch)).is_err() {
            let message = "Worker unavailable. Restart Settings.".into();
            if is_screensaver {
                self.screensaver_status(message);
            } else {
                self.status(message);
            }
            return;
        }
        if is_apply {
            self.preference_draft
                .submitted
                .insert(id, self.preference_draft.current);
        }
        if is_screensaver {
            self.screensaver_pending = true;
            self.screensaver_status("Saving screensaver…".into());
            self.refresh_tray();
        } else {
            if starting_quiet {
                self.quiet_starting = true;
                self.suspend_previews();
            }
            self.generation = id;
            self.set_status(pending, message.into());
        }
    }
    pub fn report(&mut self, r: Report) {
        if r.screensaver {
            if std::mem::take(&mut self.screensaver_pending) {
                self.screensaver_status(r.text);
                self.refresh_tray();
            }
            return;
        }
        if !r.quiet_event && r.id != self.generation {
            return;
        }
        let quiet_changed = self.quiet_epoch != r.quiet_epoch;
        self.retry = r.retry;
        self.playback = r.playback;
        self.quiet = r.quiet;
        self.quiet_epoch = r.quiet_epoch;
        if self.quiet.blocks_playback() || quiet_changed {
            self.preview_needs_choice = true;
            self.suspend_previews();
        }
        if r.quiet_event {
            // A profile notification can arrive while a UI request is queued.
            // Update the gates immediately without claiming that request finished
            // or changing the user's draft/editor state.
            self.preference_draft.submitted.retain(|id, _| *id > r.id);
            if self.status_kind.pending() {
                self.refresh_tray();
            } else {
                self.status(r.text);
            }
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
        self.quiet_starting = false;
        // Retry may finish a previously parked Apply. Acknowledge the edits
        // it actually saved, not any typing that happened while it waited.
        if let Some(edits) = r
            .confirmed_apply
            .and_then(|id| self.preference_draft.submitted.remove(&id))
        {
            self.preference_draft.confirmed = edits;
        }
        self.preference_draft
            .submitted
            .retain(|id, _| Some(*id) == r.waiting_apply);
        if let Some(brightness) = r.restored_brightness
            && !self.preference_edited(Preference::Brightness)
        {
            self.brightness = BrightnessDraft(rune::TextEdit::new(brightness.to_string()));
        }
        if let Some((target, prefs, audio, recipe, overrides, shader)) = r.restored {
            if !self.preference_edited(Preference::Target) {
                self.output = Some(target);
            }
            if self.render_preferences.wallpaper().is_none()
                && !self.preference_edited(Preference::Render)
            {
                self.display_draft = prefs.into();
            }
            if !self.preference_edited(Preference::Overrides) {
                self.editing_overrides = false;
                self.editing_name = None;
                self.override_drafts = overrides.into_iter().map(|(n, p)| (n, p.into())).collect();
            }
            if !self.preference_edited(Preference::Audio) {
                self.audio = audio;
                self.recipe = recipe;
            }
            if !self.draft_explicit {
                self.reset_preview();
                self.draft = None;
                self.confirmed_shader = Some(shader);
            }
        }
        self.sync_editor(false);
        self.sync_live_preview();
        self.set_status(kind, r.text);
    }
    fn screensaver_status(&mut self, message: String) {
        eprintln!("Papertoy: {message}");
        self.screensaver_notice = message;
    }
    pub(super) fn use_as_screensaver(&mut self) {
        if self.screensaver_pending {
            return;
        }
        if self.editor.open && self.editor.dirty() {
            self.screensaver_status(
                "Save a copy and select it, or discard your edits before setting the screensaver."
                    .into(),
            );
            return;
        }
        if self.status_kind.pending() {
            self.screensaver_status(
                "Wait for the wallpaper request to finish, then try again.".into(),
            );
            return;
        }
        if let Some(path) = self.available().cloned() {
            self.send(Action::UseAsScreensaver(path));
        }
    }
    fn apply(&mut self, _: &mut Tx) {
        // Bootstrap must observe the saved revision before any draft is submitted.
        if self.pending()
            || self.generation == 0
            || self.quiet.blocks_playback()
            || self.playback == Playback::Paused
        {
            return;
        }
        if self.editor.open && self.editor.dirty() {
            self.status("Save a copy and select it, or discard your edits before applying.".into());
            return;
        }
        let shader = if self.confirmed_shader.is_some() {
            Some(ShaderSource::Confirmed)
        } else {
            self.available().cloned().map(ShaderSource::Library)
        };
        let Some(shader) = shader else {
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
        let defaults = match self.display_draft.preferences() {
            Ok(p) => p,
            Err(why) => {
                self.status(why.into());
                return;
            }
        };
        if let Some(error) = self.render_preferences.error() {
            self.status(error.to_owned());
            return;
        }
        let recommendation = self
            .selected()
            .map(|p| self.render_preferences.recommendation(p))
            .unwrap_or_default();
        let policy = self.render_policy;
        let global = policy.resolve(defaults, recommendation);
        // All Displays forwards the sparse overrides to the renderer. A
        // single connector gets the same precedence through its startup args.
        let effective = match output {
            DisplayTarget::Named(name) => overrides
                .get(name)
                .map_or(global, |p| crate::render_preferences::layer(global, *p)),
            DisplayTarget::All => global,
        };
        // If there is nothing new to store, keep the legacy initialization
        // path. Otherwise save the *raw* UI defaults before queuing an Apply
        // that could confirm different effective values (including on Retry).
        let wallpaper = Wallpaper { policy, defaults };
        let saved = self.render_preferences.wallpaper();
        if (saved.is_some() || policy != Policy::default() || effective != defaults)
            && saved != Some(wallpaper)
            && let Err(error) = self.render_preferences.save_wallpaper(wallpaper)
        {
            self.status(error);
            return;
        }
        self.send(Action::Apply(
            shader,
            output.clone(),
            effective,
            self.audio,
            self.recipe,
            overrides,
            brightness,
        ));
    }
    pub fn ready(&mut self) {
        self.window_open = true;
        self.sync_editor(false);
        self.sync_live_preview();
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
// Hide and Quit belong to the window, not one page. Keep one definition so the
// footer, the folder manager, and any future page expose the same controls,
// keys, and behavior.
pub(super) fn window_actions(k: &Kit) -> El {
    row()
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
        ))
}
fn audio_controls(s: &Settings, k: &Kit) -> El {
    let mut modes = row().flex_wrap().gap(space::S2);
    for (label, mode) in [
        ("Off", AudioMode::Off),
        ("System playback", AudioMode::SystemPlayback),
    ] {
        modes = modes.child(
            crate::displays::choice(k, label, s.audio == mode, move |s| {
                if s.audio == mode {
                    return;
                }
                s.edit_preference(Preference::Audio);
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
            crate::displays::choice(k, label, s.recipe == recipe, move |s| {
                if s.recipe != recipe {
                    s.edit_preference(Preference::Audio);
                    s.recipe = recipe;
                }
            })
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

fn shell(s: &Settings, k: &Kit, gutter: f32, width: f32, height: f32) -> El {
    // Give scroll panes an explicit viewport in zoomed points. Measuring a
    // percentage-height root against its children can let the footer escape
    // the viewport when system text size changes.
    let window = col().key("settings").size(width, height).fill(k.c.page);
    let tabs = SegmentedControl::new(
        &["Library", "Settings"],
        Some(usize::from(s.page == Page::Settings)),
    )
    .as_tabs()
    .label("PaperToy pages")
    .fit()
    .controls(0, "library-page")
    .controls(1, "settings-page")
    .on_pick(|s: &mut Settings, index, _| {
        let opening_library = index == 0 && s.page != Page::Library;
        s.page = if index == 0 {
            Page::Library
        } else {
            Page::Settings
        };
        s.sync_editor(false);
        if opening_library {
            s.request_preview();
        } else {
            s.sync_live_preview();
        }
    })
    .build(k)
    .key("main-tabs");
    let toolbar = row()
        .w_full()
        .justify_between()
        .gap(space::S2)
        .flex_wrap()
        .px(gutter)
        .py(space::S2)
        .fill(k.c.bg_base)
        .border_sides([0., 0., 1., 0.], k.c.border_muted)
        .child(tabs);
    let label = match s.playback {
        Playback::Running => "Pause wallpaper",
        Playback::Paused => "Resume wallpaper",
        Playback::Idle => return window.child(toolbar),
    };
    // One shared control stays mounted and focused while the worker replies.
    let control = button(k, label, ButtonVariant::Neutral, |s, _| match s.playback {
        Playback::Running => s.send(Action::Pause),
        Playback::Paused => s.send(Action::Resume),
        Playback::Idle => (),
    })
    .key("playback")
    .disabled(s.playback == Playback::Paused && s.quiet.blocks_playback())
    .on_focus_change(|s: &mut Settings, focused, _| {
        s.playback_focused = focused;
        if !focused && s.status_kind == StatusKind::PlaybackResult {
            s.status_kind = StatusKind::Notice;
        }
    });
    let control = if s.status_kind.describes_playback() {
        // Keep the action and result in one utterance for screen readers.
        control
            .busy(s.status_kind.pending())
            .label(format!("{label}. {}", s.status))
    } else {
        control
    };
    window.child(toolbar.child(control))
}

const COMPACT_WIDTH: f32 = 520.;
const LIBRARY_SPLIT_WIDTH: f32 = 650.;
fn library_confirmed_notice(s: &Settings) -> Option<String> {
    let path = s.confirmed_shader.as_deref()?;
    Some(format!(
        "Apply keeps the saved version of {}. Select the shader again in Library to use the current file instead.",
        name(path)
    ))
}

pub fn view(s: &Settings, cx: &mut Cx<Settings>) -> El {
    // Rune lays out the entire view in zoomed points, including Kit controls
    // and editable text. Output DPI is already accounted for by the host.
    cx.zoom(cx.system_text_scale());
    let (width, height) = cx.window_size();
    let compact = width < COMPACT_WIDTH || height < 300.;
    let k = crate::appearance::kit(cx.system_dark(), cx.system_reduced_transparency());
    let caption = |v: &str| text(v).wrap().font(k.ty.ui).color(k.c.text_muted);
    let heading = |v: &str| {
        text(v)
            .role("heading")
            .font(k.ty.body_medium)
            .color(k.c.text_base)
    };
    let gutter = if width >= COMPACT_WIDTH {
        space::S6
    } else {
        space::S3
    };
    let window = shell(s, k, gutter, width, height);
    if s.page == Page::Library && s.folders.open {
        return window.child(
            s.page
                .panel()
                .grow(1.)
                .min_h(0.)
                .child(crate::folders::view(s, k, gutter).grow(1.).min_h(0.)),
        );
    }
    let library_header = row()
        .w_full()
        .items_center()
        .justify_between()
        .flex_wrap()
        .gap(space::S2)
        .child(
            text("Shader library")
                .role("heading")
                .font(type_::TITLE)
                .color(k.c.text_base),
        )
        .children(s.live_preview.is_some().then(|| {
            Button::new("Live preview")
                .variant(ButtonVariant::Neutral)
                .control_size(ControlSize::Large)
                .disabled(s.quiet.blocks_playback() || s.quiet_starting)
                .pressed(!s.still_only && !s.previews_suppressed())
                .on_press(|s: &mut Settings| {
                    if !s.quiet.blocks_playback() && !s.quiet_starting {
                        s.still_only = !s.still_only && !s.preview_needs_choice;
                        s.request_preview();
                    }
                })
                .build(k)
                .key("Live preview")
                .press_on_return()
        }));
    let mut library = col().gap(space::S2).child(library_header).child(caption(
        "Choose a shader. Your wallpaper stays as it is until you apply.",
    ));
    if !s.listing.unavailable.is_empty() {
        library = library.child(caption("Some folders are unavailable. Check Manage folders; the library will retry automatically."));
    }
    let bundled_preview = s.tidelines_still.as_ref().filter(|_| {
        !s.previews_suppressed()
            && !s
                .live_generation
                .as_ref()
                .is_some_and(|generation| generation.document == Document::New)
            && s.available()
                .is_some_and(|path| s.listing.tidelines.contains(path))
    });
    let preview = s.preview_image.as_ref().or(bundled_preview);
    let wide_library = width >= LIBRARY_SPLIT_WIDTH;
    let confirmed_notice = library_confirmed_notice(s);
    let use_as_screensaver = || {
        Button::new("Use as screensaver")
            .variant(ButtonVariant::Neutral)
            .control_size(ControlSize::Large)
            .disabled(s.available().is_none())
            .on_press(Settings::use_as_screensaver)
            .build(k)
            .key("Use as screensaver")
            .press_on_return()
    };
    let screensaver_status = || {
        (!s.screensaver_notice.is_empty()).then(|| {
            caption(&s.screensaver_notice)
                .key("screensaver-status")
                .live_region(LiveRegion::Polite)
        })
    };
    let mut viewport = col().min_w(0.).gap(space::S1).child(
        row()
            .items_center()
            .justify_between()
            .gap(space::S1)
            .flex_wrap()
            .child(heading("Shader preview"))
            .children((!compact).then(|| use_as_screensaver())),
    );
    if !compact {
        viewport = viewport
            .child(crate::lock_export::library(s, k))
            .children(screensaver_status());
    }
    viewport = if let Some(still) = preview {
        viewport
            .child(
                rune::el()
                    .w_full()
                    .max_w(384.)
                    .aspect_ratio(16. / 9.)
                    .pixels_fit(still, rune::SurfaceFit::Fit),
            )
            .children((s.preview_image.is_none()).then(|| {
                caption("Tidelines · Silent still. Brightness and playback effects not shown.")
            }))
    } else {
        viewport.child(
            col()
                .w_full()
                .max_w(384.)
                .aspect_ratio(16. / 9.)
                .fill(k.c.bg_base)
                .padding(space::S3)
                .child(caption(if s.quiet.blocks_playback() || s.quiet_starting {
                    "Automatic previews are stopped for Quiet mode."
                } else {
                    "Select a shader to preview it here."
                })),
        )
    };
    if compact {
        // Large text can put the preview below the fold if the two export
        // actions wrap above it. Keep their focus order and move them below.
        viewport = viewport
            .child(row().flex_wrap().child(use_as_screensaver()))
            .child(crate::lock_export::library(s, k))
            .children(screensaver_status());
    }
    if !s.preview_notice.is_empty() {
        viewport = viewport.child(caption(&s.preview_notice).live_region(LiveRegion::Polite));
    }
    if let Some(notice) = &confirmed_notice {
        viewport = viewport.child(
            caption(notice)
                .key("library-confirmed-shader")
                .live_region(LiveRegion::Polite),
        );
    }
    let mut shader_list = col().min_w(0.).gap(space::S1);
    if s.listing.files.is_empty() {
        shader_list = shader_list.child(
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
        let selected = s.draft.as_ref().or(s.confirmed_shader.as_ref()) == Some(path);
        let chosen = path.clone();
        shader_list = shader_list.child(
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
            .on_press_tx(move |s: &mut Settings, tx| {
                crate::editor::select(s, tx, chosen.clone());
            })
            .build(k)
            .w_full()
            .justify_start()
            .key(path.to_string_lossy().into_owned())
            .press_on_return(),
        );
    }
    // Bound the list even with many watched shaders. The preview and editor
    // stay reachable without scrolling past every file.
    let shader_list = col()
        .min_w(0.)
        .max_h(260.)
        .scroll(ScrollSpec::default())
        .child(shader_list.w_full());
    let picker = col()
        .min_w(0.)
        .gap(space::S1)
        .child(shader_list)
        .children(crate::shader_preferences::view(s, k));
    library = library.child(if wide_library {
        row()
            .w_full()
            .items_start()
            .gap(space::S3)
            .child(picker.grow(1.))
            .child(viewport.grow(1.))
    } else {
        col()
            .w_full()
            .gap(space::S3)
            .child(picker.w_full())
            .child(viewport.w_full())
    });
    let mut library_actions = row().gap(space::S2).flex_wrap();
    if !s.editor.open || (s.editor.is_copy() && !s.editor.dirty()) {
        library_actions =
            library_actions.child(button(k, "New Shader", ButtonVariant::Neutral, |s, tx| {
                s.copy_request = None;
                s.copy_notice.clear();
                s.saved_shader_notice.clear();
                s.editor.begin_new(s.selected().cloned());
                s.sync_live_preview();
                tx.focus("shader-name", true);
                tx.scroll_into_view("shader-name");
            }));
    }
    if s.available().is_some() {
        if !s.editor.open || (s.editor.is_copy() && !s.editor.dirty()) {
            library_actions =
                library_actions.child(button(k, "Edit a copy", ButtonVariant::Neutral, |s, tx| {
                    if s.editor.open {
                        tx.focus("shader-source", true);
                        tx.scroll_into_view("shader-source");
                    } else {
                        s.sync_editor(true);
                    }
                }));
        }
    }
    library_actions = library_actions.child(button(
        k,
        "Manage folders",
        ButtonVariant::Neutral,
        |s, tx| {
            s.copy_request = None;
            s.copy_notice.clear();
            s.folders.open = true;
            s.sync_live_preview();
            tx.focus("choose-folder", true);
        },
    ));
    library = library.child(library_actions);
    if !s.copy_notice.is_empty() {
        library = library.child(caption(&s.copy_notice).live_region(LiveRegion::Polite));
    }
    if !s.saved_shader_notice.is_empty() {
        library = library.child(caption(&s.saved_shader_notice).live_region(LiveRegion::Polite));
    }
    if s.editor.open {
        // Keep the code field short enough to reveal above the footer. Height
        // is in zoomed points, so this also covers enlarged text.
        let reserved = if compact { 132. } else { 226. };
        let source_height = (height - reserved).clamp(84., 256.);
        library = library.child(crate::editor::view(s, k, source_height));
    }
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
                            .on_change(|s: &mut Settings, _| {
                                s.edit_preference(Preference::Brightness)
                            })
                            .build(k)
                            .key("brightness-percent"),
                    )
                    .child(button(
                        k,
                        "Reset to 100%",
                        ButtonVariant::Neutral,
                        |s, _| {
                            if s.brightness.0.text != "100" {
                                s.edit_preference(Preference::Brightness);
                                s.brightness = Default::default();
                            }
                        },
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
        .or_else(|| s.confirmed_shader.as_deref().map(name))
        .unwrap_or("None");
    let mut actions = row().gap(space::S2).flex_wrap();
    if s.playback != Playback::Paused {
        actions = actions.child(
            Button::new("Apply wallpaper")
                .variant(ButtonVariant::Contrast)
                .control_size(ControlSize::Large)
                .disabled(
                    s.quiet.blocks_playback()
                        || (s.available().is_none() && s.confirmed_shader.is_none()),
                )
                .on_press_tx(Settings::apply)
                .build(k)
                .key("Apply wallpaper")
                .press_on_return(),
        );
    }
    if s.retry && !s.quiet.blocks_playback() {
        actions = actions.child(button(k, "Retry", ButtonVariant::Neutral, |s, _| {
            s.send(Action::Retry)
        }));
    }
    let window_actions = window_actions(k);
    let section = || col().w_full().gap(space::S1);
    let startup = section().child(heading("Startup"));
    let startup = if s.login.managed_tray {
        startup.child(caption(crate::login::MANAGED_TRAY_NOTICE))
    } else {
        startup
            .child(button(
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
            ))
            .child(
                text(&s.login_notice)
                    .wrap()
                    .live_region(LiveRegion::Polite)
                    .font(k.ty.ui)
                    .color(k.c.text_base),
            )
    }
    .child(
        Button::new(s.quiet.toggle_label())
            .variant(ButtonVariant::Neutral)
            .control_size(ControlSize::Large)
            .disabled(s.quiet_toggle_disabled())
            .on_press(Settings::toggle_quiet)
            .build(k)
            .key("quiet-mode")
            .press_on_return(),
    )
    .child(caption(match s.quiet {
        Quiet::On => "Quiet mode is on. Wallpaper playback and automatic previews are stopped.",
        Quiet::Off => "Quiet mode is off. Turn it on to stop wallpaper and automatic previews.",
        Quiet::Unavailable => {
            "Quiet mode status is unavailable. Wallpaper and previews won’t start."
        }
    }));
    let options = col().grow(1.).min_w(0.).gap(space::S3).px(gutter).py(space::S3)
        .child(crate::displays::view(s, k))
        .child(crate::screensaver_settings::view(s, k))
        .child(crate::lock_export::settings(s, k))
        .child(brightness)
        .child(section().child(heading("Audio")).child(audio_controls(s, k))
            .child(caption("System playback uses output audio, never a microphone. Capture may be unavailable.")))
        .child(startup);
    let content = if s.page == Page::Library {
        library.w_full().min_w(0.).px(gutter).py(space::S3)
    } else {
        options.w_full()
    };
    let scroll = || {
        s.page
            .panel()
            .grow(1.)
            .min_h(0.)
            .scroll(ScrollSpec::default())
            .child(content)
    };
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
    if s.confirmed_shader.is_some() {
        draft = draft.child(caption(
            "Using the saved shader. Choose a shader in Library to switch.",
        ));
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
    let summary = if width >= COMPACT_WIDTH {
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
    if compact && s.page == Page::Library && preview.is_some() && height >= 260. {
        // At enlarged text sizes scroll the tall summary, not the action row.
        window.child(scroll().child(footer)).child(
            controls
                .px(gutter)
                .py(space::S2)
                .fill(k.c.bg_base)
                .border_sides([1., 0., 0., 0.], k.c.border_muted),
        )
    } else if compact {
        window.child(scroll().child(footer.child(controls)))
    } else {
        window.child(scroll()).child(footer.child(controls))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn library_cue_follows_the_confirmed_shader() {
        let mut s = Settings {
            confirmed_shader: Some("/library/Tidelines.glsl".into()),
            ..Default::default()
        };
        let notice = library_confirmed_notice(&s).expect("a restored shader needs a cue");
        assert!(notice.contains("saved version of Tidelines"), "{notice}");
        s.choose_shader("/library/Tidelines.glsl".into());
        assert_eq!(library_confirmed_notice(&s), None);
    }
    #[test]
    fn automatic_editor_loads_only_the_current_selection() {
        let (tx, rx) = std::sync::mpsc::channel();
        let mut s = Settings {
            catalog_worker: Some(tx),
            window_open: true,
            ..Default::default()
        };
        s.refresh(Arc::new(Listing {
            files: vec!["/A.glsl".into(), "/B.glsl".into()],
            ..Default::default()
        }));
        let Command::EditCopy(old) = rx.try_recv().unwrap() else {
            panic!("expected the automatic source request")
        };
        s.choose_shader("/B.glsl".into());
        let Command::EditCopy(current) = rx.try_recv().unwrap() else {
            panic!("expected the source request for the new selection")
        };
        crate::editor::open_copy(&mut s, &mut Tx::default(), old, Ok("old source".into()));
        assert!(!s.editor.open);
        crate::editor::open_copy(
            &mut s,
            &mut Tx::default(),
            current,
            Ok("current source".into()),
        );
        assert!(s.editor.matches(&"/B.glsl".into()));
        assert!(!s.editor.dirty());
    }

    #[test]
    fn preview_completion_after_selection_changes_cannot_update_the_new_shader() {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            validator: Some(tx),
            preview_enabled: true,
            still_only: true,
            window_open: true,
            ..Default::default()
        };
        s.refresh(Arc::new(Listing {
            files: vec!["/A.glsl".into(), "/B.glsl".into()],
            ..Default::default()
        }));
        let Request::Preview(old) = rx.try_recv().unwrap() else {
            panic!("expected preview")
        };
        assert_eq!(old.as_path(), std::path::Path::new("/A.glsl"));
        s.choose_shader("/B.glsl".into());
        assert!(rx.try_recv().is_err(), "old preview is still in flight");
        s.preview_finished(old, Err("late reply".into()));
        assert!(s.preview_image.is_none() && !s.preview_notice.contains("late reply"));
        assert!(
            matches!(rx.try_recv(), Ok(Request::Preview(path)) if path.as_path() == std::path::Path::new("/B.glsl"))
        );
    }

    #[test]
    fn live_default_switches_to_still_and_ignores_a_reply_after_turning_back_on() {
        let (control, _wake) = crate::live_preview::Control::channel();
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            live_preview: Some(control),
            validator: Some(tx),
            preview_enabled: true,
            window_open: true,
            ..Default::default()
        };
        s.refresh(Arc::new(Listing {
            files: vec!["/A.glsl".into()],
            ..Default::default()
        }));
        assert!(s.live_generation.is_some());
        assert!(rx.try_recv().is_err());

        s.still_only = true;
        s.sync_live_preview();
        assert!(s.live_generation.is_none());
        let Request::Preview(still) = rx.try_recv().unwrap() else {
            panic!("turning off live did not request a still")
        };

        s.still_only = false;
        s.sync_live_preview();
        s.preview_finished(still, Err("old still".into()));
        assert!(s.live_generation.is_some());
        assert!(!s.preview_notice.contains("old still"));
    }

    #[test]
    fn packaged_preview_uses_a_still_when_the_live_worker_is_unavailable() {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            validator: Some(tx),
            preview_enabled: true,
            window_open: true,
            ..Default::default()
        };
        s.refresh(Arc::new(Listing {
            files: vec!["/A.glsl".into()],
            ..Default::default()
        }));
        assert!(matches!(
            rx.try_recv(),
            Ok(Request::Preview(path)) if path.as_path() == std::path::Path::new("/A.glsl")
        ));
    }

    #[test]
    fn early_tray_action_cannot_replace_the_saved_draft_bootstrap() {
        let (worker, jobs) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            worker: Some(worker),
            ..Default::default()
        };
        s.toggle_quiet();
        assert!(jobs.try_recv().is_err() && s.generation == 0);
        s.send(Action::LoadDraft);
        assert!(matches!(jobs.try_recv(), Ok(Job(1, Action::LoadDraft, 0))));
    }

    #[test]
    fn quiet_cancels_queued_still_and_off_does_not_request_a_replacement() {
        let (validate, incoming) = std::sync::mpsc::sync_channel(1);
        let (worker, jobs) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            validator: Some(validate),
            worker: Some(worker),
            preview_enabled: true,
            window_open: true,
            generation: 1,
            ..Default::default()
        };
        s.refresh(Arc::new(Listing {
            files: vec!["/A.glsl".into()],
            ..Default::default()
        }));
        s.toggle_quiet();
        assert!(matches!(
            jobs.try_recv(),
            Ok(Job(2, Action::SetQuiet(true), 0))
        ));
        let Request::Preview(queued) = incoming.try_recv().unwrap() else {
            panic!("expected a queued preview");
        };
        assert!(queued.cancelled());
        s.toggle_quiet(); // An outstanding transaction also gates the tray callback.
        assert!(jobs.try_recv().is_err());
        s.report(Report {
            id: 2,
            quiet: Quiet::On,
            quiet_epoch: 1,
            ..Default::default()
        });
        assert!(s.previews_suppressed());
        s.send(Action::Resume);
        s.send(Action::Retry);
        s.apply(&mut Tx::default());
        assert!(jobs.try_recv().is_err());
        s.toggle_quiet();
        assert!(matches!(
            jobs.try_recv(),
            Ok(Job(3, Action::SetQuiet(false), 1))
        ));
        s.report(Report {
            id: 3,
            quiet: Quiet::Off,
            quiet_epoch: 2,
            ..Default::default()
        });
        s.preview_finished(queued, Err("late reply".into()));
        s.sync_live_preview(); // Includes automatic editor and catalog updates.
        assert!(incoming.try_recv().is_err() && !s.preview_notice.contains("late reply"));
        s.choose_shader("/A.glsl".into());
        assert!(
            matches!(incoming.try_recv(), Ok(Request::Preview(request)) if !request.cancelled())
        );
    }

    #[test]
    fn quiet_cancels_live_generation_but_failed_save_can_preview_again() {
        let (live, _wake) = crate::live_preview::Control::channel();
        let (worker, jobs) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            live_preview: Some(live),
            worker: Some(worker),
            window_open: true,
            generation: 1,
            ..Default::default()
        };
        s.refresh(Arc::new(Listing {
            files: vec!["/A.glsl".into()],
            ..Default::default()
        }));
        let old = s.live_generation.clone().unwrap();
        s.toggle_quiet();
        assert!(matches!(
            jobs.try_recv(),
            Ok(Job(2, Action::SetQuiet(true), 0))
        ));
        assert!(s.live_generation.is_none());
        s.sync_live_preview();
        assert!(s.live_generation.is_none());
        assert!(!s.live_frame(old.clone(), Err("obsolete".into())));

        s.report(Report {
            id: 2,
            text: "Could not save Quiet mode: fixture fault.".into(),
            ..Default::default()
        });
        assert_eq!(s.quiet, Quiet::Off);
        assert!(s.status.starts_with("Could not save Quiet mode:"));
        assert!(!Arc::ptr_eq(&old, s.live_generation.as_ref().unwrap()));
    }

    #[test]
    fn quiet_profile_event_cancels_preview_without_overwriting_draft_or_pending_status() {
        let (live, _wake) = crate::live_preview::Control::channel();
        let (worker, jobs) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            live_preview: Some(live),
            worker: Some(worker),
            window_open: true,
            output: Some(DisplayTarget::All),
            generation: 1,
            ..Default::default()
        };
        s.refresh(Arc::new(Listing {
            files: vec!["/A.glsl".into()],
            ..Default::default()
        }));
        s.choose_shader("/A.glsl".into());
        let old = s.live_generation.clone().unwrap();
        s.apply(&mut Tx::default());
        assert!(matches!(jobs.try_recv(), Ok(Job(2, Action::Apply(..), 0))));
        let pending_text = s.status.clone();
        s.report(Report {
            id: 1,
            quiet_event: true,
            quiet_epoch: 1,
            quiet: Quiet::Off, // On and Off occurred between observations.
            text: "Quiet mode changed externally.".into(),
            ..Default::default()
        });
        assert!(s.pending() && s.status == pending_text);
        assert!(s.preference_draft.submitted.contains_key(&2));
        assert!(s.window_open && s.draft_explicit);
        assert_eq!(s.draft.as_deref(), Some(std::path::Path::new("/A.glsl")));
        assert!(s.live_generation.is_none() && !s.live_frame(old, Err("stale".into())));
        s.report(Report {
            id: 2,
            quiet_epoch: 1,
            text: "Quiet mode changed. Start wallpaper again when ready.".into(),
            ..Default::default()
        });
        assert!(!s.pending() && s.live_generation.is_none());
        s.apply(&mut Tx::default());
        assert!(matches!(jobs.try_recv(), Ok(Job(3, Action::Apply(..), 1))));
    }

    #[test]
    fn restored_shader_replaces_the_automatic_library_pick() {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            worker: Some(tx),
            generation: 1,
            ..Default::default()
        };
        let listing = Arc::new(Listing {
            files: vec!["/A.glsl".into(), "/B.glsl".into()],
            ..Default::default()
        });
        s.refresh(listing);
        assert_eq!(s.draft.as_deref(), Some(std::path::Path::new("/A.glsl")));
        s.report(Report {
            id: 1,
            text: "Restored B".into(),
            restored: Some((
                DisplayTarget::All,
                Default::default(),
                AudioMode::Off,
                AudioRecipe::ShaderOnly,
                Default::default(),
                "/B.glsl".into(),
            )),
            restored_brightness: Some(100),
            retry: false,
            playback: Playback::Running,
            ..Default::default()
        });
        s.brightness = BrightnessDraft(rune::TextEdit::new("50"));
        s.apply(&mut Tx::default());
        assert!(matches!(
            rx.try_recv(),
            Ok(Job(2, Action::Apply(ShaderSource::Confirmed, .., 50), 0))
        ));
    }

    #[test]
    fn restore_updates_untouched_preferences_without_resetting_edits() {
        let mut s = Settings {
            output: Some(DisplayTarget::All),
            audio: AudioMode::SystemPlayback,
            recipe: AudioRecipe::SoftGlow,
            brightness: BrightnessDraft(rune::TextEdit::new("not a number")),
            ..Default::default()
        };
        for field in [
            Preference::Target,
            Preference::Audio,
            Preference::Brightness,
        ] {
            s.edit_preference(field);
        }
        let prefs = papertoy_profile_store::RenderPreferences {
            fps_cap: Some(24),
            ..Default::default()
        };
        s.report(Report {
            restored: Some((
                DisplayTarget::Named("saved".into()),
                prefs,
                AudioMode::Off,
                AudioRecipe::ShaderOnly,
                Default::default(),
                "/saved.glsl".into(),
            )),
            ..Default::default()
        });
        // READY may arrive on a later Retry after the saved display reconnects.
        s.report(Report {
            restored_brightness: Some(27),
            ..Default::default()
        });
        assert!(s.output == Some(DisplayTarget::All));
        assert!(s.audio == AudioMode::SystemPlayback && s.recipe == AudioRecipe::SoftGlow);
        assert_eq!(s.brightness.0.text, "not a number");
        assert_eq!(s.display_draft.preferences().unwrap().fps_cap, Some(24));
    }

    #[test]
    fn confirmed_render_values_never_replace_local_defaults_or_pending_edits() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = Store::load(&dir.path().join("private"));
        let defaults = papertoy_profile_store::RenderPreferences {
            resolution: Some([640, 480]),
            fps_cap: Some(30),
        };
        let effective = papertoy_profile_store::RenderPreferences {
            resolution: Some([320, 240]),
            fps_cap: Some(24),
        };
        store
            .save_wallpaper(Wallpaper {
                policy: Policy::UseShader,
                defaults,
            })
            .unwrap();
        let mut s = Settings {
            render_preferences: store,
            display_draft: defaults.into(),
            ..Default::default()
        };
        let report = || Report {
            restored: Some((
                DisplayTarget::All,
                effective,
                AudioMode::Off,
                AudioRecipe::ShaderOnly,
                Default::default(),
                "/saved.glsl".into(),
            )),
            ..Default::default()
        };
        s.report(report());
        assert_eq!(s.display_draft.preferences().unwrap(), defaults);
        s.render_policy = Policy::Override;
        s.display_draft = Default::default();
        s.edit_preference(Preference::Render);
        s.report(report());
        assert_eq!(s.display_draft.preferences().unwrap(), Default::default());
        assert_eq!(s.render_policy, Policy::Override);
        assert_eq!(s.render_preferences.wallpaper().unwrap().defaults, defaults);
    }

    #[test]
    fn retry_confirms_parked_apply_without_consuming_newer_edits() {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            worker: Some(tx),
            ..Default::default()
        };
        s.edit_preference(Preference::Render);
        s.edit_preference(Preference::Brightness);
        s.send(Action::Apply(
            ShaderSource::Confirmed,
            DisplayTarget::All,
            Default::default(),
            AudioMode::Off,
            AudioRecipe::ShaderOnly,
            Default::default(),
            40,
        ));
        assert!(matches!(rx.try_recv(), Ok(Job(1, Action::Apply(..), 0))));
        s.report(Report {
            id: 1,
            waiting_apply: Some(1),
            ..Default::default()
        });
        s.edit_preference(Preference::Brightness);
        s.send(Action::Retry);
        assert!(matches!(rx.try_recv(), Ok(Job(2, Action::Retry, 0))));
        s.report(Report {
            id: 2,
            confirmed_apply: Some(1),
            ..Default::default()
        });
        assert!(!s.preference_edited(Preference::Render));
        assert!(s.preference_edited(Preference::Brightness));
        assert!(s.preference_draft.submitted.is_empty());
    }

    #[test]
    fn apply_does_not_start_a_wallpaper_while_paused() {
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let mut s = Settings {
            worker: Some(tx),
            generation: 1,
            playback: Playback::Paused,
            output: Some(DisplayTarget::All),
            confirmed_shader: Some("/saved.glsl".into()),
            ..Default::default()
        };
        s.apply(&mut Tx::default());
        assert!(rx.try_recv().is_err());
        s.playback = Playback::Running;
        s.apply(&mut Tx::default());
        assert!(matches!(rx.try_recv(), Ok(Job(2, Action::Apply(..), 0))));
    }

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
            matches!(rx.try_recv(), Ok(Job(2, Action::Apply(ShaderSource::Library(p), ..), 0)) if p == std::path::Path::new("/cyan"))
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
            let Job(id, _, _) = rx.try_recv().unwrap();
            assert!(s.status_kind.pending() && s.status_kind.describes_playback());
            s.report(Report {
                id,
                text: "result".into(),
                restored: None,
                restored_brightness: None,
                retry: false,
                playback,
                ..Default::default()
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
            ShaderSource::Library("/first".into()),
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
            matches!(rx.try_recv(),Ok(Job(1,Action::Apply(ShaderSource::Library(p),_,_,AudioMode::Off,AudioRecipe::ShaderOnly,_,100),0)) if p==std::path::Path::new("/first"))
        );
        assert!(rx.try_recv().is_err());
        s.report(Report {
            id: 0,
            text: "stale".into(),
            restored: None,
            restored_brightness: None,
            retry: true,
            playback: Playback::Idle,
            ..Default::default()
        });
        assert!(s.status_kind == StatusKind::Pending && !s.retry && s.status != "stale");
        s.report(Report {
            id: 1,
            text: "confirmed first".into(),
            restored: None,
            restored_brightness: None,
            retry: false,
            playback: Playback::Running,
            ..Default::default()
        });
        assert!(
            !s.status_kind.pending()
                && s.draft.as_deref() == Some(std::path::Path::new("/second"))
                && s.status == "confirmed first"
        );
    }
}
