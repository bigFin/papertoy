//! UI and job ownership for an explicit lock-screen still export.
use crate::{controller::private_dir, lock_still, settings::Settings, wire::read_library_source};
use rune::{El, LiveRegion, TextEdit, col, row, text};
use rune_kit::{Button, ButtonVariant, Kit, TextInput};
use std::{
    io,
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc::{SyncSender, TrySendError},
    },
};

const FILENAME: &str = "lock-screen.png";
pub const DEFAULT_SIZE: [u32; 2] = [1920, 1080];

pub struct Request {
    source: PathBuf,
    size: lock_still::Size,
    pub cancelled: Arc<AtomicBool>,
}

pub struct Export {
    pub size: TextEdit,
    pub sender: Option<SyncSender<Request>>,
    pub notice: String,
    pending: Option<Arc<AtomicBool>>,
}

impl Default for Export {
    fn default() -> Self {
        Self {
            size: TextEdit::new(format_size(DEFAULT_SIZE)),
            sender: None,
            notice: String::new(),
            pending: None,
        }
    }
}

pub fn format_size([width, height]: [u32; 2]) -> String {
    format!("{width}x{height}")
}

pub fn parse_size(text: &str) -> io::Result<lock_still::Size> {
    let error =
        || io::Error::other("Enter the lock-screen size as width x height, such as 1920x1080.");
    let (w, h) = text.split_once('x').ok_or_else(error)?;
    let number = |v: &str| {
        let v = v.trim();
        if !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()) {
            return v.parse::<u32>().map_err(|_| error());
        }
        Err(error())
    };
    let size = lock_still::Size {
        width: number(w)?,
        height: number(h)?,
    };
    size.validate()?;
    Ok(size)
}

impl Export {
    fn start(&mut self, source: PathBuf) {
        let Some(sender) = &self.sender else { return };
        if self.pending.is_some() {
            return;
        }
        let size = match parse_size(&self.size.text) {
            Ok(size) => size,
            Err(err) => {
                self.notice = err.to_string();
                return;
            }
        };
        let cancelled = Arc::new(AtomicBool::new(false));
        match sender.try_send(Request {
            source,
            size,
            cancelled: cancelled.clone(),
        }) {
            Ok(()) => {
                self.pending = Some(cancelled);
                self.notice = "Rendering a silent lock-screen still…".into();
            }
            Err(TrySendError::Full(_)) => self.notice = "An export is already running.".into(),
            Err(TrySendError::Disconnected(_)) => {
                self.notice = "The still export worker is unavailable.".into()
            }
        }
    }

    pub fn cancel(&mut self) {
        if let Some(cancelled) = &self.pending {
            cancelled.store(true, Ordering::Release);
            self.notice = "Cancelling the still export…".into();
        }
    }

    pub fn finish(&mut self, token: &Arc<AtomicBool>, result: io::Result<PathBuf>) {
        if !self.pending.as_ref().is_some_and(|p| Arc::ptr_eq(p, token)) {
            return;
        }
        self.pending = None;
        self.notice = match result {
            Ok(path) => format!(
                "Exported {}. Your screen locker hasn’t changed.",
                path.display()
            ),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {
                "Still export cancelled.".into()
            }
            Err(error) => {
                format!("Could not export still: {error}. The previous image is unchanged.")
            }
        };
    }
}

pub fn run(helper: &Path, profile: &Path, request: &Request) -> io::Result<PathBuf> {
    if request.cancelled.load(Ordering::Acquire) {
        return Err(io::ErrorKind::Interrupted.into());
    }
    let source = read_library_source(&request.source)?;
    private_dir(profile)?;
    let path = profile.join(FILENAME);
    match path.symlink_metadata() {
        Ok(meta) if !meta.is_file() => {
            return Err(io::Error::other("export destination is not a regular file"));
        }
        Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
        _ => {}
    }
    lock_still::export_png(helper, &source, request.size, &path, &request.cancelled)?;
    Ok(path)
}

pub fn settings(s: &Settings, k: &Kit) -> El {
    col()
        .w_full()
        .gap(6.)
        .child(
            text("Lock screen")
                .role("heading")
                .font(k.ty.body_medium)
                .color(k.c.text_base),
        )
        .child(
            text("Exports a still image only. PaperToy doesn’t run when you lock.")
                .wrap()
                .font(k.ty.ui)
                .color(k.c.text_muted),
        )
        .child(
            TextInput::new(&s.lock_export.size)
                .label("Lock-screen still width x height")
                .placeholder("1920x1080")
                .width(Some(135.))
                .on_edit(|s: &mut Settings| &mut s.lock_export.size)
                .build(k)
                .key("lock-still-size"),
        )
        .child(
            text("Choose a shader in Library to export its still.")
                .wrap()
                .font(k.ty.ui)
                .color(k.c.text_muted),
        )
}

pub fn library(s: &Settings, k: &Kit) -> El {
    let export = &s.lock_export;
    let button = if export.pending.is_some() {
        Button::new("Cancel still export").on_press(|s: &mut Settings| s.lock_export.cancel())
    } else {
        Button::new("Export lock-screen still")
            .disabled(s.available().is_none() || export.sender.is_none())
            .on_press(|s: &mut Settings| {
                if s.editor.open && s.editor.dirty() {
                    s.lock_export.notice = "Save a copy and select it, or discard your edits before exporting a still.".into();
                } else if let Some(source) = s.available().cloned() {
                    s.lock_export.start(source);
                }
            })
    };
    let button = button
        .variant(ButtonVariant::GhostMuted)
        .build(k)
        .key("lock-still-export")
        .press_on_return();
    col()
        .gap(4.)
        .child(row().child(button))
        .children((!export.notice.is_empty()).then(|| {
            text(&export.notice)
                .wrap()
                .font(k.ty.ui)
                .color(k.c.text_muted)
                .live_region(LiveRegion::Polite)
                .key("lock-still-status")
        }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn size_is_independent_and_bounded() {
        let d = Export::default();
        assert_eq!(d.size.text, "1920x1080");
        let size = parse_size("3840 x 2160").unwrap();
        assert_eq!([size.width, size.height], [3840, 2160]);
        for text in ["0x1", "+5x6", "4097x1", "4096x4096", "50x60x70"] {
            assert!(parse_size(text).is_err(), "{text}");
        }
    }
}
