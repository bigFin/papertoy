//! The profile's presence-only switch. Neither reading nor toggling it loads settings.
use std::{
    ffi::CString,
    fs::{File, OpenOptions},
    io,
    mem::MaybeUninit,
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::fs::OpenOptionsExt,
    },
    path::{Path, PathBuf},
};

pub(crate) const FILENAME: &str = "quiet-mode";

pub(crate) fn profile_path(path: &Path) -> PathBuf {
    // A trailing slash or "/." must not turn a final symlink into an
    // intermediate component and bypass O_NOFOLLOW.
    path.components().collect()
}

pub(crate) fn open_profile(path: &Path) -> io::Result<Option<File>> {
    if !path.is_absolute() {
        return Err(io::Error::other("profile directory must be absolute"));
    }
    let dir = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
        .open(profile_path(path))
    {
        Ok(dir) => dir,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    crate::controller::validate_profile_directory(&dir.metadata()?)?;
    Ok(Some(dir))
}

pub(crate) fn enabled_in(dir: &File) -> io::Result<bool> {
    let name = CString::new(FILENAME).unwrap();
    let mut stat = MaybeUninit::uninit();
    // SAFETY: the directory FD, name and writable stat storage live through the call.
    if unsafe {
        libc::fstatat(
            dir.as_raw_fd(),
            name.as_ptr(),
            stat.as_mut_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    } == 0
    {
        // A dangling marker symlink is still a reason not to start rendering.
        return Ok(true);
    }
    match io::Error::last_os_error() {
        e if e.kind() == io::ErrorKind::NotFound => Ok(false),
        e => Err(e),
    }
}

pub(crate) fn enabled(dir: &Path) -> io::Result<bool> {
    match open_profile(dir)? {
        Some(dir) => enabled_in(&dir),
        None => Ok(false),
    }
}

pub(crate) fn set_enabled(path: &Path, enabled: bool) -> io::Result<()> {
    let dir = if let Some(dir) = open_profile(path)? {
        dir
    } else if enabled {
        let path = profile_path(path);
        crate::controller::private_dir(&path)?;
        open_profile(&path)?.ok_or_else(|| io::Error::other("profile directory disappeared"))?
    } else {
        return Ok(());
    };
    let name = CString::new(FILENAME).unwrap();
    if enabled {
        // There is no content to stage. O_CREAT|O_EXCL publishes the empty
        // marker atomically and never opens an existing entry (even a symlink).
        // SAFETY: the owned directory FD and name live through the call.
        let fd = unsafe {
            libc::openat(
                dir.as_raw_fd(),
                name.as_ptr(),
                libc::O_CREAT | libc::O_EXCL | libc::O_WRONLY | libc::O_CLOEXEC,
                0o600 as libc::mode_t,
            )
        };
        if fd < 0 {
            let e = io::Error::last_os_error();
            return if e.kind() == io::ErrorKind::AlreadyExists {
                Ok(())
            } else {
                Err(e)
            };
        }
        // SAFETY: openat succeeded and transferred ownership of this new FD.
        unsafe { File::from_raw_fd(fd) }.sync_all()?;
    } else {
        // SAFETY: the owned directory FD and name live through the call.
        if unsafe { libc::unlinkat(dir.as_raw_fd(), name.as_ptr(), 0) } != 0 {
            let e = io::Error::last_os_error();
            return if e.kind() == io::ErrorKind::NotFound {
                Ok(())
            } else {
                Err(e)
            };
        }
    }
    dir.sync_all()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    #[test]
    fn absent_reads_and_disable_do_not_create_a_profile() {
        let root = tempfile::tempdir().unwrap();
        let profile = root.path().join("a/profile");
        assert!(!enabled(&profile).unwrap());
        set_enabled(&profile, false).unwrap();
        assert!(!root.path().join("a").exists());

        set_enabled(&profile, true).unwrap();
        assert!(enabled(&profile).unwrap());
        let marker = profile.join(FILENAME);
        assert_eq!(
            marker.metadata().unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(marker.metadata().unwrap().len(), 0);
        let settings = profile.join("render-preferences.toml");
        fs::write(&settings, b"unrelated").unwrap();
        set_enabled(&profile, true).unwrap();
        set_enabled(&profile, false).unwrap();
        set_enabled(&profile, false).unwrap();
        assert!(!enabled(&profile).unwrap());
        assert_eq!(fs::read(settings).unwrap(), b"unrelated");
        assert_eq!(profile.read_dir().unwrap().count(), 1);
    }

    #[test]
    fn unsafe_profiles_are_not_absent_and_marker_symlinks_are_never_followed() {
        let root = tempfile::tempdir().unwrap();
        let profile = root.path().join("profile");
        crate::controller::private_dir(&profile).unwrap();
        let alias = root.path().join("alias");
        symlink(&profile, &alias).unwrap();
        for path in [&alias, &alias.join("."), &alias.join("")] {
            assert!(enabled(path).is_err());
            assert!(set_enabled(path, true).is_err());
            assert!(set_enabled(path, false).is_err());
        }
        fs::set_permissions(&profile, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(enabled(&profile).is_err());
        assert!(set_enabled(&profile, true).is_err());
        assert!(set_enabled(&profile, false).is_err());
        // Root can traverse and read despite these permission bits.
        if unsafe { libc::geteuid() } != 0 {
            fs::set_permissions(&profile, fs::Permissions::from_mode(0o400)).unwrap();
            assert_eq!(
                enabled(&profile).unwrap_err().kind(),
                io::ErrorKind::PermissionDenied
            );
            fs::set_permissions(&profile, fs::Permissions::from_mode(0o000)).unwrap();
            assert_eq!(
                enabled(&profile).unwrap_err().kind(),
                io::ErrorKind::PermissionDenied
            );
        }
        fs::set_permissions(&profile, fs::Permissions::from_mode(0o700)).unwrap();
        let marker = profile.join(FILENAME);
        let missing = root.path().join("missing");
        symlink(&missing, &marker).unwrap();
        assert!(enabled(&profile).unwrap());
        set_enabled(&profile, true).unwrap();
        assert_eq!(fs::read_link(&marker).unwrap(), missing);
        set_enabled(&profile, false).unwrap();
        assert!(!enabled(&profile).unwrap() && !missing.exists());
    }
}
