//! Local render intent. No source bytes, renderer state, or launcher revisions.
use papertoy_profile_store::{MAX_DOCUMENT_BYTES, MAX_IDENTIFIER_BYTES, RenderPreferences};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs::{File, OpenOptions},
    io::{self, Read, Write},
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::{Path, PathBuf},
};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Policy {
    #[default]
    UseShader,
    Override,
}

impl Policy {
    /// Resolve each field independently. The caller can layer its own explicit
    /// output settings above this result, if that mode has output overrides.
    pub fn resolve(
        self,
        defaults: RenderPreferences,
        shader: RenderPreferences,
    ) -> RenderPreferences {
        match self {
            Self::UseShader => layer(defaults, shader),
            Self::Override => defaults,
        }
    }
}

/// Put explicit fields on top of a lower-precedence set without touching
/// fields the higher layer leaves unset.
pub fn layer(base: RenderPreferences, explicit: RenderPreferences) -> RenderPreferences {
    RenderPreferences {
        resolution: explicit.resolution.or(base.resolution),
        fps_cap: explicit.fps_cap.or(base.fps_cap),
    }
}

/// Use None for an inherited field. Some("") is invalid (an enabled but
/// unfinished field). Callers with optional text boxes can treat blank as None.
pub fn parse(size: Option<&str>, rate: Option<&str>) -> Result<RenderPreferences, &'static str> {
    let number = |s: &str| {
        (!s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
            .then(|| s.parse::<u32>().ok())
            .flatten()
    };
    let resolution = if let Some(size) = size {
        let err = "Enter a render size as width x height, for example 1280x720.";
        let (w, h) = size.split_once('x').ok_or(err)?;
        Some([number(w.trim()).ok_or(err)?, number(h.trim()).ok_or(err)?])
    } else {
        None
    };
    let fps_cap = if let Some(rate) = rate {
        Some(number(rate.trim()).ok_or("Enter a whole FPS cap from 1 to 360.")?)
    } else {
        None
    };
    let prefs = RenderPreferences {
        resolution,
        fps_cap,
    };
    prefs.validate()?;
    Ok(prefs)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Mode {
    pub policy: Policy,
    pub defaults: RenderPreferences,
}

pub type Wallpaper = Mode;

impl Mode {
    pub const SCREENSAVER_DEFAULT: Self = Self {
        policy: Policy::UseShader,
        defaults: RenderPreferences {
            resolution: None,
            fps_cap: Some(30),
        },
    };
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct LockStill {
    resolution: [u32; 2],
}

impl LockStill {
    fn validate(self) -> io::Result<()> {
        let [width, height] = self.resolution;
        crate::lock_still::Size { width, height }.validate()
    }
}

const VERSION: u32 = 1;
const FILENAME: &str = "render-preferences.toml";

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Document {
    version: u32,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    shaders: BTreeMap<String, RenderPreferences>,
    // Absent means the UI can still seed its defaults from a legacy launcher.
    wallpaper: Option<Wallpaper>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    screensaver: Option<Mode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    lock_still: Option<LockStill>,
}

impl Default for Document {
    fn default() -> Self {
        Self {
            version: VERSION,
            shaders: BTreeMap::new(),
            wallpaper: None,
            screensaver: None,
            lock_still: None,
        }
    }
}

#[derive(Default)]
pub struct Store {
    dir: PathBuf,
    prefs: Document,
    error: Option<String>,
}

pub fn source_key(path: &Path) -> Option<&str> {
    path.to_str()
        .filter(|s| path.is_absolute() && s.len() <= MAX_IDENTIFIER_BYTES && !s.contains('\0'))
}

fn read(path: &Path) -> io::Result<Document> {
    // Never follow a link or block on a FIFO, even if the entry changed after
    // opening the profile directory.
    let file = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
    {
        Ok(file) => file,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Document::default()),
        Err(e) => return Err(e),
    };
    if !file.metadata()?.is_file() {
        return Err(io::Error::other("not a regular file"));
    }
    let mut text = String::new();
    file.take(MAX_DOCUMENT_BYTES as u64 + 1)
        .read_to_string(&mut text)?;
    if text.len() > MAX_DOCUMENT_BYTES {
        return Err(io::Error::other("file exceeds 8 MiB"));
    }
    let doc: Document = toml::from_str(&text).map_err(io::Error::other)?;
    if doc.version != VERSION {
        return Err(io::Error::other(format!(
            "unsupported version {}",
            doc.version
        )));
    }
    for (key, prefs) in &doc.shaders {
        if source_key(Path::new(key)).is_none() || *prefs == RenderPreferences::default() {
            return Err(io::Error::other(
                "invalid source path or empty recommendation",
            ));
        }
        prefs.validate().map_err(io::Error::other)?;
    }
    if let Some(wallpaper) = doc.wallpaper {
        wallpaper.defaults.validate().map_err(io::Error::other)?;
    }
    if let Some(screensaver) = doc.screensaver {
        screensaver.defaults.validate().map_err(io::Error::other)?;
    }
    if let Some(still) = doc.lock_still {
        still.validate()?;
    }
    Ok(doc)
}

/// Resolve preferences from the same validated, open profile directory as the
/// shader. The idle launcher must not follow a replacement profile path.
pub fn screensaver_from_dir(dir: &File, key: Option<&Path>) -> io::Result<RenderPreferences> {
    let doc = read(&PathBuf::from(format!("/proc/self/fd/{}", dir.as_raw_fd())).join(FILENAME))?;
    let mode = doc.screensaver.unwrap_or(Mode::SCREENSAVER_DEFAULT);
    let recommendation = key
        .and_then(source_key)
        .and_then(|key| doc.shaders.get(key))
        .copied()
        .unwrap_or_default();
    Ok(mode.policy.resolve(mode.defaults, recommendation))
}

impl Store {
    pub fn load(dir: &Path) -> Self {
        let path = dir.join(FILENAME);
        let result = match crate::controller::prepare_private_dir(dir, false) {
            Ok(()) => read(&path),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Document::default()),
            Err(e) => Err(e),
        };
        let (prefs, error) = match result {
            Ok(prefs) => (prefs, None),
            Err(e) => (
                Document::default(),
                Some(format!(
                    "Cannot load {}: {e}. Fix the render preferences file and restart PaperToy.",
                    path.display()
                )),
            ),
        };
        Self {
            dir: dir.into(),
            prefs,
            error,
        }
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    pub fn recommendation(&self, path: &Path) -> RenderPreferences {
        source_key(path)
            .and_then(|key| self.prefs.shaders.get(key))
            .copied()
            .unwrap_or_default()
    }

    pub fn wallpaper(&self) -> Option<Wallpaper> {
        self.prefs.wallpaper
    }

    pub fn screensaver(&self) -> Mode {
        self.prefs.screensaver.unwrap_or(Mode::SCREENSAVER_DEFAULT)
    }

    pub fn lock_still(&self) -> [u32; 2] {
        self.prefs
            .lock_still
            .map_or(crate::lock_still::DEFAULT_SIZE, |prefs| prefs.resolution)
    }

    pub fn save_recommendation(
        &mut self,
        path: &Path,
        prefs: RenderPreferences,
    ) -> Result<(), String> {
        let key =
            source_key(path).ok_or("This source path cannot be saved in render preferences.")?;
        prefs.validate()?;
        self.save(|doc| {
            if prefs == RenderPreferences::default() {
                doc.shaders.remove(key);
            } else {
                doc.shaders.insert(key.into(), prefs);
            }
        })
    }

    pub fn save_wallpaper(&mut self, wallpaper: Wallpaper) -> Result<(), String> {
        wallpaper.defaults.validate()?;
        self.save(|doc| doc.wallpaper = Some(wallpaper))
    }

    pub fn save_screensaver(&mut self, mode: Mode) -> Result<(), String> {
        mode.defaults.validate()?;
        self.save(|doc| doc.screensaver = Some(mode))
    }

    pub fn save_lock_still(&mut self, resolution: [u32; 2]) -> Result<(), String> {
        let prefs = LockStill { resolution };
        prefs.validate().map_err(|err| err.to_string())?;
        self.save(|doc| doc.lock_still = Some(prefs))
    }

    fn save(&mut self, edit: impl FnOnce(&mut Document)) -> Result<(), String> {
        if let Some(err) = &self.error {
            return Err(err.clone());
        }
        let mut next = self.prefs.clone();
        edit(&mut next);
        let path = self.dir.join(FILENAME);
        let mut replaced = false;
        let result = (|| -> io::Result<()> {
            crate::controller::private_dir(&self.dir)?;
            let directory = File::open(&self.dir)?;
            // Use the same write lock as the launcher. Never overwrite another
            // controller's changes or a now-unsupported document.
            directory.try_lock().map_err(io::Error::from)?;
            let result = (|| {
                if read(&path)? != self.prefs {
                    return Err(io::Error::other(
                        "preferences changed outside this window; restart PaperToy to reload them",
                    ));
                }
                if next == self.prefs {
                    return Ok(());
                }
                let text = toml::to_string(&next).map_err(io::Error::other)?;
                if text.len() > MAX_DOCUMENT_BYTES {
                    return Err(io::Error::other("document exceeds 8 MiB"));
                }
                let mut staging =
                    tempfile::NamedTempFile::with_prefix_in(".render-preferences-", &self.dir)?;
                staging.write_all(text.as_bytes())?;
                staging.as_file().sync_all()?;
                staging.persist(&path)?;
                replaced = true;
                directory.sync_all()
            })();
            // A renderer fork can briefly inherit the descriptor, so closing
            // this copy alone does not necessarily release the lock.
            let _ = directory.unlock();
            result
        })();
        match result {
            Ok(()) => {
                self.prefs = next;
                Ok(())
            }
            Err(e) if replaced => {
                let message = format!(
                    "Replaced {}, but could not sync its directory: {e}. Restart PaperToy to reload the visible file.",
                    path.display()
                );
                self.error = Some(message.clone());
                Err(message)
            }
            Err(e) => Err(format!(
                "Cannot save {}: {e}. No replacement made.",
                path.display()
            )),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn layers_only_override_explicit_fields() {
        let defaults = RenderPreferences {
            resolution: Some([640, 480]),
            fps_cap: Some(30),
        };
        let size = RenderPreferences {
            resolution: Some([320, 240]),
            fps_cap: None,
        };
        let rate = RenderPreferences {
            resolution: None,
            fps_cap: Some(60),
        };
        assert_eq!(
            Policy::default().resolve(defaults, size),
            layer(
                size,
                RenderPreferences {
                    fps_cap: defaults.fps_cap,
                    ..Default::default()
                }
            )
        );
        assert_eq!(
            Policy::UseShader.resolve(defaults, rate),
            RenderPreferences {
                resolution: defaults.resolution,
                fps_cap: rate.fps_cap
            }
        );
        assert_eq!(Policy::Override.resolve(defaults, size), defaults);
        assert_eq!(
            layer(Policy::UseShader.resolve(defaults, rate), size),
            RenderPreferences {
                resolution: size.resolution,
                fps_cap: rate.fps_cap
            }
        );
    }

    #[test]
    fn mode_defaults_survive_restart_independently() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("private");
        let mut store = Store::load(&dir);
        assert_eq!(store.screensaver(), Mode::SCREENSAVER_DEFAULT);
        assert_eq!(store.lock_still(), [1920, 1080]);
        let wallpaper = Mode {
            policy: Policy::UseShader,
            defaults: RenderPreferences {
                resolution: Some([640, 480]),
                fps_cap: Some(20),
            },
        };
        let screensaver = Mode {
            policy: Policy::Override,
            defaults: RenderPreferences {
                resolution: Some([321, 181]),
                fps_cap: Some(12),
            },
        };
        store.save_wallpaper(wallpaper).unwrap();
        store.save_screensaver(screensaver).unwrap();
        store.save_lock_still([1280, 720]).unwrap();
        assert!(store.save_lock_still([8192, 8192]).is_err());
        let loaded = Store::load(&dir);
        assert_eq!(loaded.wallpaper(), Some(wallpaper));
        assert_eq!(loaded.screensaver(), screensaver);
        assert_eq!(loaded.lock_still(), [1280, 720]);
        assert!(!dir.join(papertoy_profile_store::PROFILE_FILENAME).exists());
    }

    #[test]
    fn stores_distinct_paths_and_modes_without_touching_sources_or_launcher() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("private");
        let a = tmp.path().join("watched/Same.glsl");
        let b = tmp.path().join("shared/Same.glsl");
        for path in [&a, &b] {
            fs::create_dir(path.parent().unwrap()).unwrap();
            fs::write(path, "original shader").unwrap();
        }
        let size = RenderPreferences {
            resolution: Some([320, 240]),
            fps_cap: None,
        };
        let rate = RenderPreferences {
            resolution: None,
            fps_cap: Some(60),
        };
        let mut store = Store::load(&dir);
        assert!(!dir.exists());
        assert_eq!(store.wallpaper(), None);
        store.save_recommendation(&a, size).unwrap();
        store.save_recommendation(&b, rate).unwrap();
        let wallpaper = Wallpaper {
            policy: Policy::Override,
            defaults: RenderPreferences::default(),
        };
        store.save_wallpaper(wallpaper).unwrap();
        let mut restarted = Store::load(&dir);
        assert_eq!(restarted.wallpaper(), Some(wallpaper));
        assert_eq!(restarted.recommendation(&a), size);
        assert_eq!(restarted.recommendation(&b), rate);
        // No filename, canonical path, or even lexical normalization is used.
        assert_eq!(
            restarted.recommendation(&tmp.path().join("watched//Same.glsl")),
            RenderPreferences::default()
        );
        restarted
            .save_recommendation(&a, RenderPreferences::default())
            .unwrap();
        let cleared = Store::load(&dir);
        assert_eq!(cleared.recommendation(&a), RenderPreferences::default());
        assert_eq!(cleared.recommendation(&b), rate);
        assert_eq!(cleared.wallpaper(), Some(wallpaper));
        assert!(!dir.join(papertoy_profile_store::PROFILE_FILENAME).exists());
        for path in [&a, &b] {
            assert_eq!(fs::read_to_string(path).unwrap(), "original shader");
        }
    }

    #[test]
    fn corrupt_stale_or_unsafe_documents_are_not_replaced() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("private");
        crate::controller::private_dir(&dir).unwrap();
        let path = dir.join(FILENAME);
        let shader = Path::new("/library/A.glsl");
        let prefs = RenderPreferences {
            resolution: None,
            fps_cap: Some(60),
        };
        let mut stale = Store::load(&dir);
        let mut writer = Store::load(&dir);
        writer.save_recommendation(shader, prefs).unwrap();
        let valid = fs::read(&path).unwrap();
        assert!(
            stale
                .save_recommendation(shader, Default::default())
                .unwrap_err()
                .contains("changed outside")
        );
        assert_eq!(fs::read(&path).unwrap(), valid);
        for raw in [
            "not TOML",
            "version = 2\n",
            "version = 1\n[shaders.\"/library/A.glsl\"]\nfps_cap = 361\n",
            "version = 1\n[shaders.'relative.glsl']\nfps_cap = 30\n",
        ] {
            fs::write(&path, raw).unwrap();
            let mut invalid = Store::load(&dir);
            assert!(invalid.error().is_some());
            assert!(invalid.save_recommendation(shader, prefs).is_err());
            assert_eq!(fs::read_to_string(&path).unwrap(), raw);
        }
        fs::remove_file(&path).unwrap();
        std::os::unix::fs::symlink(dir.join("absent"), &path).unwrap();
        assert!(
            Store::load(&dir)
                .save_recommendation(shader, prefs)
                .is_err()
        );
        assert!(path.symlink_metadata().unwrap().file_type().is_symlink());
    }

    #[test]
    fn busy_profile_directory_allows_an_explicit_retry_without_losing_the_old_value() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("private");
        crate::controller::private_dir(&dir).unwrap();
        let mut store = Store::load(&dir);
        let shader = Path::new("/library/A.glsl");
        let original = RenderPreferences {
            resolution: None,
            fps_cap: Some(60),
        };
        let updated = RenderPreferences {
            resolution: None,
            fps_cap: Some(30),
        };
        store.save_recommendation(shader, original).unwrap();
        let path = dir.join(FILENAME);
        let bytes = fs::read(&path).unwrap();
        let held = File::open(&dir).unwrap();
        held.try_lock().unwrap();
        assert!(store.save_recommendation(shader, updated).is_err());
        assert_eq!(store.recommendation(shader), original);
        assert_eq!(fs::read(&path).unwrap(), bytes);
        held.unlock().unwrap();
        store.save_recommendation(shader, updated).unwrap();
        assert_eq!(Store::load(&dir).recommendation(shader), updated);
    }
}
