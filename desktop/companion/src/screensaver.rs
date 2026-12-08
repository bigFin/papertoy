//! Headless launcher for an idle manager. No controller or desktop state writes.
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

fn selection(dir: &Path, fallback: &Path) -> io::Result<(File, Option<PathBuf>)> {
    match open_shader(&dir.join(SNAPSHOT)) {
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

fn parse(mut args: impl Iterator<Item = OsString>) -> io::Result<Options> {
    let (mut renderer, mut dir, mut fallback, mut outputs) = (None, None, None, BTreeSet::new());
    while let Some(key) = args.next() {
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
    Ok(Options {
        renderer: renderer.ok_or_else(|| io::Error::other("missing --renderer"))?,
        dir: dir.ok_or_else(|| io::Error::other("missing --profile-dir"))?,
        fallback: fallback.ok_or_else(|| io::Error::other("missing --fallback"))?,
        outputs,
    })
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
    let mut args = args.peekable();
    if args
        .peek()
        .is_some_and(|arg| arg == "--help" || arg == "-h")
    {
        args.next();
        if args.next().is_none() {
            println!(
                "papertoy-screensaver --profile-dir DIR --fallback SHADER --output NAME [--output NAME ...]\n\
                 Runs a silent overlay without starting the tray. Your idle manager controls when it runs."
            );
            return Ok(());
        }
        return Err(io::Error::other(
            "--help cannot be combined with other arguments",
        ));
    }
    let opts = parse(args)?;
    let (file, key) = selection(&opts.dir, &opts.fallback)?;
    let prefs = crate::render_preferences::Store::load(&opts.dir);
    if let Some(error) = prefs.error() {
        eprintln!("PaperToy screensaver: {error} Using built-in screensaver defaults.");
    }
    let mode = prefs.screensaver();
    let recommended = key
        .as_deref()
        .map_or_else(RenderPreferences::default, |path| {
            prefs.recommendation(path)
        });
    let render = mode.policy.resolve(mode.defaults, recommended);
    let fd = file.as_raw_fd();
    let shader = format!("/proc/self/fd/{fd}");
    let mut cmd = Command::new(opts.renderer);
    cmd.env_remove("PAPERTOY_MANAGED").args(renderer_args(
        opts.outputs,
        render,
        OsStr::new(&shader),
    ));
    // SAFETY: fcntl is async-signal-safe; the selected read-only FD remains
    // owned across exec. No filename lookup can race the next selection.
    unsafe {
        cmd.pre_exec(move || {
            if libc::fcntl(fd, libc::F_SETFD, 0) == -1 {
                return Err(io::Error::last_os_error());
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
        let dir = tempfile::tempdir().unwrap();
        let shader = dir.path().join(SNAPSHOT);
        let fallback = dir.path().join("fallback.glsl");
        fs::write(&fallback, "fallback").unwrap();
        assert_eq!(selection(dir.path(), &fallback).unwrap().1, None);
        let publish = |key: &str| {
            let staged = tempfile::NamedTempFile::new_in(dir.path()).unwrap();
            fs::write(staged.path(), "same bytes").unwrap();
            let stamped = stamp(staged.as_file(), Path::new(key)).unwrap();
            staged.persist(&shader).unwrap();
            stamped.then(|| PathBuf::from(key))
        };
        let first = publish("/a/Shader.glsl");
        let (mut opened, key) = selection(dir.path(), &fallback).unwrap();
        assert_eq!(key, first);
        let second = publish("/b/Shader.glsl");
        assert_eq!(selection(dir.path(), &fallback).unwrap().1, second);
        assert_eq!(source_key(&opened), first);
        let mut readback = String::new();
        opened.read_to_string(&mut readback).unwrap();
        assert_eq!(readback, "same bytes");
        fs::remove_file(&shader).unwrap();
        symlink(dir.path().join("missing"), &shader).unwrap();
        assert!(selection(dir.path(), &fallback).is_err());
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
    }
}
