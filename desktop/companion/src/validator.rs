//! One-shot compiler protocol, independent of wallpaper transactions.
use std::{
    io::{self, Read, Write},
    os::{fd::AsRawFd, unix::process::CommandExt},
    path::Path,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

pub const MAX_SOURCE: usize = 1024 * 1024;
const MAX_TRANSCRIPT: usize = 20 * 1024;
const TIMEOUT: Duration = Duration::from_secs(4);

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

fn nonblocking(pipe: &impl AsRawFd) -> io::Result<()> {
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

fn exchange(child: &mut Child, mut source: &[u8], deadline: Instant) -> io::Result<String> {
    let mut input = child.stdin.take();
    let mut output = child.stderr.take().unwrap();
    nonblocking(input.as_ref().unwrap())?;
    nonblocking(&output)?;
    let mut raw = Vec::new();
    let mut last_discarded = None;
    let mut eof = false;
    let mut buf = [0; 8192];
    loop {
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
        // Do not reap until stderr reaches EOF; a stalled inherited pipe still
        // belongs to the process group and is subject to the same deadline.
        if eof && let Some(status) = child.try_wait()? {
            return Ok(verdict(status, source.is_empty(), &raw, last_discarded));
        }
        if !progress {
            thread::sleep(Duration::from_millis(4));
        }
    }
}

fn run(helper: &Path, source: &str, timeout: Duration) -> io::Result<String> {
    if source.len() > MAX_SOURCE {
        return Ok("Source exceeds the 1 MiB validation limit.".into());
    }
    let deadline = Instant::now() + timeout;
    // The packaged helper supplies a private namespace and pinned Mesa. These
    // environment settings alone are NOT a sandbox for an unpackaged renderer.
    let mut child = Command::new(helper)
        .arg("--validate-glsl")
        .env_clear()
        .env("LIBGL_ALWAYS_SOFTWARE", "1")
        .env("GALLIUM_DRIVER", "llvmpipe")
        .env("MESA_SHADER_CACHE_DISABLE", "true")
        .env("LP_NUM_THREADS", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .process_group(0)
        .spawn()?;
    let result = exchange(&mut child, source.as_bytes(), deadline);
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
    run(helper, source, TIMEOUT).unwrap_or_else(|e| format!("Validation unavailable: {e}."))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::process::ExitStatusExt;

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
            let result = exchange(&mut child, &source, Instant::now() + TIMEOUT).unwrap();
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
