//! One-shot compiler protocol, independent of wallpaper transactions.
use std::{
    io::{self, Read, Write},
    os::{fd::AsRawFd, unix::process::CommandExt},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

pub const MAX_SOURCE: usize = 1024 * 1024;
const MAX_TRANSCRIPT: usize = 20 * 1024;
const TIMEOUT: Duration = Duration::from_secs(4);
// Preview also runs the shader. A software-rendered frame of the bundled
// Pipes shader can take longer than the compile-only validation deadline.
const PREVIEW_TIMEOUT: Duration = Duration::from_secs(8);
pub const PREVIEW_WIDTH: u32 = 384;
pub const PREVIEW_HEIGHT: u32 = 216;
const PREVIEW_HEADER: &[u8] = b"papertoy-preview/1 384 216 rgba8\n";
const PREVIEW_BYTES: usize = PREVIEW_WIDTH as usize * PREVIEW_HEIGHT as usize * 4;

pub enum Request {
    Validate(Arc<str>),
    Preview(Arc<StillPreview>),
    Format(Arc<str>),
}

pub struct StillPreview {
    path: PathBuf,
    cancelled: AtomicBool,
}
impl StillPreview {
    pub fn new(path: PathBuf) -> Self {
        Self {
            path,
            cancelled: AtomicBool::new(false),
        }
    }
    pub fn as_path(&self) -> &Path {
        &self.path
    }
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
    }
    pub fn cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }
}

fn check_cancellation(cancelled: Option<&AtomicBool>) -> io::Result<()> {
    if cancelled.is_some_and(|flag| flag.load(Ordering::Acquire)) {
        return Err(io::Error::new(io::ErrorKind::Interrupted, "job cancelled"));
    }
    Ok(())
}

// Never label a preamble (0), postamble (2), or linker message as an
// editor location. Unknown driver formats remain visible verbatim.
fn editor_line(log: &str) -> Option<usize> {
    let (_, mapped) = log.split_once("\nEditor diagnostic (source 1 = editor line):\n")?;
    mapped.lines().find_map(|line| {
        let line = line
            .strip_prefix("error: fragment compile: ")
            .unwrap_or(line);
        let (n, _) = line.strip_prefix("1:")?.split_once('(')?;
        n.parse::<usize>().ok().filter(|&n| n > 0)
    })
}

pub(crate) fn nonblocking(pipe: &impl AsRawFd) -> io::Result<()> {
    let fd = pipe.as_raw_fd();
    // SAFETY: fd is borrowed from an owned pipe for both calls.
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFL);
        if flags < 0 || libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

fn verdict(
    status: std::process::ExitStatus,
    full_input: bool,
    raw: &[u8],
    last_discarded: Option<u8>,
) -> String {
    // Parse bytes before lossy display conversion. Zig writes a single LF-terminated
    // backend line (up to 160 renderer bytes); only compile/link failures add a log.
    let reply = raw.iter().position(|&b| b == b'\n').and_then(|end| {
        let backend =
            std::str::from_utf8(raw[..end].strip_prefix(b"papertoy-validate/1: ")?).ok()?;
        (backend.len() <= 160
            && !backend.trim().is_empty()
            && !backend.chars().any(char::is_control))
        .then_some((backend, &raw[end + 1..]))
    });
    let log = String::from_utf8_lossy(raw);
    let truncated = last_discarded.is_some();
    let last_byte = last_discarded.or_else(|| raw.last().copied());
    let suffix = if truncated { "\n[log truncated]" } else { "" };
    match (full_input, status.code(), reply) {
        (true, Some(0), Some((backend, []))) if !truncated => {
            format!("Valid GLSL on {backend}. Nothing saved or applied.")
        }
        (true, Some(2), Some((_, diagnostic)))
            if last_byte == Some(b'\n')
                && (diagnostic.starts_with(b"error: fragment compile: ")
                    || diagnostic.starts_with(b"error: program link: ")) =>
        {
            format!(
                "Invalid GLSL.{}\n{}{suffix}",
                editor_line(&log)
                    .map(|n| format!(" Editor line {n}."))
                    .unwrap_or_default(),
                log.trim_end()
            )
        }
        _ => {
            let reason = if !full_input {
                "compiler input incomplete"
            } else {
                "no compiler verdict"
            };
            format!(
                "Validation unavailable. {reason} ({status}).\n{}{suffix}",
                log.trim_end()
            )
        }
    }
}

pub(crate) struct Reply {
    pub(crate) status: std::process::ExitStatus,
    pub(crate) full_input: bool,
    diagnostics: Vec<u8>,
    last_discarded: Option<u8>,
    pub(crate) stdout: Vec<u8>,
}

fn exchange(
    child: &mut Child,
    mut source: &[u8],
    deadline: Instant,
    output_limit: usize,
    cancelled: Option<&AtomicBool>,
) -> io::Result<Reply> {
    let mut input = child.stdin.take();
    let mut output = child.stderr.take().unwrap();
    nonblocking(input.as_ref().unwrap())?;
    nonblocking(&output)?;
    let mut frame_pipe = child.stdout.take();
    if let Some(pipe) = &frame_pipe {
        nonblocking(pipe)?;
    }
    let mut stdout = Vec::new();
    let mut raw = Vec::new();
    let mut last_discarded = None;
    let mut eof = false;
    let mut buf = [0; 8192];
    loop {
        check_cancellation(cancelled)?;
        if Instant::now() >= deadline {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "compiler timed out",
            ));
        }
        let mut progress = false;
        if source.is_empty() {
            input.take(); // EOF is the end of the document.
        } else if let Some(pipe) = &mut input {
            match pipe.write(source) {
                Ok(n) => {
                    source = &source[n..];
                    progress = n != 0;
                }
                Err(e) if e.kind() == io::ErrorKind::BrokenPipe => {
                    input.take();
                }
                Err(e)
                    if e.kind() == io::ErrorKind::WouldBlock
                        || e.kind() == io::ErrorKind::Interrupted =>
                {
                    ()
                }
                Err(e) => return Err(e),
            }
        }
        if !eof {
            match output.read(&mut buf) {
                Ok(0) => eof = true,
                Ok(n) => {
                    let keep = n.min(MAX_TRANSCRIPT - raw.len());
                    raw.extend_from_slice(&buf[..keep]);
                    if n != keep {
                        last_discarded = Some(buf[n - 1]);
                    }
                    progress = true; // Drain even after reaching the retention bound.
                }
                Err(e)
                    if e.kind() == io::ErrorKind::WouldBlock
                        || e.kind() == io::ErrorKind::Interrupted =>
                {
                    ()
                }
                Err(e) => return Err(e),
            }
        }
        if let Some(pipe) = &mut frame_pipe {
            match pipe.read(&mut buf) {
                Ok(0) => {
                    frame_pipe.take();
                }
                Ok(n) => {
                    if stdout.len() + n > output_limit {
                        return Err(io::Error::other("helper output exceeds the limit"));
                    }
                    stdout.extend_from_slice(&buf[..n]);
                    progress = true;
                }
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                    ) =>
                {
                    ()
                }
                Err(e) => return Err(e),
            }
        }
        // Do not reap until stderr reaches EOF; a stalled inherited pipe still
        // belongs to the process group and is subject to the same deadline.
        if eof
            && frame_pipe.is_none()
            && let Some(status) = child.try_wait()?
        {
            return Ok(Reply {
                status,
                full_input: source.is_empty(),
                diagnostics: raw,
                last_discarded,
                stdout,
            });
        }
        if !progress {
            thread::sleep(Duration::from_millis(4));
        }
    }
}

fn run(
    helper: &Path,
    source: &str,
    timeout: Duration,
    mode: &str,
    output_limit: usize,
) -> io::Result<Reply> {
    run_job(
        helper,
        &[mode],
        source,
        Instant::now() + timeout,
        output_limit,
        None,
    )
}

pub(crate) fn run_job(
    helper: &Path,
    args: &[&str],
    source: &str,
    deadline: Instant,
    output_limit: usize,
    cancelled: Option<&AtomicBool>,
) -> io::Result<Reply> {
    check_cancellation(cancelled)?;
    // The packaged helper supplies a private namespace and pinned Mesa. These
    // environment settings alone are NOT a sandbox for an unpackaged renderer.
    let mut child = Command::new(helper)
        .args(args)
        .env_clear()
        .env("LIBGL_ALWAYS_SOFTWARE", "1")
        .env("GALLIUM_DRIVER", "llvmpipe")
        .env("MESA_SHADER_CACHE_DISABLE", "true")
        .env("LP_NUM_THREADS", "1")
        .stdin(Stdio::piped())
        .stdout(if output_limit != 0 {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stderr(Stdio::piped())
        .process_group(0)
        .spawn()?;
    let result = exchange(
        &mut child,
        source.as_bytes(),
        deadline,
        output_limit,
        cancelled,
    );
    if result.is_err() {
        // Own group, not the wallpaper process. The leader has not been reaped.
        unsafe {
            libc::kill(-(child.id() as i32), libc::SIGKILL);
        }
        let _ = child.kill();
        child.wait()?;
    }
    result
}

pub fn validate(helper: &Path, source: &str) -> String {
    if source.len() > MAX_SOURCE {
        return "Source exceeds the 1 MiB validation limit.".into();
    }
    run(helper, source, TIMEOUT, "--validate-glsl", 0)
        .map(|r| verdict(r.status, r.full_input, &r.diagnostics, r.last_discarded))
        .unwrap_or_else(|e| format!("Validation unavailable: {e}."))
}

pub fn format(helper: &Path, source: &str) -> Result<String, String> {
    if source.len() > MAX_SOURCE {
        return Err("Source exceeds the 1 MiB formatting limit.".into());
    }
    let reply = run(helper, source, TIMEOUT, "--format-glsl", MAX_SOURCE)
        .map_err(|e| format!("Formatting unavailable: {e}."))?;
    if !reply.full_input || !reply.status.success() {
        let log = String::from_utf8_lossy(&reply.diagnostics);
        let first = log.lines().next().unwrap_or_default();
        let first = first.strip_prefix("/proc/self/fd/0:").unwrap_or(first);
        return Err(format!("Could not format GLSL. {first}").trim_end().into());
    }
    String::from_utf8(reply.stdout).map_err(|_| "Formatter returned invalid text.".into())
}

fn preview_frame(r: Reply) -> Result<Vec<u8>, String> {
    if r.full_input && r.status.code() == Some(2) && r.stdout.is_empty() {
        return Err(
            "Preview could not compile this shader. Open a copy and use Validate for details."
                .into(),
        );
    }
    if r.full_input
        && r.status.success()
        && let Some(pixels) = r.stdout.strip_prefix(PREVIEW_HEADER)
        && pixels.len() == PREVIEW_BYTES
        && pixels.chunks_exact(4).all(|p| p[3] == 255)
    {
        return Ok(pixels.to_vec());
    }
    Err("Preview unavailable: the renderer did not return a complete frame.".into())
}

pub fn preview(helper: &Path, request: &StillPreview) -> Result<Vec<u8>, String> {
    let cancelled = Some(&request.cancelled);
    check_cancellation(cancelled).map_err(|e| e.to_string())?;
    let source = crate::wire::read_library_source(request.as_path())
        .map_err(|e| format!("Cannot read the shader for preview: {e}."))?;
    preview_frame(
        run_job(
            helper,
            &["--preview-glsl"],
            &source,
            Instant::now() + PREVIEW_TIMEOUT,
            PREVIEW_HEADER.len() + PREVIEW_BYTES,
            cancelled,
        )
        .map_err(|e| {
            if e.kind() == io::ErrorKind::TimedOut {
                "Preview unavailable: rendering timed out.".into()
            } else {
                format!("Preview unavailable: {e}.")
            }
        })?,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::process::ExitStatusExt;
    use std::{fs, os::unix::fs::PermissionsExt};

    #[test]
    fn cancelled_still_preview_never_runs_if_queued_and_reaps_running_helper() {
        let tmp = tempfile::tempdir().unwrap();
        let helper = tmp.path().join("helper");
        let shader = tmp.path().join("source.glsl");
        let pid_file = tmp.path().join("pid");
        fs::write(&shader, "// fake source").unwrap();
        let python = Command::new("python3")
            .args(["-c", "import sys; print(sys.executable)"])
            .output()
            .unwrap();
        fs::write(
            &helper,
            format!(
                "#!{}\nimport os, pathlib, time\npathlib.Path(__file__).with_name('pid').write_text(str(os.getpid()))\ntime.sleep(60)\n",
                std::str::from_utf8(&python.stdout).unwrap().trim()
            ),
        )
        .unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        let cancelled = StillPreview::new(shader.clone());
        cancelled.cancel();
        assert!(
            preview(&helper, &cancelled)
                .unwrap_err()
                .contains("cancelled")
        );
        assert!(!pid_file.exists());

        let live = StillPreview::new(shader);
        thread::scope(|scope| {
            let job = scope.spawn(|| preview(&helper, &live));
            let deadline = Instant::now() + Duration::from_secs(5);
            let pid = loop {
                if let Ok(pid) = fs::read_to_string(&pid_file)
                    && !pid.is_empty()
                {
                    break pid;
                }
                assert!(Instant::now() < deadline, "preview helper did not start");
                thread::sleep(Duration::from_millis(10));
            };
            let process = Path::new("/proc").join(pid);
            assert!(process.exists());
            live.cancel();
            assert!(job.join().unwrap().unwrap_err().contains("cancelled"));
            assert!(!process.exists());
        });
    }

    #[test]
    fn preview_accepts_only_complete_opaque_frames_from_a_successful_helper() {
        let mut frame = PREVIEW_HEADER.to_vec();
        frame.extend_from_slice(&[0, 0, 0, 255].repeat(PREVIEW_BYTES / 4));
        let reply = |frame: Vec<u8>, full_input, code| Reply {
            status: std::process::ExitStatus::from_raw(code << 8),
            full_input,
            diagnostics: Vec::new(),
            last_discarded: None,
            stdout: frame,
        };
        assert_eq!(
            preview_frame(reply(frame.clone(), true, 0)).unwrap().len(),
            PREVIEW_BYTES
        );
        assert!(preview_frame(reply(frame.clone(), false, 0)).is_err());
        assert!(preview_frame(reply(frame.clone(), true, 3)).is_err());
        let mut extra = frame.clone();
        extra.push(0);
        assert!(preview_frame(reply(extra, true, 0)).is_err());
        frame.pop();
        assert!(preview_frame(reply(frame, true, 0)).is_err());
    }

    #[test]
    fn rejects_incomplete_or_mismatched_replies() {
        let header = &b"papertoy-validate/1: fixture\n"[..];
        let invalid = [header, b"error: fragment compile: syntax error\n"].concat();
        let status = |code| std::process::ExitStatus::from_raw(code << 8);
        assert!(verdict(status(0), true, header, None).starts_with("Valid GLSL on fixture."));
        assert!(verdict(status(2), true, &invalid, None).starts_with("Invalid GLSL."));
        for bad_header in [
            &b""[..],
            b"notice\npapertoy-validate/1: fixture\n",
            b"papertoy-validate/1: \n",
            b"papertoy-validate/1:    \n",
            b"papertoy-validate/1: fixture",
            b"papertoy-validate/1: x\0y\n",
            b"papertoy-validate/1: \xff\n",
            b"papertoy-validate/2: fixture\n",
        ] {
            for code in [0, 2] {
                let reply = if code == 2 {
                    [bad_header, b"error: program link: failure\n"].concat()
                } else {
                    bad_header.to_vec()
                };
                assert!(
                    verdict(status(code), true, &reply, None)
                        .starts_with("Validation unavailable.")
                );
            }
        }
        for (code, reply) in [
            (0, invalid.as_slice()),
            (2, header),
            (3, header),
            (4, header),
            (1, header),
        ] {
            assert!(
                verdict(status(code), true, reply, None).starts_with("Validation unavailable.")
            );
        }
        let missing_end = [header, b"error: program link: unfinished"].concat();
        assert!(
            verdict(status(2), true, &missing_end, None).starts_with("Validation unavailable.")
        );
        let mut retained = invalid;
        retained.resize(MAX_TRANSCRIPT, b'x');
        let incomplete = verdict(status(2), true, &retained, Some(b'x'));
        assert!(incomplete.starts_with("Validation unavailable."));
        assert!(incomplete.ends_with("[log truncated]") && incomplete.len() < MAX_TRANSCRIPT + 100);
    }

    #[test]
    fn closed_stdin_cannot_validate_or_invalidate_a_partial_document() {
        let source = vec![b'a'; MAX_SOURCE];
        for code in [0, 2] {
            let mut child = Command::new("python3").args(["-c",
                "import os,sys; os.close(0); rc=int(sys.argv[1]); os.write(2,b'papertoy-validate/1: fixture\\n'+(b'error: program link: synthetic\\n' if rc==2 else b'')); sys.exit(rc)",
                &code.to_string()]).stdin(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
            // Ensure the entire source cannot fit in the unread pipe.
            let fd = child.stdin.as_ref().unwrap().as_raw_fd();
            assert!(matches!(
                unsafe { libc::fcntl(fd, libc::F_SETPIPE_SZ, 4096) },
                1..=65536
            ));
            let r = exchange(&mut child, &source, Instant::now() + TIMEOUT, 0, None).unwrap();
            let result = verdict(r.status, r.full_input, &r.diagnostics, r.last_discarded);
            assert!(
                result.starts_with("Validation unavailable. compiler input incomplete"),
                "{result}"
            );
            assert!(result.contains("papertoy-validate/1: fixture"));
        }
    }

    #[test]
    fn drains_noisy_helper_while_feeding_full_document() {
        use std::{fs, os::unix::fs::PermissionsExt};
        let tmp = tempfile::tempdir().unwrap();
        let helper = tmp.path().join("noisy");
        let python = Command::new("python3")
            .args(["-c", "import sys; print(sys.executable)"])
            .output()
            .unwrap();
        fs::write(&helper, format!("#!{}\nimport os,sys\nos.write(1,b'o'*262144)\nos.write(2,b'papertoy-validate/1: test fixture\\nerror: fragment compile: '+b'e'*262144+b'\\n')\nsys.exit(2 if sys.stdin.buffer.read()==b'a'*1048576 else 3)\n", String::from_utf8(python.stdout).unwrap().trim())).unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        let result = validate(&helper, &"a".repeat(MAX_SOURCE));
        assert!(result.starts_with("Invalid GLSL."));
        assert!(result.ends_with("[log truncated]"));
        assert!(result.len() < MAX_TRANSCRIPT + 100);
    }
    #[test]
    fn map_only_editor_source_in_numbered_pass() {
        let marker = "\nEditor diagnostic (source 1 = editor line):\n";
        assert_eq!(editor_line("error: fragment compile: 1:9(2): bad"), None);
        assert_eq!(
            editor_line(&format!("{marker}error: fragment compile: 2:4(3): nope")),
            None
        );
        assert_eq!(
            editor_line(&format!("{marker}error: fragment compile: 1:4(3): bad")),
            Some(4)
        );
    }
    #[test]
    fn limit_before_launch() {
        assert!(validate(Path::new("/nonexistent"), &"a".repeat(MAX_SOURCE + 1)).contains("1 MiB"));
    }
    #[test]
    fn missing_compiler_is_not_invalid_glsl() {
        assert!(
            validate(Path::new("/nonexistent"), "shader").starts_with("Validation unavailable")
        );
    }
}
