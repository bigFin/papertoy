//! Explicit still export. No output discovery, wallpaper state or lock hooks.
use crate::validator::{MAX_SOURCE, Reply, run_job};
use std::{
    io::{self, Write},
    path::Path,
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

// Keep these caps in sync with src/validator.zig. Allow UHD and DCI 4K,
// including portrait, without permitting a 4096 x 4096 allocation.
const MAX_AXIS: u32 = 4096;
const MAX_PIXELS: u32 = 4096 * 2160;
const EXPORT_TIMEOUT: Duration = Duration::from_secs(30);
pub const DEFAULT_SIZE: [u32; 2] = [1920, 1080];

#[derive(Clone, Copy, Debug)]
pub struct Size {
    pub width: u32,
    pub height: u32,
}

impl Size {
    pub fn validate(self) -> io::Result<()> {
        self.frame_bytes().map(|_| ())
    }

    fn frame_bytes(self) -> io::Result<usize> {
        let Self { width, height } = self;
        if !(1..=MAX_AXIS).contains(&width)
            || !(1..=MAX_AXIS).contains(&height)
            || width * height > MAX_PIXELS
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "still export needs positive dimensions up to 4096 per axis and 8,847,360 pixels",
            ));
        }
        Ok((width * height) as usize * 4)
    }

    fn header(self) -> String {
        format!("papertoy-still/1 {} {} rgba8\n", self.width, self.height)
    }
}

/// Run on a worker, passing the trusted packaged `PAPERTOY_PREVIEW_HELPER`
/// (not the renderer or a PATH lookup), a source snapshot, an explicit size,
/// and a destination in an existing directory. The helper compiles the
/// snapshot before drawing; no separate validation or source-file reread is
/// needed. The caller chooses a still path, never a live wallpaper path.
///
/// Set `cancelled` to true to stop before publication; do not reset it during
/// a job. Cancellation and the 30-second deadline are checked up to the atomic
/// rename. Once that commit starts, it wins the race. Filesystem calls can
/// block past the deadline, but a late pre-commit failure leaves the previous
/// destination untouched.
pub fn export_png(
    helper: &Path,
    source: &str,
    size: Size,
    destination: &Path,
    cancelled: &AtomicBool,
) -> io::Result<()> {
    export_until(
        helper,
        source,
        size,
        destination,
        cancelled,
        Instant::now() + EXPORT_TIMEOUT,
    )
}

fn check_job(cancelled: &AtomicBool, deadline: Instant) -> io::Result<()> {
    if cancelled.load(Ordering::Acquire) {
        return Err(io::Error::new(
            io::ErrorKind::Interrupted,
            "export cancelled",
        ));
    }
    if Instant::now() >= deadline {
        return Err(io::Error::new(
            io::ErrorKind::TimedOut,
            "still export timed out",
        ));
    }
    Ok(())
}

fn verify_frame<'a>(reply: &'a Reply, header: &str, frame_bytes: usize) -> io::Result<&'a [u8]> {
    if reply.full_input && reply.status.code() == Some(2) && reply.stdout.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "still export could not compile or link the shader",
        ));
    }
    if reply.full_input
        && reply.status.success()
        && let Some(pixels) = reply.stdout.strip_prefix(header.as_bytes())
        && pixels.len() == frame_bytes
        && pixels.chunks_exact(4).all(|p| p[3] == 255)
    {
        return Ok(pixels);
    }
    Err(io::Error::new(
        io::ErrorKind::InvalidData,
        format!(
            "still helper did not return one complete opaque frame ({})",
            reply.status
        ),
    ))
}

fn export_until(
    helper: &Path,
    source: &str,
    size: Size,
    destination: &Path,
    cancelled: &AtomicBool,
    deadline: Instant,
) -> io::Result<()> {
    let frame_bytes = size.frame_bytes()?;
    if source.is_empty() || source.len() > MAX_SOURCE || source.as_bytes().contains(&0) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "still export needs nonempty GLSL without NUL bytes (up to 1 MiB)",
        ));
    }
    if !helper.is_absolute() || destination.file_name().is_none() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "still export requires an absolute packaged helper path and a destination filename",
        ));
    }
    check_job(cancelled, deadline)?;
    let header = size.header();
    let reply = run_job(
        helper,
        &[
            "--export-still-glsl",
            &size.width.to_string(),
            &size.height.to_string(),
        ],
        source,
        deadline,
        header.len() + frame_bytes,
        Some(cancelled),
    )
    .map_err(|error| {
        if error.kind() == io::ErrorKind::TimedOut {
            io::Error::new(io::ErrorKind::TimedOut, "still export timed out")
        } else {
            error
        }
    })?;
    let pixels = verify_frame(&reply, &header, frame_bytes)?;
    check_job(cancelled, deadline)?;
    let parent = destination
        .parent()
        .filter(|path| !path.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut staging = tempfile::NamedTempFile::new_in(parent)?;
    {
        let mut encoder = png::Encoder::new(staging.as_file_mut(), size.width, size.height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::Fast);
        let mut writer = encoder.write_header().map_err(png_error)?;
        let mut stream = writer.stream_writer().map_err(png_error)?;
        for row in pixels.chunks_exact(size.width as usize * 4) {
            check_job(cancelled, deadline)?;
            stream.write_all(row)?;
        }
        stream.finish().map_err(png_error)?;
        writer.finish().map_err(png_error)?;
    }
    staging.as_file().sync_all()?;
    check_job(cancelled, deadline)?;
    staging.persist(destination).map_err(|error| error.error)?;
    Ok(())
}

fn png_error(error: png::EncodingError) -> io::Error {
    match error {
        png::EncodingError::IoError(error) => error,
        error => io::Error::other(error),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, io::BufReader, os::unix::fs::PermissionsExt, process::Command, thread};

    const SMALL: Size = Size {
        width: 3,
        height: 2,
    };
    const OLD: &[u8] = b"previous lock still";
    const ROW_SHADER: &str = r#"
void mainImage(out vec4 c, in vec2 p) {
    bool still = iResolution.xy == vec2(3, 2) && iTime == 0.75 &&
        iTimeDelta == 0.0 && iFrame == 0 && iFrameRate == 0.0 &&
        iAudioActive == 0.0 && iAudioBands == vec4(0.0);
    c = !still ? vec4(0, 1, 0, 1) :
        p.y > 1.0 ? vec4(1, 0, 0, 0.5) : vec4(0, 0, 1, 0.5);
}
"#;

    fn fixture(dir: &Path, body: &str) -> std::path::PathBuf {
        let python = Command::new("python3")
            .args(["-c", "import sys; print(sys.executable)"])
            .output()
            .unwrap();
        assert!(python.status.success());
        let helper = dir.join("helper");
        fs::write(
            &helper,
            format!(
                "#!{}\nimport os, sys\nassert sys.argv[1:] == ['--export-still-glsl', '3', '2']\n{body}\n",
                str::from_utf8(&python.stdout).unwrap().trim(),
            ),
        )
        .unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        helper
    }

    fn assert_png(path: &Path) {
        let mut decoder = png::Decoder::new(BufReader::new(fs::File::open(path).unwrap()))
            .read_info()
            .unwrap();
        let mut pixels = vec![0; decoder.output_buffer_size().unwrap()];
        let image = decoder.next_frame(&mut pixels).unwrap();
        assert_eq!((image.width, image.height), (3, 2));
        assert_eq!(image.color_type, png::ColorType::Rgba);
        assert_eq!(image.bit_depth, png::BitDepth::Eight);
        assert_eq!(
            pixels,
            [[255, 0, 0, 255].repeat(3), [0, 0, 255, 255].repeat(3)].concat()
        );
    }

    #[test]
    fn size_and_source_bounds_before_launch() {
        for (width, height) in [
            (0, 1),
            (1, 0),
            (4097, 1),
            (1, 4097),
            (4096, 2161),
            (u32::MAX, u32::MAX),
        ] {
            assert!(Size { width, height }.frame_bytes().is_err());
        }
        for (width, height) in [(1, 1), (3840, 2160), (2160, 3840), (4096, 2160)] {
            assert_eq!(
                Size { width, height }.frame_bytes().unwrap(),
                (width * height * 4) as usize
            );
        }
        for source in ["", "\0", &" ".repeat(MAX_SOURCE + 1)] {
            assert_eq!(
                export_png(
                    Path::new("/missing"),
                    source,
                    SMALL,
                    Path::new("unused.png"),
                    &AtomicBool::new(false)
                )
                .unwrap_err()
                .kind(),
                io::ErrorKind::InvalidInput,
            );
        }
    }

    #[test]
    fn only_a_verified_frame_replaces_destination() {
        let dir = tempfile::tempdir().unwrap();
        let dest = dir.path().join("still.png");
        let wallpaper = dir.path().join("wallpaper.png");
        fs::write(&dest, OLD).unwrap();
        fs::write(&wallpaper, b"wallpaper sentinel").unwrap();
        let old_reader = fs::File::open(&dest).unwrap();
        let cancelled = AtomicBool::new(false);
        for (tail, expected) in [
            ("p = p[:-1]", io::ErrorKind::InvalidData),
            ("p += b'!'", io::ErrorKind::Other),
            (
                "p = p.replace(b'3 2', b'2 3', 1)",
                io::ErrorKind::InvalidData,
            ),
            ("p = p[:-1] + b'\\x7f'", io::ErrorKind::InvalidData),
            ("sys.exit(2)", io::ErrorKind::InvalidData),
        ] {
            let helper = fixture(
                dir.path(),
                &format!(
                    "assert sys.stdin.buffer.read() == b'snapshot'\np=b'papertoy-still/1 3 2 rgba8\\n' + b'\\xff\\0\\0\\xff' * 3 + b'\\0\\0\\xff\\xff' * 3\n{tail}\nsys.stdout.buffer.write(p)"
                ),
            );
            assert_eq!(
                export_png(&helper, "snapshot", SMALL, &dest, &cancelled)
                    .unwrap_err()
                    .kind(),
                expected
            );
            assert_eq!(fs::read(&dest).unwrap(), OLD);
            assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 3);
        }
        let helper = fixture(
            dir.path(),
            "assert sys.stdin.buffer.read() == b'snapshot'\nsys.stdout.buffer.write(b'papertoy-still/1 3 2 rgba8\\n' + b'\\xff\\0\\0\\xff' * 3 + b'\\0\\0\\xff\\xff' * 3)",
        );
        // A successful render followed by a failed rename does not leak staging.
        let blocked = dir.path().join("dir.png");
        fs::create_dir(&blocked).unwrap();
        assert!(export_png(&helper, "snapshot", SMALL, &blocked, &cancelled).is_err());
        assert!(blocked.is_dir());
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 4);
        assert_eq!(fs::read(&dest).unwrap(), OLD);
        export_png(&helper, "snapshot", SMALL, &dest, &cancelled).unwrap();
        assert_png(&dest);
        assert_eq!(std::io::read_to_string(old_reader).unwrap().as_bytes(), OLD);
        assert_eq!(fs::read(wallpaper).unwrap(), b"wallpaper sentinel");
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 4);
    }

    #[test]
    fn deadline_and_cancellation_kill_and_reap_the_owned_helper() {
        for should_cancel in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let dest = dir.path().join("still.png");
            let pid_path = dir.path().join("helper.pid");
            fs::write(&dest, OLD).unwrap();
            let helper = fixture(
                dir.path(),
                "assert sys.stdin.buffer.read() == b'snapshot'\nfrom pathlib import Path\nimport time\npid = Path(__file__).with_name('pid.new')\npid.write_text(str(os.getpid()))\npid.rename(pid.with_name('helper.pid'))\ntime.sleep(60)",
            );
            let cancelled = AtomicBool::new(false);
            thread::scope(|scope| {
                let deadline =
                    Instant::now() + Duration::from_secs(if should_cancel { 4 } else { 1 });
                let (helper, dest, cancelled) = (&helper, &dest, &cancelled);
                let worker = scope.spawn(move || {
                    export_until(helper, "snapshot", SMALL, dest, cancelled, deadline)
                });
                let pid = loop {
                    if let Ok(pid) = fs::read_to_string(&pid_path) {
                        break pid;
                    }
                    assert!(
                        Instant::now() < deadline && !worker.is_finished(),
                        "helper did not start"
                    );
                    thread::sleep(Duration::from_millis(5));
                };
                if should_cancel {
                    cancelled.store(true, Ordering::Release);
                }
                let error = worker.join().unwrap().unwrap_err();
                assert_eq!(
                    error.kind(),
                    if should_cancel {
                        io::ErrorKind::Interrupted
                    } else {
                        io::ErrorKind::TimedOut
                    }
                );
                assert!(
                    !Path::new("/proc").join(pid).exists(),
                    "helper was not reaped"
                );
            });
            assert_eq!(fs::read(&dest).unwrap(), OLD);
            assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 3);
        }
    }

    #[test]
    #[ignore = "set PAPERTOY_TEST_STILL_HELPER to the packaged libexec/validate-glsl"]
    fn packaged_helper_to_png() {
        let helper =
            std::path::PathBuf::from(std::env::var_os("PAPERTOY_TEST_STILL_HELPER").unwrap());
        let dir = tempfile::tempdir().unwrap();
        let dest = dir.path().join("still.png");
        let cancelled = AtomicBool::new(false);
        export_png(&helper, ROW_SHADER, SMALL, &dest, &cancelled).unwrap();
        assert_png(&dest);
        let good = fs::read(&dest).unwrap();
        assert_eq!(
            export_png(&helper, "not a shader", SMALL, &dest, &cancelled)
                .unwrap_err()
                .kind(),
            io::ErrorKind::InvalidData
        );
        assert_eq!(fs::read(&dest).unwrap(), good);
    }
}
