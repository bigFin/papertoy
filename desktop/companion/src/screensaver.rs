//! Headless launcher for an idle manager. No controller or desktop state writes.
use crate::quiet::{self, open_profile};
use papertoy_profile_store::{MAX_IDENTIFIER_BYTES, MAX_SHADER_SOURCE_BYTES, RenderPreferences};
use std::{
    collections::BTreeSet,
    ffi::{OsStr, OsString},
    fs::{File, OpenOptions},
    io,
    os::{
        fd::AsRawFd,
        unix::{ffi::OsStringExt, fs::OpenOptionsExt, process::CommandExt},
    },
    path::{Path, PathBuf},
    process::Command,
};

pub const SNAPSHOT: &str = "screensaver.glsl";
const SOURCE_KEY: &std::ffi::CStr = c"user.papertoy.library-path-v1";

/// Stamp the path used by the Library onto the same staged inode as the GLSL.
/// If the filesystem does not support user attributes, the bytes can still be
/// published and will launch with the Screensaver mode defaults.
pub fn stamp(file: &File, path: &Path) -> io::Result<bool> {
    let Some(key) = crate::render_preferences::source_key(path) else {
        return Ok(false);
    };
    let bytes = key.as_bytes();
    // SAFETY: the owned FD and borrowed path bytes outlive this synchronous call.
    let rc = unsafe {
        libc::fsetxattr(
            file.as_raw_fd(),
            SOURCE_KEY.as_ptr(),
            bytes.as_ptr().cast(),
            bytes.len(),
            0,
        )
    };
    if rc == 0 {
        return Ok(true);
    }
    let error = io::Error::last_os_error();
    match error.raw_os_error() {
        Some(libc::EOPNOTSUPP | libc::ENOSYS) => Ok(false),
        _ => Err(error),
    }
}

fn source_key(file: &File) -> Option<PathBuf> {
    let mut bytes = [0; MAX_IDENTIFIER_BYTES];
    // SAFETY: the destination has the length provided; the FD stays owned by the caller.
    let n = unsafe {
        libc::fgetxattr(
            file.as_raw_fd(),
            SOURCE_KEY.as_ptr(),
            bytes.as_mut_ptr().cast(),
            bytes.len(),
        )
    };
    let bytes = bytes.get(..usize::try_from(n).ok()?)?;
    let path = PathBuf::from(OsString::from_vec(bytes.to_vec()));
    (path.is_absolute() && !bytes.contains(&0)).then_some(path)
}

fn open_shader(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY)
        .open(path)?;
    let stat = file.metadata()?;
    if !stat.is_file() || !(1..=MAX_SHADER_SOURCE_BYTES as u64).contains(&stat.len()) {
        return Err(io::Error::other(
            "expected a regular, nonempty shader of at most 1 MiB",
        ));
    }
    Ok(file)
}

fn selection(dir: Option<&File>, fallback: &Path) -> io::Result<(File, Option<PathBuf>)> {
    let Some(dir) = dir else {
        return Ok((open_shader(fallback)?, None));
    };
    let path = PathBuf::from(format!("/proc/self/fd/{}", dir.as_raw_fd())).join(SNAPSHOT);
    match open_shader(&path) {
        Ok(file) => {
            let key = source_key(&file);
            Ok((file, key))
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok((open_shader(fallback)?, None)),
        Err(e) => Err(e),
    }
}

struct Options {
    renderer: PathBuf,
    dir: PathBuf,
    fallback: PathBuf,
    outputs: BTreeSet<String>,
}

fn parse(mut args: impl Iterator<Item = OsString>) -> io::Result<Option<Options>> {
    let (mut renderer, mut dir, mut fallback, mut outputs) = (None, None, None, BTreeSet::new());
    while let Some(key) = args.next() {
        if key == "--help" || key == "-h" {
            // The installed wrapper always supplies --renderer before any
            // user arguments, including --help.
            if dir.is_none() && fallback.is_none() && outputs.is_empty() && args.next().is_none() {
                return Ok(None);
            }
            return Err(io::Error::other(
                "--help cannot be combined with launch arguments",
            ));
        }
        let value = args
            .next()
            .ok_or_else(|| io::Error::other("missing argument value"))?;
        match key.to_str() {
            Some("--output") => {
                let value = value
                    .into_string()
                    .ok()
                    .filter(|v| {
                        !v.is_empty()
                            && v.len() <= MAX_IDENTIFIER_BYTES
                            && v.bytes()
                                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
                    })
                    .ok_or_else(|| io::Error::other("expected a literal Wayland connector name"))?;
                if !outputs.insert(value) {
                    return Err(io::Error::other("duplicate screensaver output"));
                }
            }
            Some("--renderer" | "--profile-dir" | "--fallback") => {
                let path = PathBuf::from(value);
                if !path.is_absolute() {
                    return Err(io::Error::other("expected an absolute path"));
                }
                let slot = match key.to_str() {
                    Some("--renderer") => &mut renderer,
                    Some("--profile-dir") => &mut dir,
                    _ => &mut fallback,
                };
                if slot.replace(path).is_some() {
                    return Err(io::Error::other("duplicate screensaver argument"));
                }
            }
            _ => return Err(io::Error::other("unknown screensaver argument")),
        }
    }
    if outputs.is_empty() {
        return Err(io::Error::other("pass at least one --output NAME"));
    }
    Ok(Some(Options {
        renderer: renderer.ok_or_else(|| io::Error::other("missing --renderer"))?,
        dir: dir.ok_or_else(|| io::Error::other("missing --profile-dir"))?,
        fallback: fallback.ok_or_else(|| io::Error::other("missing --fallback"))?,
        outputs,
    }))
}

fn renderer_args(
    outputs: BTreeSet<String>,
    render: RenderPreferences,
    shader: &OsStr,
) -> Vec<OsString> {
    let mut args = vec!["--screensaver".into(), "--no-audio".into()];
    if let Some([w, h]) = render.resolution {
        args.extend(["--resolution".into(), format!("{w}x{h}").into()]);
    }
    if let Some(fps) = render.fps_cap {
        args.extend(["--frame-rate".into(), fps.to_string().into()]);
    }
    for connector in outputs {
        args.extend([
            "--output".into(),
            format!("id={connector},layer=overlay").into(),
        ]);
    }
    args.push(shader.to_owned());
    args
}

pub fn launch(args: impl Iterator<Item = OsString>) -> io::Result<()> {
    let Some(opts) = parse(args)? else {
        println!(
            "papertoy-screensaver --profile-dir DIR --fallback SHADER --output NAME [--output NAME ...]\n\
             Runs a silent overlay without starting the tray. Your idle manager controls when it runs."
        );
        return Ok(());
    };
    let dir = open_profile(&opts.dir)?;
    let (quiet_snapshot, quiet_file) = quiet::snapshot_in(dir.as_ref())?;
    if quiet_snapshot.enabled {
        return Ok(());
    }
    let (file, key) = selection(dir.as_ref(), &opts.fallback)?;
    let defaults = crate::render_preferences::Mode::SCREENSAVER_DEFAULT.defaults;
    let render = dir.as_ref().map_or(defaults, |dir| {
        crate::render_preferences::screensaver_from_dir(dir, key.as_deref()).unwrap_or_else(
            |error| {
                eprintln!("PaperToy screensaver: Cannot read render preferences: {error}. Using built-in screensaver defaults.");
                defaults
            },
        )
    });
    let fd = file.as_raw_fd();
    let quiet_fd = quiet_file.as_ref().map(AsRawFd::as_raw_fd);
    let shader = format!("/proc/self/fd/{fd}");
    let mut cmd = Command::new(opts.renderer);
    cmd.env_remove("PAPERTOY_MANAGED")
        // Keep checking the configured path even if it didn't exist at
        // launch. The original OFF inode cannot be recycled while held open.
        .arg("--internal-quiet-profile")
        .arg(quiet::profile_path(&opts.dir))
        .arg("--internal-quiet-baseline")
        .arg(quiet_fd.map_or_else(|| "absent".into(), |fd| fd.to_string()))
        .args(renderer_args(opts.outputs, render, OsStr::new(&shader)));
    // SAFETY: fcntl is async-signal-safe and both read-only FDs remain
    // owned across exec. No filename lookup can race the selected shader.
    unsafe {
        cmd.pre_exec(move || {
            for fd in [Some(fd), quiet_fd].into_iter().flatten() {
                if libc::fcntl(fd, libc::F_SETFD, 0) == -1 {
                    return Err(io::Error::last_os_error());
                }
            }
            Ok(())
        });
    }
    Err(cmd.exec())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, io::Read, os::unix::fs::symlink};

    #[test]
    fn selection_pins_bytes_and_key_even_when_replaced_with_identical_bytes() {
        let root = tempfile::tempdir().unwrap();
        let dir = root.path().join("profile");
        crate::controller::private_dir(&dir).unwrap();
        let shader = dir.join(SNAPSHOT);
        let fallback = root.path().join("fallback.glsl");
        fs::write(&fallback, "fallback").unwrap();
        let profile = open_profile(&dir).unwrap();
        assert_eq!(selection(profile.as_ref(), &fallback).unwrap().1, None);
        let publish = |key: &str| {
            let staged = tempfile::NamedTempFile::new_in(&dir).unwrap();
            fs::write(staged.path(), "same bytes").unwrap();
            let stamped = stamp(staged.as_file(), Path::new(key)).unwrap();
            staged.persist(&shader).unwrap();
            stamped.then(|| PathBuf::from(key))
        };
        let first = publish("/a/Shader.glsl");
        let (mut opened, key) = selection(profile.as_ref(), &fallback).unwrap();
        assert_eq!(key, first);
        let second = publish("/b/Shader.glsl");
        assert_eq!(selection(profile.as_ref(), &fallback).unwrap().1, second);
        assert_eq!(source_key(&opened), first);
        let mut readback = String::new();
        opened.read_to_string(&mut readback).unwrap();
        assert_eq!(readback, "same bytes");
        fs::remove_file(&shader).unwrap();
        symlink(dir.join("missing"), &shader).unwrap();
        assert!(selection(profile.as_ref(), &fallback).is_err());
    }

    #[test]
    fn renderer_arguments_are_literal_silent_and_output_scoped() {
        let args = renderer_args(
            ["DP-7".into(), "DP-8".into()].into(),
            RenderPreferences {
                resolution: Some([1280, 720]),
                fps_cap: Some(17),
            },
            OsStr::new("/proc/self/fd/11"),
        );
        assert_eq!(
            args,
            [
                "--screensaver",
                "--no-audio",
                "--resolution",
                "1280x720",
                "--frame-rate",
                "17",
                "--output",
                "id=DP-7,layer=overlay",
                "--output",
                "id=DP-8,layer=overlay",
                "/proc/self/fd/11"
            ]
        );
        for invalid in ["", "OUT,layer=background", "OUT=a", "OUT\n"] {
            assert!(parse(["--output".into(), OsString::from(invalid)].into_iter()).is_err());
        }
        assert!(
            parse(
                ["--renderer", "/package/bin/papertoy", "--help"]
                    .map(OsString::from)
                    .into_iter()
            )
            .unwrap()
            .is_none()
        );
    }

    #[test]
    fn a_replaced_profile_path_does_not_mix_modes_and_shader() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("profile");
        crate::controller::private_dir(&path).unwrap();
        fs::write(path.join(SNAPSHOT), "original").unwrap();
        let mut prefs = crate::render_preferences::Store::load(&path);
        prefs
            .save_screensaver(crate::render_preferences::Mode {
                policy: crate::render_preferences::Policy::Override,
                defaults: RenderPreferences {
                    fps_cap: Some(12),
                    resolution: None,
                },
            })
            .unwrap();
        let profile = open_profile(&path).unwrap();
        fs::rename(&path, root.path().join("moved")).unwrap();
        crate::controller::private_dir(&path).unwrap();
        fs::write(path.join(SNAPSHOT), "replacement").unwrap();
        let (mut file, key) = selection(profile.as_ref(), &path.join("fallback")).unwrap();
        let mut shader = String::new();
        file.read_to_string(&mut shader).unwrap();
        assert_eq!(shader, "original");
        assert_eq!(
            crate::render_preferences::screensaver_from_dir(
                profile.as_ref().unwrap(),
                key.as_deref()
            )
            .unwrap()
            .fps_cap,
            Some(12)
        );
    }
}
