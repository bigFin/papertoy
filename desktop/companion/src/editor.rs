//! A new document is not a wallpaper draft. Only Save touches the library.
use crate::live_preview::Document;
use crate::settings::Settings;
use rune::tok::{space, type_};
use rune::{El, LiveRegion, TextEdit, Tx, col, row, text};
use rune_kit::{Button, ButtonVariant, CodeEditor, ControlSize, Kit, TextInput};
use std::{
    fs,
    io::{self, Write},
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Arc,
};

const TEMPLATE: &str = include_str!("new-shader.glsl");
const NAME_HELP: &str = "Use 1–80 characters: A–Z, a–z, digits, spaces, hyphens or underscores. Start with a letter or digit. No trailing space or .glsl extension.";

#[derive(Clone)]
enum Leave {
    Library,
    Quit,
    Select(PathBuf),
}

pub struct Editor {
    pub open: bool,
    name: TextEdit,
    source: TextEdit,
    copy_source: Option<Arc<str>>,
    copy_path: Option<Arc<PathBuf>>,
    // A new shader has no library path. Let it preview in the selection
    // context it was opened in, without overriding a later pick.
    new_selection: Option<PathBuf>,
    leave: Option<Leave>,
    notice: String,
    request: Option<Arc<str>>,
    validation: String,
}
impl Default for Editor {
    fn default() -> Self {
        Self {
            open: false,
            name: TextEdit::new(""),
            source: TextEdit::new(TEMPLATE),
            copy_source: None,
            copy_path: None,
            new_selection: None,
            leave: None,
            notice: String::new(),
            request: None,
            validation: String::new(),
        }
    }
}
impl Editor {
    pub(super) fn is_copy(&self) -> bool {
        self.copy_path.is_some()
    }
    pub(super) fn matches(&self, path: &PathBuf) -> bool {
        self.copy_path.as_deref() == Some(path)
    }
    pub fn begin_new(&mut self, selection: Option<PathBuf>) {
        *self = Self {
            open: true,
            new_selection: selection,
            ..Self::default()
        };
    }

    pub fn live_source(
        &self,
        selected: Option<&PathBuf>,
        available: Option<&PathBuf>,
    ) -> Option<(Document, &str)> {
        if !self.open {
            return None;
        }
        if let Some(path) = &self.copy_path {
            if available == Some(path.as_ref())
                && self.copy_source.as_deref() != Some(self.source.text.as_str())
            {
                return Some((Document::Library(path.as_ref().clone()), &self.source.text));
            }
        } else if self.new_selection.as_ref() == selected {
            return Some((Document::New, &self.source.text));
        }
        None
    }

    pub fn invalidate(&mut self) {
        self.request = None;
        self.validation.clear();
    }
    pub fn validated(&mut self, source: Arc<str>, result: String) {
        if self.open
            && self
                .request
                .as_ref()
                .is_some_and(|r| Arc::ptr_eq(r, &source))
            && self.source.text == &*source
        {
            self.request = None;
            self.validation = result;
        }
    }
    pub fn formatted(&mut self, source: Arc<str>, result: Result<String, String>) -> bool {
        if !self.open
            || !self
                .request
                .as_ref()
                .is_some_and(|r| Arc::ptr_eq(r, &source))
            || self.source.text != &*source
        {
            return false;
        }
        self.request = None;
        match result {
            Ok(text) if self.source.text != text => {
                self.source.undo_group(|edit| {
                    edit.set_selection(0, edit.text.len());
                    edit.insert(&text);
                });
                self.validation = "Formatted the draft. Nothing saved or applied.".into();
                true
            }
            Ok(_) => {
                self.validation = "This draft is already formatted.".into();
                false
            }
            Err(message) => {
                self.validation = message;
                false
            }
        }
    }
    pub fn dirty(&self) -> bool {
        !self.name.text.is_empty()
            || self.source.text != self.copy_source.as_deref().unwrap_or(TEMPLATE)
    }
}

pub fn open_copy(s: &mut Settings, tx: &mut Tx, path: Arc<PathBuf>, source: io::Result<String>) {
    if !s
        .copy_request
        .as_ref()
        .is_some_and(|active| Arc::ptr_eq(active, &path))
    {
        return;
    }
    s.copy_request = None;
    let focus = std::mem::take(&mut s.copy_focus);
    if s.available() != Some(path.as_ref()) || s.editor.open || s.folders.open {
        s.copy_notice.clear();
        return;
    }
    match source {
        Ok(source) => {
            s.copy_notice.clear();
            s.editor = Editor {
                copy_source: Some(Arc::from(source.as_str())),
                copy_path: Some(path),
                source: TextEdit::new(source),
                open: true,
                ..Editor::default()
            };
            if focus && s.window_open && s.page == crate::settings::Page::Library {
                tx.focus("shader-source", true);
                tx.scroll_into_view("shader-source");
            }
        }
        Err(error) => {
            s.copy_notice = format!("Cannot open {} for editing: {error}", path.display());
        }
    }
}

pub(super) fn select(s: &mut Settings, tx: &mut Tx, path: PathBuf) {
    if !s.editor.open || !s.editor.dirty() {
        s.choose_shader(path);
    } else if s.selected() != Some(&path) {
        request_leave(s, tx, Leave::Select(path));
    }
}

// Pin the open directory for both paths. A renamed folder cannot redirect
// either end of publication, and a directory entry at the destination is never followed.
fn create(root: &Path, stem: &str, source: &str) -> io::Result<()> {
    if stem.len() > 80
        || !stem.starts_with(|c: char| c.is_ascii_alphanumeric())
        || stem.ends_with(' ')
        || !stem
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b" -_".contains(&b))
    {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, NAME_HELP));
    }
    // An existing non-directory at the root isn't a shader-name collision.
    fs::create_dir_all(root)
        .map_err(|e| io::Error::other(format!("Cannot open the library folder: {e}")))?;
    let dir = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(root)?;
    let directory = PathBuf::from(format!("/proc/self/fd/{}", dir.as_raw_fd()));
    let mut file = tempfile::NamedTempFile::new_in(&directory)?;
    file.write_all(source.as_bytes())?;
    file.as_file().sync_all()?;
    file.persist_noclobber(directory.join(format!("{stem}.glsl")))
        .map_err(|e| e.error)?;
    Ok(())
}

fn finish(s: &mut Settings, tx: &mut Tx, target: Leave) {
    let copied = s.editor.copy_source.is_some();
    if copied && !s.still_only && s.available() == s.editor.copy_path.as_deref() {
        // Once the copy is closed, don't leave its last frame over the original.
        s.reset_preview();
    }
    s.editor = Editor::default();
    s.sync_live_preview();
    if matches!(target, Leave::Library) {
        s.sync_editor(false);
    }
    match target {
        Leave::Library if copied && s.available().is_some() => tx.focus("Edit a copy", true),
        Leave::Library => tx.focus("New Shader", true),
        Leave::Quit => tx.quit(),
        Leave::Select(path) => {
            let key = path.to_string_lossy().into_owned();
            s.choose_shader(path);
            tx.scroll_into_view(key.clone());
            tx.focus(key, true);
        }
    }
}
fn request_leave(s: &mut Settings, tx: &mut Tx, target: Leave) {
    s.editor.invalidate();
    if s.editor.dirty() {
        s.page = crate::settings::Page::Library;
        // The folder manager replaces the Library view, including the prompt.
        // Reveal the confirmation without discarding either draft.
        s.folders.open = false;
        s.editor.open = true;
        s.editor.leave = Some(target);
        s.sync_live_preview();
        tx.focus("keep-editing", true);
        tx.scroll_into_view("keep-editing");
    } else {
        finish(s, tx, target);
    }
}
pub fn request_quit(s: &mut Settings, tx: &mut Tx) {
    request_leave(s, tx, Leave::Quit);
}
fn validate(s: &mut Settings, _: &mut Tx) {
    if s.editor.request.is_some() {
        return;
    }
    if s.editor.source.text.len() > crate::validator::MAX_SOURCE {
        s.editor.validation = "Source exceeds the 1 MiB validation limit.".into();
        return;
    }
    let snapshot: Arc<str> = Arc::from(s.editor.source.text.as_str());
    if s.validator.as_ref().is_some_and(|worker| {
        worker
            .try_send(crate::validator::Request::Validate(snapshot.clone()))
            .is_ok()
    }) {
        s.editor.request = Some(snapshot);
        s.editor.validation = "Validating unsaved source…".into();
    } else {
        s.editor.validation = "Validation unavailable. Try again shortly.".into();
    }
}
fn format(s: &mut Settings, _: &mut Tx) {
    if s.editor.request.is_some() {
        return;
    }
    if s.editor.source.text.len() > crate::validator::MAX_SOURCE {
        s.editor.validation = "Source exceeds the 1 MiB formatting limit.".into();
        return;
    }
    let snapshot: Arc<str> = Arc::from(s.editor.source.text.as_str());
    if s.validator.as_ref().is_some_and(|worker| {
        worker
            .try_send(crate::validator::Request::Format(snapshot.clone()))
            .is_ok()
    }) {
        s.editor.request = Some(snapshot);
        s.editor.validation = "Formatting unsaved source…".into();
    } else {
        s.editor.validation = "Formatting unavailable. Try again shortly.".into();
    }
}
fn save(s: &mut Settings, tx: &mut Tx) {
    let stem = &s.editor.name.text;
    match create(&s.library, stem, &s.editor.source.text) {
        Ok(()) => {
            s.saved_shader_notice =
                format!("Saved {stem}.glsl to the library. Wallpaper unchanged.");
            // A first file in a previously empty library is not consent to select it.
            s.preserve_empty_draft = s.draft.is_none();
            finish(s, tx, Leave::Library);
        }
        Err(e) => {
            s.editor.notice = match e.kind() {
                io::ErrorKind::AlreadyExists => format!(
                    "{stem}.glsl already exists. Choose a different name; nothing was replaced."
                ),
                io::ErrorKind::InvalidInput => format!("Invalid file name. {e}"),
                _ => format!(
                    "Could not save in {}: {e}. Check that the folder is writable and try again.",
                    s.library.display()
                ),
            };
        }
    }
}
fn action(
    k: &Kit,
    label: &'static str,
    key: &'static str,
    primary: bool,
    f: fn(&mut Settings, &mut Tx),
) -> El {
    Button::new(label)
        .variant(if primary {
            ButtonVariant::Contrast
        } else {
            ButtonVariant::Neutral
        })
        .control_size(ControlSize::Large)
        .on_press_tx(f)
        .build(k)
        .key(key)
        .press_on_return()
}
pub fn view(s: &Settings, k: &Kit, source_height: f32) -> El {
    let copying = s.editor.copy_source.is_some();
    let body = |v: &str| text(v).wrap().font(k.ty.ui).color(k.c.text_base);
    let mut page = col().w_full().py(space::S3).gap(space::S2).child(
        text(if copying {
            "Selected shader source"
        } else {
            "New Shader"
        })
        .role("heading")
        .font(type_::TITLE)
        .color(k.c.text_base),
    );
    if let Some(target) = &s.editor.leave {
        page = page
            .child(body(
                "Discard your unsaved shader? Neither the file name nor the source has been saved.",
            ))
            .child(
                row()
                    .gap(space::S2)
                    .flex_wrap()
                    .child(action(k, "Keep editing", "keep-editing", true, |s, tx| {
                        s.editor.leave = None;
                        tx.focus("shader-source", true);
                    }))
                    .child(action(
                        k,
                        match target {
                            Leave::Library => "Discard and return",
                            Leave::Quit => "Discard and quit",
                            Leave::Select(_) => "Discard and switch",
                        },
                        "discard",
                        false,
                        |s, tx| {
                            if let Some(target) = s.editor.leave.take() {
                                finish(s, tx, target);
                            }
                        },
                    )),
            );
    } else {
        page = page
            .child(
                TextInput::new(&s.editor.name)
                    .label("File name")
                    .description(NAME_HELP)
                    .placeholder("File name without .glsl")
                    .on_edit(|s: &mut Settings| &mut s.editor.name)
                    .on_change(|s: &mut Settings, _| s.editor.notice.clear())
                    .on_focus_change(|_: &mut Settings, focused, tx| {
                        if focused {
                            tx.scroll_into_view_in("library-page", "shader-name");
                        }
                    })
                    .build(k)
                    .key("shader-name")
                    .w_full(),
            )
            .child(
                CodeEditor::new(&s.editor.source)
                    .language("glsl")
                    .height(source_height)
                    .scroll_bar(true)
                    .label("Shader source")
                    .description(if copying {
                        "Multiline GLSL source. Tab moves to Save a copy."
                    } else {
                        "Multiline GLSL source. Tab moves to Save."
                    })
                    .indent_with_tab(false)
                    .on_edit(|s: &mut Settings| &mut s.editor.source)
                    .on_change(|s: &mut Settings, _| {
                        s.editor.invalidate();
                        s.sync_live_preview();
                    })
                    .on_focus_change(|_: &mut Settings, focused, tx| {
                        if focused {
                            tx.scroll_into_view_in("library-page", "shader-source");
                        }
                    })
                    .build(k)
                    .key("shader-source"),
            )
            .child(
                row()
                    .gap(space::S2)
                    .flex_wrap()
                    .child(action(
                        k,
                        if copying { "Save a copy" } else { "Save" },
                        "save-shader",
                        true,
                        save,
                    ))
                    .child(action(k, "Validate", "validate-shader", false, validate))
                    .children(
                        s.preview_enabled
                            .then(|| action(k, "Format GLSL", "format-shader", false, format)),
                    )
                    .child(action(
                        k,
                        "Back to library",
                        "editor-back",
                        false,
                        |s, tx| request_leave(s, tx, Leave::Library),
                    )),
            )
            .child(body(if copying {
                "Save a copy creates a new file. The original and the wallpaper stay unchanged."
            } else {
                "Save creates a new file without changing the wallpaper."
            }))
            .child(
                body(&s.editor.validation)
                    .key("validation-result")
                    .live_region(LiveRegion::Polite),
            )
            .child(
                body(&s.editor.notice)
                    .key("editor-notice")
                    .live_region(LiveRegion::Polite),
            );
    }
    page.key("library-editor")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn screensaver_rejects_dirty_editor_and_queues_only_the_selected_library_path() {
        use crate::catalog::Listing;
        use crate::controller::{Action, Job, Playback, Report};
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let current = PathBuf::from("/library/Tidelines.glsl");
        let mut s = Settings {
            confirmed_shader: Some(current.clone()),
            worker: Some(tx),
            generation: 1,
            status: "Wallpaper paused".into(),
            playback: Playback::Paused,
            ..Default::default()
        };
        s.refresh(Arc::new(Listing {
            files: vec![current.clone()],
            ..Default::default()
        }));
        assert!(rx.try_recv().is_err(), "listing alone cannot queue a save");
        s.editor.begin_new(Some(current.clone()));
        s.editor.source = TextEdit::new("// unsaved changes");
        s.use_as_screensaver();
        assert!(s.screensaver_notice.contains("discard your edits"));
        assert!(s.editor.dirty() && s.editor.open);
        assert_eq!(s.editor.source.text, "// unsaved changes");
        assert!(rx.try_recv().is_err());
        s.editor = Default::default();
        s.use_as_screensaver();
        s.use_as_screensaver();
        assert!(
            matches!(rx.try_recv(), Ok(Job(2, Action::UseAsScreensaver(path), _)) if path == current)
        );
        assert!(rx.try_recv().is_err());
        // A renderer event may arrive while the save is pending. It still
        // belongs to the current wallpaper request, not the screensaver.
        s.report(Report {
            id: 1,
            text: "Waiting for display".into(),
            retry: true,
            ..Default::default()
        });
        assert!(s.screensaver_pending);
        s.report(Report {
            screensaver: true,
            text: "Saved result".into(),
            ..Default::default()
        });
        assert_eq!(s.screensaver_notice, "Saved result");
        assert_eq!(s.status, "Waiting for display");
        assert!(s.retry && s.playback == Playback::Idle);
        assert_eq!(s.confirmed_shader, Some(current));
        s.refresh(Arc::new(Listing::default()));
        s.use_as_screensaver();
        assert!(
            rx.try_recv().is_err(),
            "missing Library files cannot be saved"
        );
    }
    #[test]
    fn formatting_is_undoable_and_only_replaces_the_requested_draft() {
        let snapshot: Arc<str> = Arc::from("void f(){}");
        let mut editor = Editor {
            open: true,
            source: TextEdit::new(&*snapshot),
            request: Some(snapshot.clone()),
            ..Editor::default()
        };
        let stale: Arc<str> = Arc::from(&*snapshot);
        assert!(!editor.formatted(stale, Ok("stale".into())));
        assert_eq!(editor.source.text, &*snapshot);
        assert!(editor.formatted(snapshot.clone(), Ok("void f() {}\n".into())));
        assert_eq!(editor.source.text, "void f() {}\n");
        editor.source.undo();
        assert_eq!(editor.source.text, &*snapshot);
        assert!(!editor.formatted(snapshot, Ok("late".into())));
    }

    #[test]
    fn live_edit_error_keeps_last_good_frame_and_late_results_cannot_replace_it() {
        let (control, _rx) = crate::live_preview::Control::channel();
        let mut s = Settings {
            live_preview: Some(control),
            window_open: true,
            ..Settings::default()
        };
        s.editor.begin_new(None);
        s.sync_live_preview();
        let initial = s.live_generation.clone().unwrap();
        let frame_len = crate::validator::PREVIEW_WIDTH as usize
            * crate::validator::PREVIEW_HEIGHT as usize
            * 4;
        let pixels = || vec![255; frame_len];
        s.live_frame(initial.clone(), Ok(pixels()));

        s.editor.source = TextEdit::new("void mainImage(");
        s.sync_live_preview();
        let broken = s.live_generation.clone().unwrap();
        s.live_frame(broken.clone(), Err("compile error".into()));
        s.live_frame(initial, Err("stale reply".into()));
        assert_eq!(
            s.preview_notice,
            "compile error Showing the previous frame."
        );
        assert!(s.preview_image.is_some());

        s.editor.source = TextEdit::new("void mainImage(out vec4 c, in vec2 p) { c = vec4(1.0); }");
        s.sync_live_preview();
        s.live_frame(s.live_generation.clone().unwrap(), Ok(pixels()));
        let notice = s.preview_notice.clone();
        s.live_frame(broken, Err("stale compile error".into()));
        assert_eq!(s.preview_notice, notice);
        assert!(notice.starts_with("Live preview"));

        finish(&mut s, &mut Tx::default(), Leave::Library);
        assert!(s.live_generation.is_none() && s.preview_image.is_none());
        assert!(s.draft.is_none());
    }

    #[test]
    fn live_buffer_is_only_used_for_the_document_being_previewed() {
        let a = PathBuf::from("/A.glsl");
        let b = PathBuf::from("/B.glsl");
        let mut editor = Editor {
            open: true,
            copy_path: Some(Arc::new(a.clone())),
            copy_source: Some(Arc::from("saved")),
            source: TextEdit::new("saved"),
            ..Editor::default()
        };
        assert!(editor.live_source(Some(&a), Some(&a)).is_none());
        editor.source = TextEdit::new("unsaved");
        assert!(matches!(
            editor.live_source(Some(&a), Some(&a)),
            Some((Document::Library(path), "unsaved")) if path == a
        ));
        assert!(editor.live_source(Some(&b), Some(&b)).is_none());
        assert!(editor.live_source(Some(&a), None).is_none());
        assert_eq!(editor.source.text, "unsaved");

        let mut new = Editor::default();
        new.begin_new(None);
        assert!(matches!(
            new.live_source(None, None),
            Some((Document::New, TEMPLATE))
        ));
        assert!(new.live_source(Some(&a), Some(&a)).is_none());
    }

    #[test]
    fn filename_is_one_literal_stem_and_invalid_names_write_nothing() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("new root");
        for bad in [
            "",
            ".",
            "..",
            "../outside",
            "x/y",
            "/x",
            "x\\y",
            ".hidden",
            "x.glsl",
            "x\n",
            " x",
            "x ",
            "-option",
            &"a".repeat(81),
        ] {
            assert_eq!(
                create(&root, bad, "source").unwrap_err().kind(),
                io::ErrorKind::InvalidInput
            );
        }
        assert!(!root.exists());
        create(&root, "A-1 b_c", "exact\r\nλ").unwrap();
        assert_eq!(
            fs::read(root.join("A-1 b_c.glsl")).unwrap(),
            "exact\r\nλ".as_bytes()
        );
    }
    #[test]
    fn concurrent_publication_has_one_complete_winner_and_no_temp_files() {
        let dir = tempfile::tempdir().unwrap();
        let data = ["1".repeat(65536), "2".repeat(65536)];
        let gate = std::sync::Barrier::new(2);
        let outcomes = std::thread::scope(|scope| {
            data.each_ref()
                .map(|s| {
                    scope.spawn(|| {
                        gate.wait();
                        create(dir.path(), "Race", s)
                    })
                })
                .map(|h| h.join().unwrap())
        });
        assert_eq!(outcomes.iter().filter(|r| r.is_ok()).count(), 1);
        let path = dir.path().join("Race.glsl");
        for (r, bytes) in outcomes.into_iter().zip(data) {
            match r {
                Ok(()) => assert_eq!(fs::read_to_string(&path).unwrap(), bytes),
                Err(e) => assert_eq!(e.kind(), io::ErrorKind::AlreadyExists),
            }
        }
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }
}
