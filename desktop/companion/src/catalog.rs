//! Direct children of the watched folders. Art is keyed to bounded, exact source bytes.
use std::{
    collections::{BTreeMap, BTreeSet},
    fs, io,
    io::Read,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, mpsc},
    time::Duration,
};

#[derive(Default, PartialEq, Eq)]
pub struct Listing {
    pub files: Vec<PathBuf>,
    pub tidelines: BTreeSet<PathBuf>,
    pub labels: BTreeMap<PathBuf, String>,
    pub unavailable: BTreeSet<PathBuf>,
    pub epoch: u64,
    pub scanned: bool,
}

pub const EXAMPLES: Option<&str> = option_env!("PAPERTOY_EXAMPLE_DIR");
const TIDELINES: &[u8] = include_bytes!("../examples/Tidelines.glsl");

fn bundled(path: &Path) -> bool {
    EXAMPLES.is_some_and(|dir| path.parent() == Some(Path::new(dir)))
}
impl Listing {
    // Keep path order for lookups and existing user rows. Never promote the
    // package ahead of the user's first choice merely because /nix sorts first.
    pub fn picker_files(&self) -> impl Iterator<Item = &PathBuf> {
        self.files
            .iter()
            .filter(|p| !bundled(p))
            .chain(self.files.iter().filter(|p| bundled(p)))
    }
}

fn matches_tidelines(path: &Path) -> io::Result<bool> {
    match_candidate(path, fs::symlink_metadata(path)?)
}

fn match_candidate(path: &Path, observed: fs::Metadata) -> io::Result<bool> {
    // Reject unrelated lengths before opening. Recheck the descriptor: a file
    // can become a FIFO or symlink between directory enumeration and open.
    let candidate = |m: fs::Metadata| m.is_file() && m.len() == TIDELINES.len() as u64;
    if !candidate(observed) {
        return Ok(false);
    }
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY)
        .open(path)?;
    if !candidate(file.metadata()?) {
        return Ok(false);
    }
    let mut bytes = Vec::with_capacity(TIDELINES.len() + 1);
    file.take((TIDELINES.len() + 1) as u64)
        .read_to_end(&mut bytes)?;
    Ok(bytes == TIDELINES)
}

fn scan(root: &Path) -> io::Result<Vec<PathBuf>> {
    let entries = fs::read_dir(root)?;
    let mut files = Vec::new();
    for entry in entries {
        let entry = entry?;
        let p = entry.path();
        if p.extension().is_some_and(|ext| ext == "glsl") && p.to_str().is_some() {
            match entry.file_type() {
                Ok(ty) if ty.is_file() => files.push(p),
                Ok(_) => (),
                Err(e) if e.kind() == io::ErrorKind::NotFound => (),
                Err(e) => return Err(e),
            }
        }
    }
    files.sort_unstable();
    Ok(files)
}

pub enum Command {
    Roots(u64, Vec<PathBuf>),
    EditCopy(Arc<PathBuf>),
    Open,
    Close,
    Stop,
}

type Slot = Arc<Mutex<Option<Arc<Listing>>>>;

// Keep at most one queued Rune callback. Its slot always holds the newest
// complete listing, even if the folder changes again before the UI runs it.
#[derive(Default)]
struct Feed {
    seen: Option<Arc<Listing>>,
    slot: Slot,
}
impl Feed {
    fn offer(&mut self, next: Listing) -> Option<Slot> {
        if self.seen.as_deref() == Some(&next) {
            return None;
        }
        let next = Arc::new(next);
        self.seen = Some(next.clone());
        let need_wake = self.slot.lock().unwrap().replace(next).is_none();
        need_wake.then(|| self.slot.clone())
    }
}

fn list(roots: &[PathBuf], epoch: u64) -> Listing {
    let mut listing = Listing {
        epoch,
        scanned: true,
        ..Default::default()
    };
    let mut names = BTreeMap::<String, usize>::new();
    let mut pairs = BTreeMap::new();
    for root in roots {
        match scan(root) {
            Ok(files) => {
                for p in files {
                    if matches_tidelines(&p).unwrap_or(false) {
                        listing.tidelines.insert(p.clone());
                    }
                    let name = crate::controller::name(&p).to_owned();
                    *names.entry(name.clone()).or_default() += 1;
                    *pairs.entry((name, root.file_name())).or_insert(0usize) += 1;
                    listing.files.push(p);
                }
            }
            Err(_) => {
                listing.unavailable.insert(root.clone());
            }
        }
    }
    listing.files.sort_unstable();
    for p in &listing.files {
        let name = crate::controller::name(p);
        if bundled(p) {
            listing
                .labels
                .insert(p.clone(), format!("{name} (bundled example)"));
            continue;
        }
        if names[name] > 1 {
            let root = p.parent().unwrap();
            let short = root.file_name().and_then(|s| s.to_str());
            let folder = if pairs[&(name.to_owned(), root.file_name())] == 1 {
                short.filter(|s| *s != "bundled example")
            } else {
                None
            };
            listing.labels.insert(
                p.clone(),
                format!(
                    "{name} ({})",
                    folder.unwrap_or_else(|| root.to_str().unwrap())
                ),
            );
        }
    }
    listing
}
pub fn watch(
    mut roots: Vec<PathBuf>,
    rx: mpsc::Receiver<Command>,
    ui: rune::AppHandle<crate::Settings>,
) {
    let mut epoch = 0;
    let mut open = false;
    let mut feed = Feed::default();
    loop {
        // Hidden or background-only Settings has no polling timer. Opening
        // (including reopening) requests a scan without waiting for a tick.
        let command = if open {
            match rx.recv_timeout(Duration::from_millis(500)) {
                Ok(c) => Some(c),
                Err(mpsc::RecvTimeoutError::Timeout) => None,
                Err(mpsc::RecvTimeoutError::Disconnected) => return,
            }
        } else {
            let Ok(c) = rx.recv() else { return };
            Some(c)
        };
        for c in command.into_iter().chain(rx.try_iter()) {
            match c {
                Command::Roots(id, list) => {
                    epoch = id;
                    roots = list;
                }
                Command::Open => open = true,
                Command::EditCopy(path) => {
                    let source = crate::wire::read_library_source(path.as_ref());
                    ui.update(move |s, tx| crate::editor::open_copy(s, tx, path, source));
                }
                Command::Close => open = false,
                Command::Stop => return,
            }
        }
        if !open {
            continue;
        }
        let listing = list(&roots, epoch);
        if let Some(slot) = feed.offer(listing) {
            ui.update_if(move |s, _| {
                let next = slot.lock().unwrap().take().expect("one wake per slot");
                s.refresh(next)
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn eligible_file_replaced_before_open_cannot_block_or_follow_a_link() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("Candidate.glsl");
        fs::write(&path, TIDELINES).unwrap();
        let eligible = fs::symlink_metadata(&path).unwrap();
        fs::rename(&path, dir.path().join("original")).unwrap();
        std::os::unix::fs::symlink(dir.path().join("original"), &path).unwrap();
        assert!(!match_candidate(&path, eligible.clone()).unwrap_or(false));
        fs::remove_file(&path).unwrap();
        let name = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let _ = tx.send(match_candidate(&path, eligible));
        });
        assert!(
            !rx.recv_timeout(Duration::from_secs(2))
                .expect("blocked opening replacement FIFO")
                .unwrap()
        );
    }

    #[test]
    fn explicitly_added_example_does_not_become_the_initial_draft() {
        let Some(dir) = EXAMPLES else { return };
        let example = Path::new(dir).join("Tidelines.glsl");
        let personal = PathBuf::from("/tmp/my-shaders/Original.glsl");
        let mut files = vec![example, personal.clone()];
        files.sort();
        let mut settings = crate::Settings::default();
        settings.refresh(Arc::new(Listing {
            files,
            ..Default::default()
        }));
        assert_eq!(settings.draft, Some(personal));
    }

    #[test]
    fn only_direct_regular_utf8_glsl_files_are_sorted() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("shaders");
        assert_eq!(scan(&root).unwrap_err().kind(), io::ErrorKind::NotFound);
        fs::create_dir_all(root.join("Nested.glsl")).unwrap();
        for f in ["Z.glsl", "A.glsl", "Notes.txt", "Nested.glsl/Hidden.glsl"] {
            fs::write(root.join(f), "").unwrap();
        }
        std::os::unix::fs::symlink(root.join("A.glsl"), root.join("Link.glsl")).unwrap();
        use std::os::unix::ffi::OsStrExt;
        fs::write(root.join(std::ffi::OsStr::from_bytes(b"\xff.glsl")), "").unwrap();
        assert_eq!(
            scan(&root).unwrap(),
            [root.join("A.glsl"), root.join("Z.glsl")]
        );
    }

    #[test]
    fn duplicate_folder_basenames_use_distinct_full_paths() {
        let tmp = tempfile::tempdir().unwrap();
        let roots = [tmp.path().join("A/examples"), tmp.path().join("B/examples")];
        for root in &roots {
            fs::create_dir_all(root).unwrap();
            fs::write(root.join("Cyan.glsl"), "").unwrap();
        }
        let result = list(&roots, 7);
        for root in roots {
            assert_eq!(
                result.labels[&root.join("Cyan.glsl")],
                format!("Cyan ({})", root.display())
            );
        }
    }
    #[test]
    fn stalled_ui_gets_the_latest_listing_without_repeated_wakes() {
        let mut feed = Feed::default();
        let listing = |name: &str| Listing {
            files: vec![name.into()],
            ..Default::default()
        };
        let first = feed.offer(listing("A")).unwrap();
        assert!(feed.offer(listing("A")).is_none());
        assert!(feed.offer(listing("B")).is_none());
        assert!(feed.offer(listing("C")).is_none());
        assert_eq!(
            first.lock().unwrap().take().unwrap().files,
            [Path::new("C")]
        );
        assert!(feed.offer(listing("C")).is_none());
        assert!(feed.offer(listing("A")).is_some());
    }
}
