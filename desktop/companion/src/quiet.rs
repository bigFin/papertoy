//! Its inode changes on every Quiet transition, including when turning Quiet off.
use std::{
    ffi::CString,
    fs::{File, OpenOptions},
    io::{self, Read, Write},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::fs::{MetadataExt, OpenOptionsExt},
    },
    path::{Path, PathBuf},
};

pub(crate) const FILENAME: &str = "quiet-mode";
const ON: &[u8] = b"on\n";
const OFF: &[u8] = b"off\n";

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct Snapshot {
    pub(crate) enabled: bool,
    pub(crate) identity: Option<(u64, u64)>,
}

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

/// Keep the optional handle for as long as an observer relies on this identity.
pub(crate) fn snapshot_in(dir: Option<&File>) -> io::Result<(Snapshot, Option<File>)> {
    let Some(dir) = dir else {
        return Ok((Snapshot::default(), None));
    };
    let name = CString::new(FILENAME).unwrap();
    // SAFETY: the owned directory FD and name live through this call.
    let fd = unsafe {
        libc::openat(
            dir.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY,
        )
    };
    if fd < 0 {
        let e = io::Error::last_os_error();
        return if e.kind() == io::ErrorKind::NotFound {
            Ok((Snapshot::default(), None))
        } else {
            Err(e)
        };
    }
    // SAFETY: openat succeeded and transferred ownership of the new FD.
    let file = unsafe { File::from_raw_fd(fd) };
    let stat = file.metadata()?;
    // An atomic replacement can unlink this inode before we inspect it.
    // Reject hard-linked or non-private entries, not an unlinked old snapshot.
    if !stat.is_file()
        || stat.uid() != unsafe { libc::geteuid() }
        || stat.mode() & 0o077 != 0
        || stat.nlink() > 1
        || !(3..=4).contains(&stat.len())
    {
        return Err(io::Error::other(
            "Quiet mode state is not a private state file",
        ));
    }
    let mut bytes = Vec::with_capacity(5);
    (&file).take(5).read_to_end(&mut bytes)?;
    let enabled = match bytes.as_slice() {
        ON => true,
        OFF => false,
        _ => return Err(io::Error::other("invalid Quiet mode state")),
    };
    Ok((
        Snapshot {
            enabled,
            identity: Some((stat.dev(), stat.ino())),
        },
        Some(file),
    ))
}

pub(crate) fn snapshot(dir: &Path) -> io::Result<Snapshot> {
    let dir = open_profile(dir)?;
    Ok(snapshot_in(dir.as_ref())?.0)
}

pub(crate) fn enabled(dir: &Path) -> io::Result<bool> {
    Ok(snapshot(dir)?.enabled)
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
    let (before, _pin) = snapshot_in(Some(&dir))?;
    if before.enabled == enabled {
        return Ok(());
    }
    // Use the validated directory inode for both staging and publication.
    // The OFF file must remain published, so an old observer can't mistake a
    // full on→off cycle for no change, even if it started before this profile.
    let parent = PathBuf::from(format!("/proc/self/fd/{}", dir.as_raw_fd()));
    let mut staged = tempfile::NamedTempFile::with_prefix_in(".quiet-mode-", &parent)?;
    staged.write_all(if enabled { ON } else { OFF })?;
    staged.as_file().sync_all()?;
    staged.persist(parent.join(FILENAME))?;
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
        assert_eq!(snapshot(&profile).unwrap(), Snapshot::default());
        set_enabled(&profile, false).unwrap();
        assert!(!root.path().join("a").exists());

        set_enabled(&profile, true).unwrap();
        assert!(enabled(&profile).unwrap());
        let marker = profile.join(FILENAME);
        assert_eq!(
            marker.metadata().unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(fs::read(&marker).unwrap(), ON);
        let settings = profile.join("render-preferences.toml");
        fs::write(&settings, b"unrelated").unwrap();
        let on = snapshot(&profile).unwrap();
        set_enabled(&profile, true).unwrap();
        assert_eq!(snapshot(&profile).unwrap(), on);
        set_enabled(&profile, false).unwrap();
        assert_eq!(fs::read(&marker).unwrap(), OFF);
        let off = snapshot(&profile).unwrap();
        assert_ne!(off.identity, on.identity);
        assert!(off.identity.is_some());
        set_enabled(&profile, false).unwrap();
        assert_eq!(snapshot(&profile).unwrap(), off);
        assert_eq!(fs::read(settings).unwrap(), b"unrelated");
        assert_eq!(profile.read_dir().unwrap().count(), 2);
    }

    #[test]
    fn old_off_snapshot_stays_pinned_across_a_full_cycle() {
        let root = tempfile::tempdir().unwrap();
        let profile = root.path().join("profile");
        set_enabled(&profile, true).unwrap();
        set_enabled(&profile, false).unwrap();
        let dir = open_profile(&profile).unwrap().unwrap();
        let (baseline, pin) = snapshot_in(Some(&dir)).unwrap();
        for _ in 0..3 {
            set_enabled(&profile, true).unwrap();
            set_enabled(&profile, false).unwrap();
            assert_ne!(snapshot(&profile).unwrap().identity, baseline.identity);
        }
        assert_eq!(pin.unwrap().metadata().unwrap().nlink(), 0);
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
        assert!(snapshot(&profile).is_err());
        assert!(set_enabled(&profile, true).is_err());
        assert!(set_enabled(&profile, false).is_err());
        assert_eq!(fs::read_link(&marker).unwrap(), missing);
        fs::remove_file(&marker).unwrap();
        set_enabled(&profile, true).unwrap();
        fs::write(&marker, b"on\nignored\n").unwrap();
        assert!(snapshot(&profile).is_err());
        assert!(set_enabled(&profile, false).is_err());
        fs::remove_file(&marker).unwrap();
        assert!(!enabled(&profile).unwrap() && !missing.exists());
    }
}
