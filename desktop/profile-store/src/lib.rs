//! Last-confirmed launcher state. See the README for the Linux filesystem contract.

use serde::{Deserialize, Serialize};
use std::fs::{self, File, TryLockError};
use std::io::{self, Read, Write};
use std::path::Path;
use tempfile::NamedTempFile;
use thiserror::Error;

pub const PROFILE_FILENAME: &str = "launcher.toml";
const VERSION: i64 = 1;
pub const MAX_SHADER_SOURCE_BYTES: usize = 1024 * 1024;
pub const MAX_IDENTIFIER_BYTES: usize = 4096;
// Includes headroom for TOML escaping. Bound reads before allocating for unknown files.
pub const MAX_DOCUMENT_BYTES: usize = 8 * 1024 * 1024;

pub const FULL_BRIGHTNESS: u8 = 100;
fn full_brightness() -> u8 {
    FULL_BRIGHTNESS
}
fn is_full_brightness(value: &u8) -> bool {
    *value == FULL_BRIGHTNESS
}
pub fn validate_brightness(value: u8) -> Result<(), &'static str> {
    if value > FULL_BRIGHTNESS {
        Err("Enter a whole brightness percentage from 0 to 100.")
    } else {
        Ok(())
    }
}

/// None delegates that setting to the compositor. These are launcher limits,
/// not a claim about every GPU's allocation capabilities.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct RenderPreferences {
    pub resolution: Option<[u32; 2]>,
    pub fps_cap: Option<u32>,
}
/// Sparse assignments keyed by literal Wayland output name. An absent field
/// inherits the global preference, not native resolution/display rate.
pub type OutputOverrides = std::collections::BTreeMap<String, RenderPreferences>;

pub fn validate_overrides(overrides: &OutputOverrides) -> Result<(), &'static str> {
    for (name, prefs) in overrides {
        if name.trim().is_empty()
            || name.len() > MAX_IDENTIFIER_BYTES
            || name.chars().any(char::is_control)
        {
            return Err(
                "A render override requires a literal output name without control characters.",
            );
        }
        if prefs.is_default() {
            return Err("An override needs a render size or FPS cap.");
        }
        prefs.validate()?;
    }
    Ok(())
}

impl RenderPreferences {
    fn is_default(&self) -> bool {
        *self == Self::default()
    }
    pub fn validate(&self) -> Result<(), &'static str> {
        if let Some([w, h]) = self.resolution
            && (!(1..=8192).contains(&w) || !(1..=8192).contains(&h) || w * h > 33_177_600)
        {
            return Err(
                "Render size must be 1–8192 pixels per side, at most 7680×4320 pixels total.",
            );
        }
        if self.fps_cap.is_some_and(|v| !(1..=360).contains(&v)) {
            return Err("FPS cap must be a whole number from 1 to 360.");
        }
        Ok(())
    }
}

/// Launch intent, not a measurement of stream availability.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum AudioMode {
    #[default]
    Off,
    SystemPlayback,
}
impl AudioMode {
    fn is_off(&self) -> bool {
        *self == Self::Off
    }
}

/// Built-in rendering intent. Never interpret IDs as paths or shader source.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum AudioRecipe {
    #[default]
    ShaderOnly,
    SoftGlow,
}
impl AudioRecipe {
    fn is_shader_only(&self) -> bool {
        *self == Self::ShaderOnly
    }
    pub fn validate(self, mode: AudioMode) -> Result<(), &'static str> {
        if self != Self::ShaderOnly && mode == AudioMode::Off {
            return Err("Soft Glow requires System playback.");
        }
        Ok(())
    }
}

/// A string always denotes one literal connector, even if its name is "all".
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(untagged)]
pub enum DisplayTarget {
    Named(String),
    #[serde(with = "all_policy")]
    All,
}

// A policy table leaves every v1 named profile in its original shape.
mod all_policy {
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    #[derive(Deserialize, Serialize)]
    #[serde(tag = "policy", rename_all = "lowercase", deny_unknown_fields)]
    enum Policy {
        All {},
    }

    pub fn serialize<S: Serializer>(serializer: S) -> Result<S::Ok, S::Error> {
        Policy::All {}.serialize(serializer)
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<(), D::Error> {
        Policy::deserialize(deserializer).map(|Policy::All {}| ())
    }
}

impl DisplayTarget {
    pub fn label(&self) -> &str {
        match self {
            Self::Named(name) => name,
            Self::All => "All Displays",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ConfirmedProfile {
    pub shader_path: String,
    /// Exact UTF-8 submitted to the renderer; `shader_path` is provenance only.
    pub shader_source: String,
    pub selected_output: DisplayTarget,
    #[serde(
        default = "full_brightness",
        skip_serializing_if = "is_full_brightness"
    )]
    pub brightness: u8,
    #[serde(default, skip_serializing_if = "AudioMode::is_off")]
    pub audio: AudioMode,
    #[serde(default, skip_serializing_if = "AudioRecipe::is_shader_only")]
    pub recipe: AudioRecipe,
    #[serde(default, skip_serializing_if = "RenderPreferences::is_default")]
    pub render: RenderPreferences,
    #[serde(default, skip_serializing_if = "OutputOverrides::is_empty")]
    pub overrides: OutputOverrides,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SavedProfile {
    pub revision: i64,
    pub profile: ConfirmedProfile,
}

impl ConfirmedProfile {
    fn validate(&self) -> Result<(), &'static str> {
        if self.shader_path.len() > MAX_IDENTIFIER_BYTES
            || matches!(&self.selected_output, DisplayTarget::Named(name) if name.len() > MAX_IDENTIFIER_BYTES)
        {
            return Err("shader_path and selected_output must each fit in 4096 UTF-8 bytes");
        }
        if self.shader_source.is_empty()
            || self.shader_source.len() > MAX_SHADER_SOURCE_BYTES
            || self.shader_source.contains('\0')
        {
            return Err("shader_source must contain 1 to 1048576 UTF-8 bytes without NUL");
        }
        if !Path::new(&self.shader_path).is_absolute() || self.shader_path.contains('\0') {
            return Err("shader_path must be an absolute path without NUL");
        }
        if matches!(&self.selected_output, DisplayTarget::Named(name) if name.trim().is_empty() || name.contains('\0'))
        {
            return Err("selected_output must name one output without NUL");
        }
        validate_brightness(self.brightness)?;
        self.recipe.validate(self.audio)?;
        self.render.validate()?;
        validate_overrides(&self.overrides)
    }
}

#[derive(Deserialize)]
struct Header {
    version: i64,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Document<T> {
    version: i64,
    revision: i64,
    last_confirmed: T,
}

#[derive(Debug, Error)]
pub enum StoreError {
    #[error("profile directory is busy; retry later")]
    Busy,
    #[error("launcher profile changed (expected {expected:?}, found {actual:?}); file preserved")]
    Conflict {
        expected: Option<i64>,
        actual: Option<i64>,
    },
    #[error("launcher profile revision exhausted; file preserved")]
    RevisionExhausted,
    #[error("existing launcher profile needs recovery: {0}")]
    Corrupt(String),
    #[error("unsupported launcher profile version {0}; file preserved")]
    UnsupportedVersion(i64),
    #[error("invalid confirmed profile: {0}")]
    InvalidCandidate(String),
    #[error("profile I/O failed; no replacement made: {0}")]
    Io(#[from] io::Error),
    /// The new document is already visible. Do not report a rollback or blindly retry.
    #[error("profile was replaced, but syncing its directory failed: {0}")]
    DurabilityUncertain(#[source] io::Error),
}

struct DirectoryLock(File);

impl DirectoryLock {
    fn acquire(
        dir: &Path,
        try_lock: fn(&File) -> Result<(), TryLockError>,
    ) -> Result<Self, StoreError> {
        let file = File::open(dir)?;
        try_lock(&file).map_err(|err| match err {
            TryLockError::WouldBlock => StoreError::Busy,
            TryLockError::Error(e) => StoreError::Io(e),
        })?;
        Ok(Self(file))
    }
}

impl Drop for DirectoryLock {
    fn drop(&mut self) {
        // Close alone can leave a forked child's copy holding the lock until exec.
        let _ = self.0.unlock();
    }
}

/// Read from an existing, stable, caller-owned directory; `None` means no document yet.
pub fn load(dir: &Path) -> Result<Option<SavedProfile>, StoreError> {
    let dir = std::path::absolute(dir)?;
    let _lock = DirectoryLock::acquire(&dir, File::try_lock_shared)?;
    read_locked(&dir.join(PROFILE_FILENAME))
}

fn read_locked(path: &Path) -> Result<Option<SavedProfile>, StoreError> {
    // A dangling symlink is not a missing document. Never follow it or replace it.
    match fs::symlink_metadata(path) {
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(err.into()),
        Ok(metadata) if !metadata.is_file() => {
            return Err(StoreError::Corrupt("not a regular file".into()));
        }
        Ok(_) => (),
    }
    let mut bytes = Vec::new();
    File::open(path)?
        .take(MAX_DOCUMENT_BYTES as u64 + 1)
        .read_to_end(&mut bytes)?;
    let corrupt = |reason: &str| StoreError::Corrupt(reason.to_owned());
    if bytes.len() > MAX_DOCUMENT_BYTES {
        return Err(corrupt("file exceeds 8 MiB"));
    }
    let text = std::str::from_utf8(&bytes).map_err(|_| corrupt("not UTF-8"))?;
    let version = toml::from_str::<Header>(text)
        .map_err(|e| corrupt(&e.to_string()))?
        .version;
    if version != VERSION {
        return Err(StoreError::UnsupportedVersion(version));
    }
    let doc: Document<ConfirmedProfile> =
        toml::from_str(text).map_err(|e| corrupt(&e.to_string()))?;
    if doc.revision <= 0 {
        return Err(corrupt("revision must be positive"));
    }
    doc.last_confirmed.validate().map_err(corrupt)?;
    Ok(Some(SavedProfile {
        revision: doc.revision,
        profile: doc.last_confirmed,
    }))
}

/// Replace `launcher.toml` only after checking its current contents under the writer lock.
/// Supply the revision observed before this confirmation (`None` for absent), not a fresh read.
/// The caller must already have confirmed the exact candidate on the selected output.
/// Returns the newly persisted revision after both syncs succeed.
pub fn save_confirmed(
    dir: &Path,
    expected_revision: Option<i64>,
    profile: &ConfirmedProfile,
) -> Result<i64, StoreError> {
    save_impl(dir, expected_revision, profile, || Ok(()), File::sync_all)
}

fn save_impl(
    dir: &Path,
    expected_revision: Option<i64>,
    profile: &ConfirmedProfile,
    before_replace: impl FnOnce() -> io::Result<()>,
    sync_directory: impl FnOnce(&File) -> io::Result<()>,
) -> Result<i64, StoreError> {
    let dir = std::path::absolute(dir)?;
    let lock = DirectoryLock::acquire(&dir, File::try_lock)?;
    let path = dir.join(PROFILE_FILENAME);
    let actual = read_locked(&path)?.map(|s| s.revision);
    if actual != expected_revision {
        return Err(StoreError::Conflict {
            expected: expected_revision,
            actual,
        });
    }
    let revision = actual
        .unwrap_or(0)
        .checked_add(1)
        .ok_or(StoreError::RevisionExhausted)?;
    profile
        .validate()
        .map_err(|e| StoreError::InvalidCandidate(e.into()))?;
    let text = toml::to_string(&Document {
        version: VERSION,
        revision,
        last_confirmed: profile,
    })
    .map_err(|e| StoreError::InvalidCandidate(e.to_string()))?;
    if text.len() > MAX_DOCUMENT_BYTES {
        return Err(StoreError::InvalidCandidate(
            "document exceeds 8 MiB".into(),
        ));
    }
    let mut staging = NamedTempFile::with_prefix_in(".launcher-", &dir)?;
    staging.write_all(text.as_bytes())?;
    staging.as_file().sync_all()?;
    before_replace()?;
    staging.persist(path).map_err(|e| e.error)?;
    sync_directory(&lock.0).map_err(StoreError::DurabilityUncertain)?;
    Ok(revision)
}

#[cfg(test)]
mod tests;
