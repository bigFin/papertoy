//! XDG login opt-in. Resolving Settings must never create an autostart directory.
use std::{
    env, fs, io,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

const ENTRY: &str = "io.github.bigFin.PapertoyDesktop.desktop";
const HEADER: &str = "[Desktop Entry]\nType=Application\nName=Restore Papertoy wallpaper\nTerminal=false\nStartupNotify=false\nX-Papertoy-Managed=true\n";

#[derive(Default)]
pub struct Login {
    file: PathBuf,
    launcher: Option<PathBuf>,
    pub enabled: bool,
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
    pub fn discover(config: PathBuf, data: PathBuf) -> Self {
        let dirs = env::var_os("XDG_DATA_DIRS")
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| "/usr/local/share:/usr/share".into());
        let file = config.join("autostart").join(ENTRY);
        Self {
            enabled: Self::managed(&file),
            file,
            launcher: launcher(std::iter::once(data).chain(env::split_paths(&dirs))),
        }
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
        Ok("Login restore enabled. Your saved wallpaper will start without opening Settings.")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn never_overwrites_other_entries_or_removes_hand_edits() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("autostart").join(ENTRY);
        let mut login = Login {
            file: file.clone(),
            launcher: Some("/test profile/bin/papertoy-desktop".into()),
            enabled: false,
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
}
