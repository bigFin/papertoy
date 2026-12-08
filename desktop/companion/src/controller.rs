//! Serialized worker: snapshots and revision tokens never come back from the UI.
#[cfg(test)]
mod tests;
use crate::wire::{self, Renderer};
use papertoy_profile_store::{
    self as store, AudioMode, AudioRecipe, ConfirmedProfile, DisplayTarget, OutputOverrides,
    RenderPreferences, SavedProfile, StoreError,
};
use std::fs::{self, File};
use std::io::{self, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
    mpsc::{Receiver, RecvTimeoutError},
};
use std::time::Duration;

pub enum ShaderSource {
    Library(PathBuf),
    Confirmed,
}

pub enum Action {
    Restore,
    LoginRestore,
    LoadDraft,
    Pause,
    Resume,
    SetQuiet(bool),
    Apply(
        ShaderSource,
        DisplayTarget,
        RenderPreferences,
        AudioMode,
        AudioRecipe,
        OutputOverrides,
        u8,
    ),
    UseAsScreensaver(PathBuf),
    Retry,
}
pub struct Job(pub u64, pub Action);
#[derive(Default, Copy, Clone, PartialEq, Eq)]
pub enum Playback {
    #[default]
    Idle,
    Running,
    Paused,
}
#[derive(Default, Copy, Clone, Debug, PartialEq, Eq)]
pub enum Quiet {
    #[default]
    Off,
    On,
    Unavailable,
}
impl Quiet {
    pub fn blocks_playback(self) -> bool {
        self != Self::Off
    }
    pub fn toggle_label(self) -> &'static str {
        if self == Self::On {
            "Turn off Quiet mode"
        } else {
            "Turn on Quiet mode"
        }
    }
    pub fn status(self) -> &'static str {
        match self {
            Self::Off => "Quiet mode is off.",
            Self::On => "Quiet mode is on.",
            Self::Unavailable => "Quiet mode status is unavailable.",
        }
    }
}
type RestoredDraft = (
    DisplayTarget,
    RenderPreferences,
    AudioMode,
    AudioRecipe,
    OutputOverrides,
    PathBuf,
);
#[derive(Default)]
pub struct Report {
    pub id: u64,
    pub text: String,
    pub screensaver: bool,
    pub restored: Option<RestoredDraft>,
    pub restored_brightness: Option<u8>,
    pub confirmed_apply: Option<u64>,
    pub waiting_apply: Option<u64>,
    pub retry: bool,
    pub playback: Playback,
    pub quiet: Quiet,
}
#[derive(Clone)]
struct Candidate {
    profile: ConfirmedProfile,
    expected: Option<i64>,
    restore: bool,
    initialize_draft: bool,
    apply_id: Option<u64>,
}
pub struct Controller {
    bin: PathBuf,
    runtime: PathBuf,
    dir: PathBuf,
    stop: Arc<AtomicBool>,
    renderer: Option<Renderer>,
    revision: Option<i64>,
    restored: Option<RestoredDraft>,
    restored_brightness: Option<u8>,
    confirmed_apply: Option<u64>,
    waiting: Option<Candidate>,
    recovery: bool,
    retry: bool,
    paused: bool,
    defer_restore: bool,
    quiet: Quiet,
}
pub fn name(path: &Path) -> &str {
    path.file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("shader")
}
pub(crate) fn private_dir(dir: &Path) -> io::Result<()> {
    prepare_private_dir(dir, true)
}

pub(crate) fn prepare_private_dir(dir: &Path, create: bool) -> io::Result<()> {
    if !dir.is_absolute() {
        return Err(io::Error::other("profile directory must be absolute"));
    }
    if create && !dir.exists() {
        let parent = dir
            .parent()
            .ok_or_else(|| io::Error::other("missing profile parent"))?;
        fs::DirBuilder::new()
            .mode(0o700)
            .recursive(true)
            .create(parent)?;
        match fs::DirBuilder::new().mode(0o700).create(dir) {
            Ok(()) => File::open(parent)?.sync_all()?,
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => (),
            Err(e) => return Err(e),
        }
    }
    validate_profile_directory(&dir.symlink_metadata()?)
}

pub(crate) fn validate_profile_directory(m: &fs::Metadata) -> io::Result<()> {
    // SAFETY: geteuid has no preconditions.
    if !m.is_dir() || m.uid() != unsafe { libc::geteuid() } || m.mode() & 0o077 != 0 {
        return Err(io::Error::other(
            "profile directory must be a private user-owned directory",
        ));
    }
    Ok(())
}

use crate::screensaver::SNAPSHOT as SCREENSAVER_FILENAME;

fn save_screensaver(dir: &Path, source: &Path) -> Result<String, String> {
    let path = dir.join(SCREENSAVER_FILENAME);
    let prepare_and_publish = || -> io::Result<(File, bool)> {
        let shader = wire::read_library_source(source).map_err(|e| {
            io::Error::other(format!(
                "Cannot read Library file {}: {e}",
                source.display()
            ))
        })?;
        private_dir(dir)?;
        let directory = File::open(dir)?;
        match path.symlink_metadata() {
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(e) => return Err(e),
            Ok(metadata) if !metadata.is_file() => {
                return Err(io::Error::other("destination is not a regular file"));
            }
            Ok(_) => (),
        }
        let mut staging = tempfile::NamedTempFile::with_prefix_in(".screensaver-", dir)?;
        staging.write_all(shader.as_bytes())?;
        let has_source_key = crate::screensaver::stamp(staging.as_file(), source)?;
        staging.as_file().sync_all()?;
        staging.persist(&path)?;
        Ok((directory, has_source_key))
    };
    let (directory, has_source_key) = prepare_and_publish().map_err(|e| {
        format!(
            "Could not save screensaver to {}: {e}. No replacement made.",
            path.display()
        )
    })?;
    directory.sync_all().map_err(|e| {
        format!("Screensaver replaced at {}, but syncing its directory failed: {e}. The save might not survive a restart.", path.display())
    })?;
    Ok(format!(
        "Saved {} as screensaver. Your desktop idle manager controls when it runs and manages display power.{}",
        name(source),
        if has_source_key {
            ""
        } else {
            " This profile cannot link the Library recommendations; the screensaver will use its display defaults."
        },
    ))
}

impl Controller {
    pub fn new(bin: PathBuf, runtime: PathBuf, dir: PathBuf, stop: Arc<AtomicBool>) -> Self {
        let quiet = match crate::quiet::enabled(&dir) {
            Ok(true) => Quiet::On,
            Ok(false) => Quiet::Off,
            Err(e) => {
                eprintln!("Papertoy: Cannot read Quiet mode in {}: {e}", dir.display());
                Quiet::Unavailable
            }
        };
        Self {
            bin,
            runtime,
            dir,
            stop,
            renderer: None,
            revision: None,
            restored: None,
            restored_brightness: None,
            confirmed_apply: None,
            waiting: None,
            recovery: false,
            retry: false,
            paused: false,
            defer_restore: false,
            quiet,
        }
    }
    pub fn quiet(&self) -> Quiet {
        self.quiet
    }
    fn load(&mut self) -> Result<Option<SavedProfile>, String> {
        let saved = match prepare_private_dir(&self.dir, !self.defer_restore) {
            Ok(()) => store::load(&self.dir).map_err(|e| e.to_string()),
            Err(e) if self.defer_restore && e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.to_string()),
        };
        saved
            .inspect(|s| {
                self.revision = s.as_ref().map(|s| s.revision);
                self.recovery = false;
            })
            .map_err(|e| {
                self.recovery = true;
                self.retry = true;
                format!(
                    "Recovery needed at {}: {e}. Inspect the file, then Retry.",
                    self.dir.join(store::PROFILE_FILENAME).display()
                )
            })
    }
    fn set_draft(&mut self, profile: &ConfirmedProfile) {
        self.restored = Some((
            profile.selected_output.clone(),
            profile.render,
            profile.audio,
            profile.recipe,
            profile.overrides.clone(),
            PathBuf::from(&profile.shader_path),
        ));
    }
    fn load_draft(&mut self) -> Result<String, String> {
        let saved = self.load()?;
        self.retry = false;
        if let Some(saved) = &saved {
            self.set_draft(&saved.profile);
            self.restored_brightness = Some(saved.profile.brightness);
        }
        if self.quiet.blocks_playback() {
            Ok(self.quiet.status().into())
        } else if saved.is_some() {
            Ok("Idle. Use Apply wallpaper to start the saved wallpaper.".into())
        } else {
            Ok("Idle. Choose a shader and apply it.".into())
        }
    }
    fn enter_quiet(&mut self) {
        self.quiet = Quiet::On;
        if self.renderer.take().is_some() {
            self.paused = true;
        }
        self.waiting = None;
        self.retry = false;
        self.defer_restore = true;
    }
    fn set_quiet(&mut self, enabled: bool) -> Result<String, String> {
        if let Err(e) = crate::quiet::set_enabled(&self.dir, enabled) {
            // A directory sync can fail after publication. Honor a visible
            // inhibit, but don't claim that the requested change was saved.
            if enabled && crate::quiet::enabled(&self.dir).is_ok_and(|on| on) {
                self.enter_quiet();
            }
            return Err(format!("Could not save Quiet mode: {e}."));
        }
        if enabled {
            self.enter_quiet();
            Ok("Quiet mode is on. Wallpaper and automatic previews are stopped.".into())
        } else {
            self.quiet = Quiet::Off;
            self.retry = self.recovery;
            Ok("Quiet mode is off. Wallpaper and previews will not restart automatically.".into())
        }
    }
    fn restore(
        &mut self,
        id: u64,
        required: bool,
        initialize_draft: bool,
    ) -> Result<String, String> {
        let saved = self.load()?;
        self.renderer.take();
        self.waiting = None;
        self.retry = false;
        let Some(saved) = saved else {
            if required {
                return Err(
                    "No saved wallpaper. Choose a shader and Apply wallpaper first.".into(),
                );
            }
            return Ok("Idle. Choose a shader and apply it.".into());
        };
        // Preserve the saved connector/overrides in the editor even when a
        // disconnected output cannot start. Brightness is reported on READY.
        if initialize_draft {
            self.set_draft(&saved.profile);
        }
        self.submit(
            id,
            Candidate {
                profile: saved.profile,
                expected: Some(saved.revision),
                restore: true,
                initialize_draft,
                apply_id: None,
            },
        )
    }
    fn work(&mut self, Job(id, action): Job) -> Result<String, String> {
        if self.quiet.blocks_playback() {
            match action {
                Action::Restore | Action::LoginRestore => {
                    self.defer_restore = true;
                    return self.load_draft();
                }
                Action::Apply(..) | Action::Resume | Action::Retry => {
                    return Err(match self.quiet {
                        Quiet::Unavailable => {
                            "Cannot check Quiet mode. Check the profile directory before starting wallpaper."
                        }
                        _ => "Turn off Quiet mode before starting wallpaper.",
                    }
                    .into());
                }
                _ => (),
            }
        }
        match action {
            Action::Restore => self.restore(id, false, true),
            Action::LoginRestore => self.restore(id, true, true),
            Action::LoadDraft => {
                self.defer_restore = true;
                self.load_draft()
            }
            Action::Pause => {
                if self.renderer.take().is_none() {
                    return Err("No running wallpaper to pause.".into());
                }
                self.paused = true;
                self.waiting = None;
                self.retry = false;
                Ok("Paused. Resume uses the saved wallpaper; your draft is unchanged.".into())
            }
            Action::SetQuiet(enabled) => self.set_quiet(enabled),
            Action::Resume => {
                self.paused = false;
                self.defer_restore = false;
                self.restore(id, true, false)
            }
            Action::Retry => {
                if let Some(c) = self.waiting.take() {
                    self.submit(id, c)
                } else if self.defer_restore {
                    self.load_draft()
                } else {
                    self.restore(id, false, true)
                }
            }
            Action::UseAsScreensaver(path) => save_screensaver(&self.dir, &path),
            Action::Apply(shader, output, render, audio, recipe, overrides, brightness) => {
                self.paused = false;
                if self.recovery {
                    return Err("Profile needs recovery. Inspect the file, then Retry.".into());
                }
                if matches!(&output, DisplayTarget::Named(name) if !wire::valid_output(name)) {
                    return Err("Expected one literal output name.".into());
                }
                recipe.validate(audio)?;
                store::validate_brightness(brightness)?;
                render.validate()?;
                store::validate_overrides(&overrides)?;
                let (shader_path, shader_source) = match shader {
                    ShaderSource::Library(path) => {
                        let source = wire::read_source(&path).map_err(|e| {
                            format!(
                                "Cannot read {}: {e}. Check the file and apply again.",
                                path.display()
                            )
                        })?;
                        (
                            path.to_str().ok_or("Shader path must be UTF-8")?.into(),
                            source,
                        )
                    }
                    ShaderSource::Confirmed => {
                        let saved = store::load(&self.dir).map_err(|e| {
                            self.retry = true;
                            format!("Cannot load the confirmed shader: {e}. Retry to reload the profile.")
                        })?;
                        let Some(saved) = saved.filter(|p| Some(p.revision) == self.revision)
                        else {
                            self.retry = true;
                            return Err("The saved wallpaper changed. Retry to reload it before applying settings.".into());
                        };
                        (saved.profile.shader_path, saved.profile.shader_source)
                    }
                };
                let profile = ConfirmedProfile {
                    shader_path,
                    shader_source,
                    selected_output: output,
                    brightness,
                    audio,
                    recipe,
                    render,
                    overrides,
                };
                // Applying must prepare a missing directory after a draft-only
                // bootstrap. Retry must still only reload the draft until Apply.
                if self.defer_restore {
                    private_dir(&self.dir).map_err(|e| format!("Cannot prepare profile: {e}"))?;
                    self.defer_restore = false;
                }
                self.waiting = None;
                self.submit(
                    id,
                    Candidate {
                        profile,
                        expected: self.revision,
                        restore: false,
                        initialize_draft: false,
                        apply_id: Some(id),
                    },
                )
            }
        }
    }
    fn lost(&mut self, why: impl std::fmt::Display) -> String {
        self.renderer.take();
        self.retry = true;
        format!("Renderer stopped: {why}.")
    }
    fn waiting_message(output: &DisplayTarget) -> String {
        match output {
            DisplayTarget::Named(name) => {
                format!("Waiting for display: {name}. Reconnect it, then Retry.")
            }
            DisplayTarget::All => "Waiting for display. Connect a display, then Retry.".into(),
        }
    }
    fn output_lost(&mut self) -> String {
        let r = self.renderer.take().expect("owned renderer reported loss");
        // Never replay an interrupted trial. Retry reads whichever revision
        // actually made it to disk, even if loss interrupted FINALIZE.
        self.waiting = None;
        self.retry = true;
        Self::waiting_message(&r.output)
    }
    fn control(&mut self, op: u8, id: u64, bytes: &[u8]) -> Result<u8, String> {
        let status = self
            .renderer
            .as_mut()
            .unwrap()
            .request(op, id, bytes)
            .map_err(|e| self.lost(e))?;
        if status == wire::OUTPUT_LOST {
            return Err(self.output_lost());
        }
        Ok(status)
    }
    fn decide(&mut self, op: u8, id: u64, want: u8) -> Result<(), String> {
        if self.control(op, id, &[])? != want {
            return Err(self.lost("unexpected transaction decision reply"));
        }
        Ok(())
    }
    fn submit(&mut self, id: u64, c: Candidate) -> Result<String, String> {
        // A gain change used to be shader-only: even an invalid shader left the
        // confirmed wallpaper running. Keep that guarantee across replacement
        // by relaunching the saved snapshot, never the failed draft or origin.
        let changed_gain = self
            .renderer
            .as_ref()
            .is_some_and(|r| r.brightness != c.profile.brightness);
        match self.submit_once(id, c) {
            Err(why)
                if changed_gain
                    && self.renderer.is_none()
                    && !self.recovery
                    && !self.stop.load(Ordering::Acquire) =>
            {
                let result = self.restore(id, true, false).unwrap_or_else(|e| e);
                Err(format!("Wallpaper change failed. {why} {result}"))
            }
            result => result,
        }
    }
    fn submit_once(&mut self, id: u64, c: Candidate) -> Result<String, String> {
        let title = name(Path::new(&c.profile.shader_path));
        // Display and audio preferences are startup-only. Stop and reap our
        // previous child before launching its replacement, not two surfaces.
        let restart = self.renderer.as_ref().is_some_and(|r| {
            r.output != c.profile.selected_output
                || r.brightness != c.profile.brightness
                || r.render != c.profile.render
                || (c.profile.selected_output == DisplayTarget::All
                    && r.overrides != c.profile.overrides)
                || r.audio != c.profile.audio
                || r.recipe != c.profile.recipe
        });
        if restart {
            self.renderer.take();
        }
        let trial = self.renderer.is_some();
        if trial {
            match self.control(1, id, c.profile.shader_source.as_bytes())? {
                wire::SWAPPED => (),
                op @ (0x90 | 0x91 | 0x94) => {
                    let kind = match op {
                        0x90 => "compile",
                        0x91 => "link",
                        _ => "source",
                    };
                    return Err(format!(
                        "Shader {kind} error in {title}. Fix the shader and apply again. {}",
                        self.renderer.as_ref().unwrap().detail()
                    ));
                }
                _ => return Err(self.lost("unexpected APPLY reply")),
            }
        } else {
            let (r, op) = Renderer::start(&self.bin, &self.runtime, &c.profile, self.stop.clone())
                .map_err(|e| self.lost(e))?;
            if matches!(op, wire::WAITING | wire::OUTPUT_LOST) {
                let msg = Self::waiting_message(&c.profile.selected_output);
                self.waiting = (op == wire::WAITING).then_some(c);
                self.retry = true;
                return Ok(msg);
            }
            if op != wire::READY {
                return Err(self.lost("unexpected startup reply"));
            }
            self.renderer = Some(r);
        }
        self.retry = false;
        let gain = if c.profile.brightness == store::FULL_BRIGHTNESS {
            String::new()
        } else {
            format!(" Brightness: {}%.", c.profile.brightness)
        };
        if c.restore {
            if c.initialize_draft {
                self.restored_brightness = Some(c.profile.brightness);
            }
            return Ok(format!(
                "Restored {title} on {} from the saved source.{gain}",
                c.profile.selected_output.label()
            ));
        }
        if self.stop.load(Ordering::Acquire) {
            return Err(self.lost("quitting"));
        }
        match store::save_confirmed(&self.dir, c.expected, &c.profile) {
            Ok(revision) => {
                self.revision = Some(revision);
                if trial {
                    self.decide(2, id, wire::FINALIZED)?;
                }
                self.confirmed_apply = c.apply_id;
                Ok(format!(
                    "Confirmed {title} on {} (revision {revision}).{gain}",
                    c.profile.selected_output.label()
                ))
            }
            Err(StoreError::DurabilityUncertain(e)) => {
                // Rename already happened. Do not send ROLLBACK or attempt a second save.
                self.renderer.take();
                self.waiting = None;
                let visible = self.load().map(|s| {
                    s.map_or("absent".into(), |s| {
                        format!(
                            "revision {} ({})",
                            s.revision,
                            name(Path::new(&s.profile.shader_path))
                        )
                    })
                });
                self.retry = true;
                self.recovery = true;
                Err(format!(
                    "Save durability uncertain: {e}. Visible profile: {}. Inspect the file, then Retry to restore it.",
                    visible.unwrap_or_else(|e| e)
                ))
            }
            Err(e) => {
                if trial {
                    self.decide(3, id, wire::ROLLED_BACK)?;
                } else {
                    self.renderer.take();
                }
                let winner = if matches!(e, StoreError::Conflict { .. }) {
                    let current = self.load()?;
                    current.map_or(" Saved file is absent.".into(), |s| {
                        format!(
                            " Saved: {} (revision {}).",
                            name(Path::new(&s.profile.shader_path)),
                            s.revision
                        )
                    })
                } else {
                    String::new()
                };
                self.recovery = matches!(
                    e,
                    StoreError::Corrupt(_) | StoreError::UnsupportedVersion(_)
                );
                self.retry = self.recovery || (!trial && self.revision.is_some());
                Err(format!(
                    "Could not save: {e}.{winner} {}",
                    if trial {
                        "Previous wallpaper restored."
                    } else {
                        "Renderer stopped. No replacement is running."
                    }
                ))
            }
        }
    }
    pub fn run(mut self, inbox: Receiver<Job>, mut emit: impl FnMut(Report)) {
        let mut id = 0;
        while !self.stop.load(Ordering::Acquire) {
            let text = match inbox.recv_timeout(Duration::from_millis(150)) {
                Ok(job) if matches!(job.1, Action::UseAsScreensaver(_)) => {
                    // A save has its own status and must not retag unsolicited
                    // renderer events as replies to the screensaver action.
                    let text = self.work(job).unwrap_or_else(|e| e);
                    emit(Report {
                        text,
                        screensaver: true,
                        ..Default::default()
                    });
                    continue;
                }
                Ok(job) => {
                    id = job.0;
                    self.work(job).unwrap_or_else(|e| e)
                }
                Err(RecvTimeoutError::Timeout) => {
                    match self.renderer.as_mut().map(Renderer::poll_output_lost) {
                        Some(Ok(true)) => self.output_lost(),
                        Some(Err(e)) => self.lost(e),
                        _ => continue,
                    }
                }
                Err(RecvTimeoutError::Disconnected) => break,
            };
            let text = if self.retry && text.starts_with("Renderer stopped:") {
                format!("{text} Retry to reload the saved profile.")
            } else {
                text
            };
            emit(Report {
                id,
                text,
                screensaver: false,
                restored: self.restored.take(),
                restored_brightness: self.restored_brightness.take(),
                confirmed_apply: self.confirmed_apply.take(),
                waiting_apply: self.waiting.as_ref().and_then(|c| c.apply_id),
                retry: self.retry,
                playback: if self.renderer.is_some() {
                    Playback::Running
                } else if self.paused {
                    Playback::Paused
                } else {
                    Playback::Idle
                },
                quiet: self.quiet,
            });
        }
    }
}
