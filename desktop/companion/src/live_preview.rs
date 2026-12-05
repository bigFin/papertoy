//! A single cancellable sandbox, driven by the latest visible Library choice.
use crate::settings::Settings;
use crate::validator::{PREVIEW_HEIGHT, PREVIEW_WIDTH, nonblocking};
use rune::AppHandle;
use std::{
    io::{self, Read, Write},
    os::{fd::AsRawFd, unix::process::CommandExt},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc::{Receiver, SyncSender, sync_channel},
    },
    time::{Duration, Instant},
};

const HEADER: &[u8] = b"papertoy-live/1 384 216 rgba8\n";
const FRAME: usize = PREVIEW_WIDTH as usize * PREVIEW_HEIGHT as usize * 4;
const FRAME_TIMEOUT: Duration = Duration::from_secs(8);
const CANCEL_POLL_MS: i32 = 8;
const EDIT_DEBOUNCE: Duration = Duration::from_millis(300);

#[derive(PartialEq, Eq)]
pub enum Document {
    Library(PathBuf),
    New,
}

// One Arc per generation, distinct from the document whose frame can be kept.
pub struct Generation {
    pub document: Document,
    source: Option<Arc<str>>,
    ready_at: Instant,
}

type Desired = Arc<Mutex<Option<Arc<Generation>>>>;
type Update = (Arc<Generation>, Result<Vec<u8>, String>);

pub struct Control {
    desired: Desired,
    wake: SyncSender<()>,
}

impl Control {
    pub(super) fn channel() -> (Self, Receiver<()>) {
        let (wake, rx) = sync_channel(1);
        (
            Self {
                desired: Default::default(),
                wake,
            },
            rx,
        )
    }

    pub fn set(&self, target: Option<(Document, Option<&str>)>) -> Option<Arc<Generation>> {
        let mut desired = self.desired.lock().unwrap();
        let active = desired
            .as_deref()
            .map(|g| (&g.document, g.source.as_deref()));
        let incoming = target
            .as_ref()
            .map(|(document, source)| (document, *source));
        if active != incoming {
            *desired = target.map(|(document, source)| {
                Arc::new(Generation {
                    document,
                    source: source.map(Arc::from),
                    ready_at: Instant::now()
                        + if source.is_some() {
                            EDIT_DEBOUNCE
                        } else {
                            Duration::ZERO
                        },
                })
            });
            self.wake();
        }
        desired.clone()
    }

    pub fn wake(&self) {
        let _ = self.wake.try_send(());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::PermissionsExt};

    #[test]
    fn preview_worker_uses_latest_editor_bytes_instead_of_the_file() {
        let dir = tempfile::tempdir().unwrap();
        let helper = dir.path().join("helper");
        let path = dir.path().join("Original.glsl");
        let good = "void mainImage(out vec4 c, in vec2 p) { c = vec4(1.0); }\n";
        fs::write(&path, "original on disk").unwrap();
        fs::write(dir.path().join("expected"), good).unwrap();
        let pixels = vec![255; FRAME];
        fs::write(
            dir.path().join("frame"),
            [HEADER, pixels.as_slice()].concat(),
        )
        .unwrap();
        // Stand in for the renderer: reject malformed input and only emit a
        // frame if stdin contains the exact valid edit (including its newline).
        let python = Command::new("python3")
            .args(["-c", "import sys; print(sys.executable)"])
            .output()
            .unwrap();
        fs::write(
            &helper,
            format!(
                "#!{}\n{}",
                std::str::from_utf8(&python.stdout).unwrap().trim(),
                "import pathlib, sys
root = pathlib.Path(__file__).parent
if sys.stdin.buffer.read() != (root / 'expected').read_bytes():
    sys.exit(1)
sys.stdout.buffer.write((root / 'frame').read_bytes())
"
            ),
        )
        .unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        let (control, _rx) = Control::channel();
        let set = |source| {
            control
                .set(Some((Document::Library(path.clone()), Some(source))))
                .unwrap()
        };
        let broken = set("void mainImage(");
        assert!(stream(&helper, &broken, || true, |_| panic!("unexpected frame")).is_err());

        let arrived = Instant::now();
        let valid = set(good);
        assert!(!Arc::ptr_eq(&broken, &valid));
        assert!(valid.ready_at >= arrived + EDIT_DEBOUNCE);
        assert!(Arc::ptr_eq(&valid, &set(good)));
        let frame = std::cell::RefCell::new(None);
        stream(
            &helper,
            &valid,
            || frame.borrow().is_none(),
            |bytes| *frame.borrow_mut() = Some(bytes),
        )
        .unwrap();
        assert_eq!(frame.into_inner(), Some(pixels));
        assert_eq!(fs::read_to_string(path).unwrap(), "original on disk");
    }
}

struct Sandbox(Child);

impl Drop for Sandbox {
    fn drop(&mut self) {
        // We have not reaped the group leader. Bubblewrap also kills the
        // sandbox when its parent dies, even across its own session boundary.
        unsafe { libc::kill(-(self.0.id() as i32), libc::SIGKILL) };
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn stream(
    helper: &Path,
    generation: &Generation,
    mut waiting: impl FnMut() -> bool,
    mut frame_ready: impl FnMut(Vec<u8>),
) -> Result<(), String> {
    let disk_source;
    let source: &str = if let Some(source) = &generation.source {
        source
    } else if let Document::Library(path) = &generation.document {
        disk_source = crate::wire::read_library_source(path)
            .map_err(|e| format!("Cannot read shader for preview: {e}."))?;
        &disk_source
    } else {
        return Err("No source for live preview.".into());
    };
    if source.len() > crate::validator::MAX_SOURCE {
        return Err("Source exceeds the 1 MiB live preview limit.".into());
    }
    if !waiting() {
        return Ok(());
    }
    let mut child = Sandbox(
        Command::new(helper)
            .arg("--preview-live-auto-glsl")
            .env_clear()
            .process_group(0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("Cannot start live preview: {e}."))?,
    );
    let mut input = child.0.stdin.take();
    let mut output = child.0.stdout.take().unwrap();
    let mut source = source.as_bytes();
    let io_error = |e: io::Error| format!("Live preview stopped: {e}.");
    nonblocking(input.as_ref().unwrap()).map_err(io_error)?;
    nonblocking(&output).map_err(io_error)?;
    let mut banner = [0; HEADER.len()];
    let mut header_read = 0;
    let mut frame = vec![0; FRAME];
    let mut frame_read = 0;
    let mut deadline = Instant::now() + FRAME_TIMEOUT;
    let retryable = |e: &io::Error| {
        matches!(
            e.kind(),
            io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
        )
    };
    while waiting() {
        if Instant::now() >= deadline {
            return Err("Live preview timed out. Try a still or a simpler shader.".into());
        }
        if source.is_empty() {
            input.take();
        } else if let Some(pipe) = &mut input {
            match pipe.write(source) {
                Ok(n) => source = &source[n..],
                Err(e) if retryable(&e) => (),
                Err(e) if e.kind() == io::ErrorKind::BrokenPipe => {
                    input.take();
                }
                Err(e) => return Err(io_error(e)),
            }
        }
        let (buffer, used) = if header_read < HEADER.len() {
            (banner.as_mut_slice(), &mut header_read)
        } else {
            (frame.as_mut_slice(), &mut frame_read)
        };
        match output.read(&mut buffer[*used..]) {
            Ok(0) => {
                return Err(if header_read == 0 {
                    "Could not render a live preview. Use Validate in the editor for GLSL details."
                } else {
                    "Live preview stopped before receiving another frame."
                }
                .into());
            }
            Ok(n) => {
                *used += n;
                if header_read == HEADER.len() && banner.as_slice() != HEADER {
                    return Err("Live preview returned an unexpected format.".into());
                }
                if frame_read == FRAME {
                    if !source.is_empty() || frame.chunks_exact(4).any(|p| p[3] != 255) {
                        return Err("Live preview returned an invalid frame.".into());
                    }
                    frame_ready(std::mem::replace(&mut frame, vec![0; FRAME]));
                    frame_read = 0;
                    // A trickle of partial bytes does not extend the watchdog.
                    deadline = Instant::now() + FRAME_TIMEOUT;
                }
            }
            Err(e) if retryable(&e) => {
                if source.is_empty() {
                    input.take(); // The helper needs EOF before compilation.
                }
                let mut fds = [
                    libc::pollfd {
                        fd: output.as_raw_fd(),
                        events: libc::POLLIN,
                        revents: 0,
                    },
                    libc::pollfd {
                        fd: input.as_ref().map_or(-1, AsRawFd::as_raw_fd),
                        events: libc::POLLOUT,
                        revents: 0,
                    },
                ];
                // A frame is larger than the pipe. Wake as soon as the next
                // batch arrives, but still check for cancellation on idle pipes.
                let result =
                    unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as _, CANCEL_POLL_MS) };
                if result < 0 {
                    let error = io::Error::last_os_error();
                    if !retryable(&error) {
                        return Err(io_error(error));
                    }
                }
            }
            Err(e) => return Err(io_error(e)),
        }
    }
    Ok(())
}

pub fn new(
    helper: PathBuf,
    ui: AppHandle<Settings>,
    stop: Arc<AtomicBool>,
) -> io::Result<(Control, std::thread::JoinHandle<()>)> {
    let (control, rx) = Control::channel();
    let desired = control.desired.clone();
    let worker = std::thread::Builder::new()
        .name("papertoy-live-preview".into())
        .spawn(move || run(&helper, &ui, &stop, &desired, rx))?;
    Ok((control, worker))
}

fn run(
    helper: &Path,
    ui: &AppHandle<Settings>,
    stop: &AtomicBool,
    desired: &Desired,
    wake: Receiver<()>,
) {
    let slot: Arc<Mutex<Option<Update>>> = Default::default();
    let mut last: Option<Arc<Generation>> = None;
    while !stop.load(Ordering::Acquire) {
        let next = desired.lock().unwrap().clone();
        let Some(next) = next else {
            last = None;
            let _ = wake.recv_timeout(Duration::from_millis(100));
            continue;
        };
        if last.as_ref().is_some_and(|p| Arc::ptr_eq(p, &next)) {
            let _ = wake.recv_timeout(Duration::from_millis(100));
            continue;
        }
        if let Some(delay) = next.ready_at.checked_duration_since(Instant::now())
            && !delay.is_zero()
        {
            // Any edit replaces the pending generation immediately, cancelling
            // the old stream and restarting the quiet period for the new bytes.
            let _ = wake.recv_timeout(delay.min(Duration::from_millis(100)));
            continue;
        }
        last = Some(next.clone());
        let current = || {
            !stop.load(Ordering::Acquire)
                && desired
                    .lock()
                    .unwrap()
                    .as_ref()
                    .is_some_and(|p| Arc::ptr_eq(p, &next))
        };
        let publish = |result| {
            if current()
                && slot
                    .lock()
                    .unwrap()
                    .replace((next.clone(), result))
                    .is_none()
            {
                let slot = slot.clone();
                ui.update_if(move |s, _| {
                    let next = slot.lock().unwrap().take();
                    next.is_some_and(|(generation, result)| s.live_frame(generation, result))
                });
            }
        };
        if !current() {
            continue;
        }
        if let Err(error) = stream(helper, &next, current, |frame| publish(Ok(frame))) {
            publish(Err(error));
        }
    }
}
