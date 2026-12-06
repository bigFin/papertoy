//! XDG login opt-in. Resolving Settings must never create an autostart directory.
use std::{
    env, fs, io,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

const ENTRY: &str = "io.github.bigFin.PapertoyDesktop.desktop";
const TRAY_MARKER: &str = "papertoy-desktop/start-in-tray-managed";
const HEADER: &str = "[Desktop Entry]\nType=Application\nName=Restore Papertoy wallpaper\nTerminal=false\nStartupNotify=false\nX-Papertoy-Managed=true\n";
pub const MANAGED_TRAY_NOTICE: &str =
    "Your configuration manages startup. Papertoy starts in the tray without restoring wallpaper.";

#[derive(Default)]
pub struct Login {
    file: PathBuf,
    launcher: Option<PathBuf>,
    pub enabled: bool,
    pub managed_tray: bool,
}

// Keep the profile symlink spelling in Exec; its store target changes on upgrade.
// Verify it reaches the launcher named in the installed package's desktop entry.
fn launcher(roots: impl Iterator<Item = PathBuf>) -> Option<PathBuf> {
    roots
        .filter(|root| root.is_absolute() && !root.starts_with("/nix/store"))
        .find_map(|share| {
            let stable = share.parent()?.join("bin/papertoy-desktop");
            let meta = fs::metadata(&stable).ok()?;
            if !meta.is_file() || meta.permissions().mode() & 0o111 == 0 {
                return None;
            }
            let entry = fs::read_to_string(share.join("applications").join(ENTRY)).ok()?;
            let exe = Path::new(entry.lines().find_map(|l| l.strip_prefix("Exec="))?);
            (exe.is_absolute() && fs::canonicalize(exe).ok()? == fs::canonicalize(&stable).ok()?)
                .then_some(stable)
        })
}
fn contents(exe: &Path) -> io::Result<String> {
    let s = exe
        .to_str()
        .filter(|s| !s.chars().any(|c| c.is_control() || "\"\\$`%".contains(c)))
        .ok_or_else(|| io::Error::other("Unsupported character in package launcher path"))?;
    Ok(format!("{HEADER}Exec=\"{s}\" --background\n"))
}
impl Login {
    pub fn discover(config: PathBuf, data: PathBuf) -> io::Result<Self> {
        // This is per user and deliberately independent of --profile-dir.
        let managed_tray = config.join(TRAY_MARKER).try_exists()?;
        let dirs = env::var_os("XDG_DATA_DIRS")
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| "/usr/local/share:/usr/share".into());
        let file = config.join("autostart").join(ENTRY);
        Ok(Self {
            enabled: Self::managed(&file),
            file,
            launcher: launcher(std::iter::once(data).chain(env::split_paths(&dirs))),
            managed_tray,
        })
    }
    fn managed(path: &Path) -> bool {
        // Refuse links or hand-edited entries, even if they use our desktop ID.
        if !fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && m.len() < 8192) {
            return false;
        }
        fs::read_to_string(path).is_ok_and(|s| {
            s.strip_prefix(&format!("{HEADER}Exec=\""))
                .and_then(|p| p.strip_suffix("\" --background\n"))
                .is_some_and(|p| {
                    Path::new(p).is_absolute()
                        && contents(Path::new(p)).is_ok_and(|expected| expected == s)
                })
        })
    }
    pub fn toggle(&mut self) -> io::Result<&'static str> {
        if self.managed_tray {
            return Err(io::Error::other(MANAGED_TRAY_NOTICE));
        }
        if self.enabled {
            if !Self::managed(&self.file) {
                return Err(io::Error::other(
                    "Login entry changed; inspect it before removing it",
                ));
            }
            fs::remove_file(&self.file)?;
            self.enabled = false;
            return Ok("Login restore disabled. The current wallpaper is unchanged.");
        }
        let exe = self.launcher.as_ref().ok_or_else(|| io::Error::other("Install the desktop package in a profile and expose its share directory in XDG_DATA_DIRS first"))?;
        let bytes = contents(exe)?;
        let dir = self
            .file
            .parent()
            .ok_or_else(|| io::Error::other("No autostart directory"))?;
        fs::create_dir_all(dir)?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        tmp.write_all(bytes.as_bytes())?;
        tmp.as_file().sync_all()?;
        tmp.persist_noclobber(&self.file).map_err(|e| {
            if e.error.kind() == io::ErrorKind::AlreadyExists {
                io::Error::other(format!(
                    "Existing login entry left unchanged: {}",
                    self.file.display()
                ))
            } else {
                e.error
            }
        })?;
        self.enabled = true;
        Ok(
            "Login restore enabled. If your desktop runs XDG autostart entries, PaperToy can restore your saved wallpaper without opening Settings.",
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Fixtures live under the build's own output directory, not tempdir():
    // that keeps them inside a path this checkout resolves normally on every
    // platform the desktop tests run on, and each test gets a fresh copy.
    fn tmp(name: &str) -> PathBuf {
        let dir = Path::new(env!("OUT_DIR")).join("login-tests").join(name);
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn executable(path: &Path) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, "#!/bin/sh\n").unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o111)).unwrap();
    }

    fn entry(share: &Path, exec: &str) {
        fs::create_dir_all(share.join("applications")).unwrap();
        fs::write(
            share.join("applications").join(ENTRY),
            format!("[Desktop Entry]\nType=Application\nName=Papertoy Settings\nExec={exec}\n"),
        )
        .unwrap();
    }

    // Fabric joins the package into a profile and rewrites the desktop entry to
    // the profile wrapper. Lookup accepts that wrapper and keeps the stable
    // profile spelling in Exec, because the store target changes on upgrade.
    #[test]
    fn accepts_profile_share_sibling_bin_and_writes_stable_exec() {
        let dir = tmp("profile");
        executable(&dir.join("store/real-package/bin/papertoy-desktop"));
        let profile = dir.join("profile");
        std::os::unix::fs::symlink(dir.join("store/real-package"), &profile).unwrap();
        let root = profile.join("share");
        let launcher_path = profile.join("bin/papertoy-desktop");
        entry(&root, launcher_path.to_str().unwrap());
        assert_eq!(launcher(std::iter::once(root)), Some(launcher_path.clone()));
        assert_eq!(
            contents(&launcher_path).unwrap(),
            format!(
                "{HEADER}Exec=\"{}\" --background\n",
                launcher_path.display()
            ),
            "Exec must keep the stable profile path so upgrades do not break it"
        );
    }

    // The installed entry can name a symlink chain that reaches the launcher
    // through a different spelling than the sibling `bin` path. Lookup must
    // compare resolved paths, and return the stable sibling spelling.
    #[test]
    fn accepts_exec_canonicalized_through_symlinks() {
        let dir = tmp("symlinks");
        let root = dir.join("share");
        let real = dir.join("store/real-package/bin");
        executable(&real.join("papertoy-desktop"));
        std::os::unix::fs::symlink(&real, dir.join("bin")).unwrap();
        // A per-file link, so this fails if either side is compared as text
        // instead of resolved, and if a store upgrade replaces the file.
        let installed = dir.join("installed");
        fs::create_dir_all(&installed).unwrap();
        std::os::unix::fs::symlink(
            dir.join("bin/papertoy-desktop"),
            installed.join("papertoy-desktop"),
        )
        .unwrap();
        entry(&root, &installed.join("papertoy-desktop").to_string_lossy());
        assert_eq!(
            launcher(std::iter::once(root)),
            Some(dir.join("bin/papertoy-desktop"))
        );
    }

    #[test]
    fn rejects_absent_share_root_or_entry() {
        let dir = tmp("absent");
        let root = dir.join("share");
        let stable = dir.join("bin/papertoy-desktop");
        executable(&stable);
        fs::create_dir_all(&root).unwrap();
        assert_eq!(launcher(std::iter::once(root.clone())), None, "no entry");
        assert_eq!(
            launcher(std::iter::once(dir.join("missing/share"))),
            None,
            "share root absent"
        );
        entry(&root, stable.to_str().unwrap());
        assert_eq!(launcher(std::iter::once(root)), Some(stable));
    }

    #[test]
    fn rejects_mismatched_entry_relative_or_store_roots() {
        let dir = tmp("mismatch");
        let root = dir.join("share");
        let stable = dir.join("bin/papertoy-desktop");
        executable(&stable);
        let other = dir.join("other/bin/papertoy-desktop");
        executable(&other);
        // Run from this test's directory, so the relative spellings below
        // resolve here; rejecting them then shows the absolute-path rule.
        env::set_current_dir(&dir).unwrap();
        fs::create_dir_all("share").unwrap();
        fs::create_dir_all("bin").unwrap();
        for exec in [
            other.to_str().unwrap(),
            "papertoy-desktop",
            "./bin/papertoy-desktop",
            "/nix/store/00-real-package/bin/papertoy-desktop",
            "",
        ] {
            entry(&root, exec);
            assert_eq!(
                launcher(std::iter::once(root.clone())),
                None,
                "Exec={exec:?}"
            );
        }
        // A launcher spelled through a relative path: its own text still
        // matches what `contents` would write, so only the absolute-path rule
        // rejects it.
        entry(&root, "bin/papertoy-desktop");
        assert_eq!(
            launcher(std::iter::once(root.clone())),
            None,
            "relative Exec"
        );
        entry(&root, stable.to_str().unwrap());
        assert_eq!(
            launcher(std::iter::once(root.clone())),
            Some(stable.clone()),
            "control: a valid entry passes"
        );
        assert_eq!(
            launcher(std::iter::once(PathBuf::from("share"))),
            None,
            "relative root, even with a valid entry in it"
        );
        assert_eq!(
            launcher(std::iter::once(PathBuf::from(
                "/nix/store/00-package/share"
            ))),
            None,
            "store roots change on upgrade"
        );
    }

    #[test]
    fn rejects_launcher_that_is_not_an_executable_file() {
        let dir = tmp("mode");
        let root = dir.join("share");
        let stable = dir.join("bin/papertoy-desktop");
        executable(&stable);
        entry(&root, stable.to_str().unwrap());
        assert_eq!(
            launcher(std::iter::once(root.clone())),
            Some(stable.clone())
        );
        fs::set_permissions(&stable, fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(
            launcher(std::iter::once(root.clone())),
            None,
            "not executable"
        );
        fs::remove_file(&stable).unwrap();
        fs::create_dir(&stable).unwrap();
        assert_eq!(launcher(std::iter::once(root)), None, "directory, not file");

        // A profile's `bin` is a link to the package, so the launcher reached
        // through it is a link too; the mode that counts is the file's own.
        let dir = tmp("mode-link");
        let root = dir.join("share");
        executable(&dir.join("store/package/bin/papertoy-desktop"));
        std::os::unix::fs::symlink(dir.join("store/package/bin"), dir.join("bin")).unwrap();
        let linked = dir.join("bin/papertoy-desktop");
        entry(&root, linked.to_str().unwrap());
        assert_eq!(
            launcher(std::iter::once(root.clone())),
            Some(linked.clone())
        );
        let real = dir.join("store/package/bin/papertoy-desktop");
        fs::set_permissions(&real, fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(
            launcher(std::iter::once(root)),
            None,
            "the target behind a link must be executable too"
        );
    }

    // XDG_DATA_DIRS can list several roots. One that has no usable entry must
    // not hide a later root that does.
    #[test]
    fn skips_unusable_roots_and_retries_a_later_match() {
        let dir = tmp("roots");
        let empty = dir.join("empty/share");
        fs::create_dir_all(&empty).unwrap();
        let stale = dir.join("stale/share");
        executable(&dir.join("stale/bin/papertoy-desktop"));
        entry(&stale, "/nix/store/00-old/bin/papertoy-desktop");
        let good = dir.join("good/share");
        let good_launcher = dir.join("good/bin/papertoy-desktop");
        executable(&good_launcher);
        entry(&good, good_launcher.to_str().unwrap());
        assert_eq!(
            launcher(vec![empty, stale, good].into_iter()),
            Some(good_launcher)
        );
    }

    #[test]
    fn managed_autostart_contents_must_match_the_stable_scheme() {
        let dir = tmp("managed");
        let file = dir.join("autostart").join(ENTRY);
        // Keep the fixture root out of the long Exec below, or it repeats
        // itself along with the padding.
        let link = dir.join("m");
        std::os::unix::fs::symlink(&dir, &link).unwrap();
        let exe = link.join("bin/papertoy-desktop");
        let good = contents(&exe).unwrap();
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        // At 8192 bytes the file is over the cap; one byte less is under it.
        // Both are still a valid entry as text, so the cap is the only thing
        // that can tell them apart.
        let entry_of = |len: usize| {
            let (head, tail) = good.split_once("Exec=\"").unwrap();
            let path = tail.strip_suffix("\" --background\n").unwrap();
            let pad = len - good.len();
            format!("{head}Exec=\"{path}{}\" --background\n", " ".repeat(pad))
        };
        let write = |s: &str| {
            fs::write(&file, s).unwrap();
            Login::managed(&file)
        };
        assert_eq!(entry_of(8191).len(), 8191);
        assert!(write(&entry_of(8191)), "under the cap");
        assert_eq!(entry_of(8192).len(), 8192);
        assert!(!write(&entry_of(8192)), "at the cap");
        assert!(write(&good), "canonical stable entry");
        for bad in [
            good.replace(" --background\n", "\n"),
            good.replace("Terminal=false", "Terminal=true"),
            good.replace("Exec=\"", "Exec="),
            good.replace("X-Papertoy-Managed=true\n", ""),
            format!("{good}Exec=/tmp/other\n"),
            // Long, but under the cap: rejected for its text, not its size.
            format!("{good}{}", "x".repeat(8191 - good.len())),
            "# custom\n".into(),
        ] {
            assert!(!write(&bad), "rejected variant {bad:?}");
        }
        // An entry filed here that names a launcher through a relative path:
        // its own text still matches what `contents` would write for that
        // path, so only the absolute-path rule rejects it.
        assert!(!write(
            &contents(Path::new("bin/papertoy-desktop")).unwrap()
        ));

        // Control: an entry that names another absolute launcher is still
        // managed, so the loop above is not rejecting because of the fixture.
        let control = contents(&dir.join("other/bin/papertoy-desktop")).unwrap();
        assert!(write(&control), "control: another absolute launcher passes");
        fs::write(&file, &good).unwrap();
        let link = dir.join("link.desktop");
        std::os::unix::fs::symlink(&file, &link).unwrap();
        assert!(!Login::managed(&link), "symlinked entries are refused");
        assert!(
            !Login::managed(&dir.join("missing.desktop")),
            "absent entry"
        );
    }

    #[test]
    fn never_overwrites_other_entries_or_removes_hand_edits() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("autostart").join(ENTRY);
        let mut login = Login {
            file: file.clone(),
            launcher: Some("/test profile/bin/papertoy-desktop".into()),
            ..Login::default()
        };
        login.toggle().unwrap();
        assert!(Login::managed(&file));
        fs::write(&file, "# custom\n").unwrap();
        assert!(login.toggle().is_err());
        login.enabled = false;
        assert!(login.toggle().is_err());
        assert_eq!(fs::read_to_string(&file).unwrap(), "# custom\n");
        assert!(contents(Path::new("/test/%u/bin/papertoy-desktop")).is_err());
    }

    #[test]
    fn managed_tray_disables_toggle_without_touching_legacy_entry() {
        let dir = tempfile::tempdir().unwrap();
        let config = dir.path().join("config");
        let data = dir.path().join("data");
        let file = config.join("autostart").join(ENTRY);
        let marker = config.join(TRAY_MARKER);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::create_dir_all(marker.parent().unwrap()).unwrap();
        let existing = contents(Path::new("/test profile/bin/papertoy-desktop")).unwrap();
        fs::write(&file, &existing).unwrap();
        fs::write(&marker, "").unwrap();

        let mut policy = Login::discover(config.clone(), data.clone()).unwrap();
        assert!(policy.managed_tray && policy.enabled);
        assert_eq!(
            policy.toggle().unwrap_err().to_string(),
            MANAGED_TRAY_NOTICE
        );
        assert_eq!(fs::read_to_string(&file).unwrap(), existing);

        fs::remove_file(marker).unwrap();
        let mut policy = Login::discover(config, data).unwrap();
        assert!(!policy.managed_tray && policy.enabled);
        policy.toggle().unwrap();
        assert!(!file.exists());
    }
}
