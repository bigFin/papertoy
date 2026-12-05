//! A new document is not a wallpaper draft. Only Save touches the library.
use crate::settings::Settings;
use rune::tok::{space, type_};
use rune::{El, LiveRegion, ScrollSpec, TextEdit, Tx, col, row, text};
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

#[derive(Clone, Copy)]
enum Leave {
    Library,
    Quit,
}

pub struct Editor {
    pub open: bool,
    name: TextEdit,
    source: TextEdit,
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
            leave: None,
            notice: String::new(),
            request: None,
            validation: String::new(),
        }
    }
}
impl Editor {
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
    pub fn dirty(&self) -> bool {
        !self.name.text.is_empty() || self.source.text != TEMPLATE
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
    s.editor = Editor::default();
    match target {
        Leave::Library => tx.focus("New Shader", true),
        Leave::Quit => tx.quit(),
    }
}
fn request_leave(s: &mut Settings, tx: &mut Tx, target: Leave) {
    s.editor.invalidate();
    if s.editor.dirty() {
        s.editor.open = true;
        s.editor.leave = Some(target);
        tx.focus("keep-editing", true);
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
    if s.validator
        .as_ref()
        .is_some_and(|worker| worker.try_send(snapshot.clone()).is_ok())
    {
        s.editor.request = Some(snapshot);
        s.editor.validation = "Validating unsaved source…".into();
    } else {
        s.editor.validation = "Validation unavailable. Try again shortly.".into();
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
pub fn view(s: &Settings, k: &Kit, gutter: f32) -> El {
    let body = |v: &str| text(v).wrap().font(k.ty.ui).color(k.c.text_base);
    let mut page = col()
        .w_full()
        .px(gutter)
        .py(space::S3)
        .gap(space::S2)
        .child(
            text("New Shader")
                .role("heading")
                .font(type_::TITLE)
                .color(k.c.text_base),
        );
    if let Some(target) = s.editor.leave {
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
                        },
                        "discard",
                        false,
                        |s, tx| {
                            if let Some(target) = s.editor.leave {
                                finish(s, tx, target);
                            }
                        },
                    )),
            );
    } else {
        page = page
            .child(body(&format!(
                "Save creates a new .glsl file in {}. It does not apply the shader.",
                s.library.display()
            )))
            .child(body("File name"))
            .child(body(NAME_HELP))
            .child(
                TextInput::new(&s.editor.name)
                    .label("File name")
                    .description(NAME_HELP)
                    .placeholder("Amber sky")
                    .on_edit(|s: &mut Settings| &mut s.editor.name)
                    .on_change(|s: &mut Settings, _| s.editor.notice.clear())
                    .build(k)
                    .key("shader-name")
                    .w_full(),
            )
            .child(body("Shader source"))
            .child(
                CodeEditor::new(&s.editor.source)
                    .language("glsl")
                    .label("Shader source")
                    .description("Multiline GLSL source. Tab moves to Save.")
                    .indent_with_tab(false)
                    .on_edit(|s: &mut Settings| &mut s.editor.source)
                    .on_change(|s: &mut Settings, _| s.editor.invalidate())
                    .build(k)
                    .key("shader-source"),
            )
            .child(
                row()
                    .gap(space::S2)
                    .flex_wrap()
                    .child(action(k, "Save", "save-shader", true, save))
                    .child(action(k, "Validate", "validate-shader", false, validate))
                    .child(action(
                        k,
                        "Back to library",
                        "editor-back",
                        false,
                        |s, tx| request_leave(s, tx, Leave::Library),
                    )),
            )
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
    col()
        .key("editor-page")
        .w_full()
        .h_full()
        .fill(k.c.page)
        .child(
            col()
                .grow(1.)
                .min_h(0.)
                .scroll(ScrollSpec::default())
                .child(page),
        )
}

#[cfg(test)]
mod tests {
    use super::*;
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
