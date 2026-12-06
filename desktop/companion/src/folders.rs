//! Library preferences are not part of the confirmed wallpaper profile.
use crate::{Settings, catalog::Command};
use rune::{
    El, FileDialogOptions, LiveRegion, ScrollSpec, Tx, col, row, text,
    tok::{space, type_},
};
use rune_kit::{Button, ButtonVariant, ControlSize, Kit, TextInput};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{self, Write},
    path::{Component, Path, PathBuf},
};

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Preferences {
    version: u32,
    roots: Vec<PathBuf>,
}

#[derive(Default)]
pub struct Folders {
    path: PathBuf,
    extra: Vec<PathBuf>,
    load_error: Option<String>,
    pub epoch: u64,
    pub open: bool,
    input: rune::TextEdit,
    notice: String,
}
fn valid(path: &Path) -> bool {
    path.is_absolute()
        && path.to_str().is_some_and(|s| !s.contains('\0'))
        && !path.components().any(|c| c == Component::ParentDir)
}
impl Folders {
    pub fn load(dir: &Path, pinned: &Path) -> Self {
        let path = dir.join("library.toml");
        let result = (|| -> Result<Vec<PathBuf>, String> {
            let raw = match fs::read_to_string(&path) {
                Ok(raw) => raw,
                Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(vec![]),
                Err(e) => return Err(e.to_string()),
            };
            let prefs: Preferences = toml::from_str(&raw).map_err(|e| e.to_string())?;
            if prefs.version != 1 {
                return Err(format!("Unsupported library version {}", prefs.version));
            }
            let mut roots = Vec::new();
            for p in prefs.roots {
                if !valid(&p) {
                    return Err("Expected absolute folder paths without '..'".into());
                }
                if p != pinned && !roots.contains(&p) {
                    roots.push(p);
                }
            }
            Ok(roots)
        })();
        let (extra, load_error) = match result {
            Ok(roots) => (roots, None),
            Err(e) => (
                vec![],
                Some(format!(
                    "Cannot load {}: {e}. Fix the preferences and restart to edit folders.",
                    path.display()
                )),
            ),
        };
        Self {
            path,
            extra,
            load_error,
            ..Default::default()
        }
    }
    pub fn roots(&self, pinned: &Path) -> Vec<PathBuf> {
        std::iter::once(pinned.to_owned())
            .chain(self.extra.iter().cloned())
            .collect()
    }
    fn save(&mut self, roots: Vec<PathBuf>) -> Result<(), String> {
        if let Some(err) = &self.load_error {
            return Err(err.clone());
        }
        let dir = self
            .path
            .parent()
            .ok_or("No library preferences directory")?;
        let raw = toml::to_string(&Preferences {
            version: 1,
            roots: roots.clone(),
        })
        .map_err(|e| e.to_string())?;
        (|| -> io::Result<()> {
            crate::controller::private_dir(dir)?;
            let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
            tmp.write_all(raw.as_bytes())?;
            tmp.as_file().sync_all()?;
            tmp.persist(&self.path)?;
            Ok(())
        })()
        .map_err(|e| format!("Cannot save {}: {e}", self.path.display()))?;
        self.extra = roots;
        self.epoch += 1;
        Ok(())
    }
}
fn update(s: &mut Settings, roots: Vec<PathBuf>, success: &str) {
    match s.folders.save(roots) {
        Ok(()) => {
            s.reset_preview();
            s.folders.notice = success.into();
            s.folders.input = Default::default();
            s.catalog_command(Command::Roots(s.folders.epoch, s.folders.roots(&s.library)));
        }
        Err(e) => s.folders.notice = e,
    }
}
fn add(s: &mut Settings, path: PathBuf) {
    if !valid(&path) {
        s.folders.notice = "Enter an absolute folder path starting with /, without '..'.".into();
        return;
    }
    if s.folders.roots(&s.library).contains(&path) {
        s.folders.notice = "This folder is already in the library.".into();
        return;
    }
    let mut roots = s.folders.extra.clone();
    roots.push(path);
    update(s, roots, "Folder added.");
}
fn choose(s: &mut Settings, tx: &mut Tx) {
    s.folders.notice.clear();
    tx.open_folder(
        FileDialogOptions {
            title: "Add shader folder".into(),
            directory: Some(s.library.clone()),
            ..Default::default()
        },
        |s: &mut Settings, answer, tx| match answer {
            Ok(Some(path)) => add(s, path),
            Ok(None) => (),
            Err(_) => {
                s.folders.notice =
                    "The folder chooser is unavailable. Enter the absolute folder path below."
                        .into();
                tx.focus("folder-path", true);
            }
        },
    );
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn first_folder_save_creates_a_private_profile_directory() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("config/papertoy");
        let pinned = tmp.path().join("shaders");
        let extra = tmp.path().join("extra");
        let mut folders = Folders::load(&dir, &pinned);
        folders.save(vec![extra.clone()]).unwrap();
        assert_eq!(fs::metadata(&dir).unwrap().permissions().mode() & 0o077, 0);
        assert!(papertoy_profile_store::load(&dir).unwrap().is_none());
        assert_eq!(Folders::load(&dir, &pinned).roots(&pinned), [pinned, extra]);
    }

    #[test]
    fn folder_save_does_not_write_to_or_chmod_a_nonprivate_profile_directory() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("papertoy");
        fs::create_dir(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        let mut folders = Folders::load(&dir, Path::new("/default"));
        let error = folders.save(vec![PathBuf::from("/extra")]).unwrap_err();
        assert!(error.contains("private user-owned directory"));
        assert!(!dir.join("library.toml").exists());
        assert_eq!(
            fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
            0o755
        );
    }

    #[test]
    fn edits_replace_preferences_atomically_and_only_notify_catalog() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("config");
        let root = tmp.path().join("pinned");
        let (tx, rx) = std::sync::mpsc::channel();
        let (renderer, jobs) = std::sync::mpsc::sync_channel(2);
        let mut s = Settings {
            folders: Folders::load(&dir, &root),
            library: root.clone(),
            catalog_worker: Some(tx),
            worker: Some(renderer),
            ..Default::default()
        };
        let extra = tmp.path().join("extra");
        add(&mut s, root.clone());
        add(&mut s, PathBuf::from("relative"));
        assert!(!s.folders.path.exists() && rx.try_recv().is_err());
        add(&mut s, extra.clone());
        assert!(
            matches!(rx.try_recv(), Ok(Command::Roots(1, paths)) if paths == [root.clone(),extra.clone()])
        );
        let mut old = fs::File::open(&s.folders.path).unwrap();
        update(&mut s, vec![], "Removed");
        let mut original = String::new();
        old.read_to_string(&mut original).unwrap();
        assert_eq!(
            toml::from_str::<Preferences>(&original).unwrap().roots,
            [extra]
        );
        assert!(matches!(rx.try_recv(), Ok(Command::Roots(2, paths)) if paths == [root.clone()]));
        assert_eq!(Folders::load(&dir, &root).roots(&root), [root]);
        assert!(jobs.try_recv().is_err() && !dir.join("launcher.toml").exists());
        let stale = crate::catalog::Listing {
            epoch: 1,
            files: vec!["/removed/Cyan.glsl".into()],
            ..Default::default()
        };
        assert!(!s.refresh(std::sync::Arc::new(stale)) && s.draft.is_none());
    }
    #[test]
    fn invalid_preferences_are_not_overwritten() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("config");
        crate::controller::private_dir(&dir).unwrap();
        for raw in [
            "broken",
            "version = 2\nroots = []",
            "version = 1\nroots = ['relative']",
        ] {
            let path = dir.join("library.toml");
            fs::write(&path, raw).unwrap();
            let mut folders = Folders::load(&dir, Path::new("/default"));
            assert!(folders.load_error.is_some() && folders.save(vec![]).is_err());
            assert_eq!(fs::read_to_string(path).unwrap(), raw);
        }
    }
}
fn action(label: &str) -> Button {
    Button::new(label)
        .control_size(ControlSize::Large)
        .variant(ButtonVariant::Neutral)
}
pub fn view(s: &Settings, k: &Kit, gutter: f32) -> El {
    let body = |v: &str| text(v).wrap().font(k.ty.ui).color(k.c.text_base);
    let locked = s.folders.load_error.is_some();
    let mut page = col().w_full().px(gutter).py(space::S3).gap(space::S3)
        .child(action("Back to library").on_press_tx(|s: &mut Settings, tx| { s.folders.open = false; s.sync_editor(false); s.sync_live_preview(); tx.focus("Manage folders", true); }).build(k).key("folders-back").press_on_return())
        .child(text("Manage folders").role("heading").font(type_::TITLE).color(k.c.text_base))
        .child(body("The library shows .glsl files directly inside these folders. Removing a folder only stops watching it; no files are deleted."));
    for (i, root) in s.folders.roots(&s.library).into_iter().enumerate() {
        let status = if s.listing.unavailable.contains(&root) {
            "Unavailable — will retry"
        } else if s.listing.epoch != s.folders.epoch || !s.listing.scanned {
            "Checking…"
        } else {
            "Watching"
        };
        let mut folder = col()
            .gap(space::S1)
            .child(body(&format!(
                "{} · {status}",
                if i == 0 {
                    "Default folder (pinned)"
                } else {
                    "Added folder"
                }
            )))
            .child(body(&root.display().to_string()));
        if i != 0 {
            let label = format!("Remove folder: {}", root.display());
            folder = folder.child(
                action("Remove folder")
                    .disabled(locked)
                    .on_press_tx(move |s: &mut Settings, tx| {
                        let mut roots = s.folders.extra.clone();
                        roots.retain(|p| p != &root);
                        update(s, roots, "Folder removed. Files are unchanged.");
                        tx.focus("choose-folder", true);
                    })
                    .build(k)
                    .label(&label)
                    .key(label)
                    .press_on_return(),
            );
        }
        page = page.child(folder);
    }
    if let Some(dir) = crate::catalog::EXAMPLES {
        let path = PathBuf::from(dir);
        let watched = s.folders.roots(&s.library).contains(&path);
        page = page.child(
            action("Add bundled shaders")
                .disabled(locked || watched)
                .on_press(move |s: &mut Settings| add(s, path.clone()))
                .build(k)
                .key("bundled-shaders")
                .press_on_return(),
        );
    }
    page = page
        .child(
            action("Choose folder…")
                .disabled(locked)
                .on_press_tx(choose)
                .build(k)
                .key("choose-folder")
                .press_on_return(),
        )
        .child(body("Or enter an absolute folder path"))
        .child(
            TextInput::new(&s.folders.input)
                .label("Absolute folder path")
                .placeholder("/home/you/Shaders")
                .on_edit(|s: &mut Settings| &mut s.folders.input)
                .build(k)
                .key("folder-path")
                .w_full(),
        )
        .child(
            row().child(
                action("Add folder")
                    .disabled(locked)
                    .on_press(|s: &mut Settings| add(s, PathBuf::from(&s.folders.input.text)))
                    .build(k)
                    .key("add-folder")
                    .press_on_return(),
            ),
        )
        .child(
            body(s.folders.load_error.as_deref().unwrap_or(&s.folders.notice))
                .key("folder-notice")
                .live_region(LiveRegion::Polite),
        )
        // Hide and Quit stay reachable here like on Library and Settings, so a
        // person managing folders isn't stuck. This page never applies a
        // wallpaper, so it shows no Apply control.
        .child(crate::settings::window_actions(k));
    col()
        .key("folders-page")
        .w_full()
        .h_full()
        .fill(k.c.page)
        .child(
            col()
                .grow(1.)
                .min_h(0.)
                .scroll(ScrollSpec::default())
                .child(page),
        )
}
