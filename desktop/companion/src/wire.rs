//! Private v1 control pipes, owned solely by the transaction worker. See tests/managed-apply.py.
use papertoy_profile_store::{
    AudioMode, ConfirmedProfile, DisplayTarget, MAX_IDENTIFIER_BYTES, RenderPreferences,
};
use std::fs::OpenOptions;
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};
use std::time::{Duration, Instant};

const TIMEOUT: Duration = Duration::from_secs(8);
const LOG_BYTES: usize = 4096;
pub const READY: u8 = 0x80;
pub const SWAPPED: u8 = 0x81;
pub const FINALIZED: u8 = 0x82;
pub const ROLLED_BACK: u8 = 0x83;
pub const WAITING: u8 = 0x95;
pub const OUTPUT_LOST: u8 = 0x96;

pub fn valid_output(s: &str) -> bool {
    !s.is_empty()
        && s.trim() == s
        && s.len() <= MAX_IDENTIFIER_BYTES
        && !s.starts_with('-')
        && !s.contains([',', '='])
        && !s.chars().any(char::is_control)
}
fn display_args(output: &DisplayTarget, render: RenderPreferences) -> io::Result<Vec<String>> {
    render.validate().map_err(io::Error::other)?;
    let mut args = match output {
        DisplayTarget::Named(name) if valid_output(name) => vec!["--output".into(), name.clone()],
        DisplayTarget::Named(_) => {
            return Err(io::Error::other("Expected one literal output name."));
        }
        DisplayTarget::All => vec!["--all-displays".into()],
    };
    if let Some([w, h]) = render.resolution {
        args.extend(["--resolution".into(), format!("{w}x{h}")]);
    }
    if let Some(fps) = render.fps_cap {
        args.extend(["--frame-rate".into(), fps.to_string()]);
    }
    Ok(args)
}
fn nonblocking(fd: i32) -> io::Result<()> {
    // SAFETY: the caller owns the live pipe fd throughout both calls.
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFL);
        if flags == -1 || libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) == -1 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}
fn transfer(
    deadline: Instant,
    stop: &AtomicBool,
    quiet_current: &mut dyn FnMut() -> io::Result<()>,
    n: usize,
    mut step: impl FnMut(usize) -> io::Result<usize>,
) -> io::Result<()> {
    let mut done = 0;
    while done < n {
        quiet_current()?;
        if stop.load(Ordering::Acquire) {
            return Err(io::Error::other("quitting"));
        }
        if Instant::now() >= deadline {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "renderer request timed out",
            ));
        }
        match step(done) {
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "renderer closed control pipe",
                ));
            }
            Ok(m) => done += m,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(5))
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => (),
            Err(e) => return Err(e),
        }
    }
    Ok(())
}
fn header(op: u8, id: u64, len: u32) -> [u8; 16] {
    let mut h = *b"PT\x01\0\0\0\0\0\0\0\0\0\0\0\0\0";
    h[3] = op;
    h[4..12].copy_from_slice(&id.to_be_bytes());
    h[12..].copy_from_slice(&len.to_be_bytes());
    h
}
pub struct Renderer {
    pub brightness: u8,
    pub output: DisplayTarget,
    pub render: RenderPreferences,
    pub overrides: papertoy_profile_store::OutputOverrides,
    pub audio: AudioMode,
    pub recipe: papertoy_profile_store::AudioRecipe,
    child: Child,
    tx: Option<ChildStdin>,
    rx: ChildStdout,
    log: Arc<Mutex<Vec<u8>>>,
    stop: Arc<AtomicBool>,
}
impl Renderer {
    pub fn start(
        bin: &Path,
        runtime: &Path,
        source: &ConfirmedProfile,
        stop: Arc<AtomicBool>,
        quiet_current: &mut dyn FnMut() -> io::Result<()>,
    ) -> io::Result<(Self, u8)> {
        let mut args = display_args(&source.selected_output, source.render)?;
        if source.selected_output == DisplayTarget::All {
            for (name, prefs) in &source.overrides {
                let size = prefs
                    .resolution
                    .map_or_else(String::new, |[w, h]| format!("{w}x{h}"));
                let cap = prefs.fps_cap.map_or_else(String::new, |f| f.to_string());
                args.extend(["--render-override".into(), format!("{size}:{cap}:{name}")]);
            }
        }
        // The child needs a filename only for startup. Never reopen the provenance path.
        let mut file = tempfile::Builder::new()
            .suffix(".glsl")
            .tempfile_in(runtime)?;
        file.write_all(source.shader_source.as_bytes())?;
        let mut cmd = Command::new(bin);
        let audio = match source.audio {
            AudioMode::Off => "--no-audio",
            AudioMode::SystemPlayback => "--audio-reactive",
        };
        match source.selected_output {
            DisplayTarget::Named(_) => cmd.arg(audio).args(args), // preserve named argv order
            DisplayTarget::All => cmd.args(args).arg(audio),
        };
        if source.recipe == papertoy_profile_store::AudioRecipe::SoftGlow {
            cmd.args(["--audio-recipe", "soft-glow"]);
        }
        if source.brightness != papertoy_profile_store::FULL_BRIGHTNESS {
            cmd.arg("--brightness").arg(source.brightness.to_string());
        }
        cmd.arg(file.path())
            .process_group(0)
            .env("PAPERTOY_MANAGED", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let parent = std::process::id();
        // SAFETY: only async-signal-safe syscalls between fork and exec. Linux ties
        // PDEATHSIG to this spawning thread; that worker lives as long as its child.
        unsafe {
            cmd.pre_exec(move || {
                if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL) == -1 {
                    return Err(io::Error::last_os_error());
                }
                if libc::getppid() as u32 != parent {
                    return Err(io::Error::from_raw_os_error(libc::ESRCH));
                }
                Ok(())
            });
        }
        quiet_current()?;
        let mut child = cmd.spawn()?;
        let tx = child.stdin.take().unwrap();
        let rx = child.stdout.take().unwrap();
        let mut err = child.stderr.take().unwrap();
        let mut r = Self {
            brightness: source.brightness,
            output: source.selected_output.clone(),
            render: source.render,
            overrides: source.overrides.clone(),
            audio: source.audio,
            recipe: source.recipe,
            child,
            tx: Some(tx),
            rx,
            log: Default::default(),
            stop,
        };
        nonblocking(r.tx.as_ref().unwrap().as_raw_fd())?;
        nonblocking(r.rx.as_raw_fd())?;
        let log = r.log.clone();
        let (drained, stderr_eof) = std::sync::mpsc::sync_channel(1);
        std::thread::Builder::new()
            .name("renderer-stderr".into())
            .spawn(move || {
                let mut b = [0; 1024];
                while let Ok(n) = err.read(&mut b) {
                    if n == 0 {
                        break;
                    }
                    let mut tail = log.lock().unwrap();
                    let remove = (tail.len() + n).saturating_sub(LOG_BYTES);
                    tail.drain(..remove);
                    tail.extend_from_slice(&b[..n]);
                }
                let _ = drained.send(());
            })?;
        let op = r
            .receive(0, Instant::now() + TIMEOUT, quiet_current)
            .map_err(|e| {
                // stdout EOF and stderr consumption race on separate threads. Only
                // wait on failure and bound it for a helper inheriting the pipe.
                let _ = stderr_eof.recv_timeout(Duration::from_millis(150));
                let reason = r.detail();
                if reason == "error: NoWlrLayerShellV1" {
                    io::Error::other("This Wayland compositor does not support wallpaper layer-shell (zwlr_layer_shell_v1). Use a layer-shell session such as Sway")
                } else {
                    io::Error::other(format!("{e}. {reason}"))
                }
            })?;
        Ok((r, op))
    }
    pub fn detail(&self) -> String {
        String::from_utf8_lossy(&self.log.lock().unwrap())
            .lines()
            .rev()
            .find(|s| s.chars().any(|c| !c.is_control() && !c.is_whitespace()))
            .unwrap_or("")
            .chars()
            .filter(|c| !c.is_control())
            .take(220)
            .collect()
    }
    fn receive(
        &mut self,
        id: u64,
        deadline: Instant,
        quiet_current: &mut dyn FnMut() -> io::Result<()>,
    ) -> io::Result<u8> {
        let mut h = [0; 16];
        transfer(deadline, &self.stop, quiet_current, h.len(), |n| {
            self.rx.read(&mut h[n..])
        })?;
        if h == header(OUTPUT_LOST, 0, 0) || (id == 0 && h == header(WAITING, 0, 0)) {
            self.wait_absent(quiet_current)?;
            return Ok(h[3]);
        }
        if matches!(h[3], WAITING | OUTPUT_LOST) || h != header(h[3], id, 0) {
            return Err(io::Error::other("invalid or stale renderer reply"));
        }
        // Pipes can still deliver a complete, matching reply after their owner
        // dies. Never use that reply as permission to save/report a live trial.
        if let Err(e) = self.check_alive() {
            return if self.poll_output_lost(quiet_current)? {
                Ok(OUTPUT_LOST)
            } else {
                Err(e)
            };
        }
        Ok(h[3])
    }
    pub fn request(
        &mut self,
        op: u8,
        id: u64,
        bytes: &[u8],
        quiet_current: &mut dyn FnMut() -> io::Result<()>,
    ) -> io::Result<u8> {
        let deadline = Instant::now() + TIMEOUT;
        for part in [&header(op, id, bytes.len() as u32)[..], bytes] {
            if let Err(e) = transfer(deadline, &self.stop, quiet_current, part.len(), |n| {
                self.tx.as_mut().unwrap().write(&part[n..])
            }) {
                // Output loss can race writing even the request header. A
                // broken pipe alone is not evidence that the output went away.
                if e.kind() == io::ErrorKind::BrokenPipe && self.poll_output_lost(quiet_current)? {
                    return Ok(OUTPUT_LOST);
                }
                return Err(e);
            }
        }
        self.receive(id, deadline, quiet_current)
    }
    /// Observe, but do not reap. The child's PID reserves our private process
    /// group ID until Drop has stopped any remaining recorder/helper in it.
    fn exit_info(&self) -> io::Result<Option<libc::siginfo_t>> {
        // SAFETY: valid initialized storage; only inspect SIGCHLD fields when
        // waitid reports a terminated child. This worker is its only waiter.
        unsafe {
            let mut info: libc::siginfo_t = std::mem::zeroed();
            loop {
                if libc::waitid(
                    libc::P_PID,
                    self.child.id(),
                    &mut info,
                    libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
                ) == 0
                {
                    return Ok((info.si_pid() != 0).then_some(info));
                }
                let e = io::Error::last_os_error();
                if e.kind() != io::ErrorKind::Interrupted {
                    return Err(e);
                }
            }
        }
    }
    fn check_alive(&self) -> io::Result<()> {
        if let Some(info) = self.exit_info()? {
            // SAFETY: waitid returned a terminated child (see exit_info).
            return Err(io::Error::other(format!(
                "renderer exited (status {})",
                unsafe { info.si_status() }
            )));
        }
        Ok(())
    }
    pub fn poll_output_lost(
        &mut self,
        quiet_current: &mut dyn FnMut() -> io::Result<()>,
    ) -> io::Result<bool> {
        // Sample exit before reading, but give the child's still-buffered
        // terminal record precedence. Zig sends each header in one atomic write.
        let alive = self.check_alive();
        let mut b = [0; 16];
        match self.rx.read(&mut b) {
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => alive.map(|()| false),
            Ok(16) if b == header(OUTPUT_LOST, 0, 0) => {
                self.wait_absent(quiet_current).map(|()| true)
            }
            Ok(0) => alive.and(Err(io::Error::other("renderer closed control pipe"))),
            Ok(_) => Err(io::Error::other("unsolicited renderer reply")),
            Err(e) => Err(e),
        }
    }
    fn wait_absent(&mut self, quiet_current: &mut dyn FnMut() -> io::Result<()>) -> io::Result<()> {
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            quiet_current()?;
            if let Some(info) = self.exit_info()? {
                // SAFETY: waitid returned a terminated child (see exit_info).
                let code = unsafe { info.si_status() };
                return if info.si_code == libc::CLD_EXITED && code == 3 {
                    Ok(())
                } else {
                    Err(io::Error::other(format!(
                        "unexpected absent-target exit {code}"
                    )))
                };
            }
            if Instant::now() >= deadline || self.stop.load(Ordering::Acquire) {
                return Err(io::Error::other("missing absent-target exit"));
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}
impl Drop for Renderer {
    fn drop(&mut self) {
        // EOF lets an active renderer tear down and reap its recorder first.
        // Bound that courtesy period: a wedged helper/renderer must not keep
        // capturing after Quit, an audio-mode change, or a failed Apply.
        self.tx.take();
        if self.audio == AudioMode::SystemPlayback {
            let deadline = Instant::now() + Duration::from_millis(300);
            while Instant::now() < deadline && matches!(self.exit_info(), Ok(None)) {
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        // SAFETY: process_group(0) created this group; the leader has not been
        // reaped. Never look up, adopt or signal a user-started renderer.
        unsafe {
            libc::kill(-(self.child.id() as i32), libc::SIGKILL);
        }
        let _ = self.child.wait();
    }
}

/// Refuse FIFOs/devices before reading, and put an upper bound on growth during the read.
pub fn read_source(path: &Path) -> io::Result<String> {
    read_source_with_flags(path, 0)
}

/// For files discovered as regular catalog entries, reject a later symlink.
pub fn read_library_source(path: &Path) -> io::Result<String> {
    read_source_with_flags(path, libc::O_NOFOLLOW)
}

fn read_source_with_flags(path: &Path, flags: libc::c_int) -> io::Result<String> {
    use papertoy_profile_store::MAX_SHADER_SOURCE_BYTES as MAX;
    use std::os::unix::fs::OpenOptionsExt;
    let f = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOCTTY | flags)
        .open(path)?;
    if !f.metadata()?.is_file() {
        return Err(io::Error::other("not a regular file"));
    }
    let mut bytes = Vec::new();
    f.take(MAX as u64 + 1).read_to_end(&mut bytes)?;
    if bytes.is_empty() || bytes.len() > MAX || bytes.contains(&0) {
        return Err(io::Error::other(
            "expected 1..1048576 bytes of plain GLSL without NUL",
        ));
    }
    String::from_utf8(bytes).map_err(io::Error::other)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn independent_overrides_are_single_argv_values_for_one_literal_output() {
        let display_args =
            |name: &str, prefs| super::display_args(&DisplayTarget::Named(name.into()), prefs);
        let default = RenderPreferences::default();
        assert_eq!(display_args("DP-1", default).unwrap(), ["--output", "DP-1"]);
        assert_eq!(
            display_args(
                "Monitor A",
                RenderPreferences {
                    fps_cap: Some(24),
                    ..default
                }
            )
            .unwrap(),
            ["--output", "Monitor A", "--frame-rate", "24"]
        );
        assert_eq!(
            display_args(
                "DP-2",
                RenderPreferences {
                    resolution: Some([1, 8]),
                    ..default
                }
            )
            .unwrap(),
            ["--output", "DP-2", "--resolution", "1x8"]
        );
        for output in [" DP-2", "DP-2 ", "", "--demo", "id=DP-1", "A,B", "A\nB"] {
            assert!(display_args(output, default).is_err());
        }
        assert!(
            display_args(
                "DP-1",
                RenderPreferences {
                    fps_cap: Some(0),
                    ..default
                }
            )
            .is_err()
        );
    }
}
