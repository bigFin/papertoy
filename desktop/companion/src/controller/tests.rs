use super::*;
use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::fs::symlink;
use std::sync::mpsc;
use std::time::Instant;

fn seed(target: &str) -> String {
    format!(
        "# do not rewrite on restore\nversion = 1\nrevision = 7\n[last_confirmed]\nshader_path = '/missing/seed.glsl'\nshader_source = 'seed'\nselected_output = {target}\n"
    )
}

fn quiet_fixture(root: &Path) -> Controller {
    let bin = root.join("renderer");
    fs::write(&bin, include_str!("mock_renderer.py")).unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    Controller::new(bin, root.into(), root.join("config"), Default::default())
}

#[test]
fn quiet_persists_without_a_confirmed_profile() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let mut c = quiet_fixture(root);
    assert!(!c.dir.exists() && c.quiet() == Quiet::Off);
    assert!(c.work(Job(1, Action::SetQuiet(true), 0)).is_ok());
    assert!(crate::quiet::enabled(&c.dir).unwrap());
    assert!(!c.dir.join(store::PROFILE_FILENAME).exists());
    drop(c);

    let mut c = quiet_fixture(root);
    assert_eq!(c.quiet(), Quiet::On);
    assert!(c.work(Job(1, Action::LoginRestore, 0)).is_ok());
    assert!(c.work(Job(2, Action::SetQuiet(false), 0)).is_ok());
    assert!(!crate::quiet::enabled(&c.dir).unwrap());
    assert!(!c.dir.join(store::PROFILE_FILENAME).exists() && !root.join("pid").exists());
}

#[test]
fn quiet_saves_before_teardown_and_exit_requires_explicit_resume() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let c = quiet_fixture(root);
    let dir = c.dir.clone();
    private_dir(&dir).unwrap();
    let disk = dir.join(store::PROFILE_FILENAME);
    let saved = seed("'test-output'") + "audio = 'system-playback'\nrecipe = 'soft-glow'\n";
    fs::write(&disk, &saved).unwrap();
    let (jobs, incoming) = mpsc::channel();
    let (reports, responses) = mpsc::channel();
    let worker = std::thread::spawn(move || c.run(incoming, |r| reports.send(r).unwrap()));
    let step = |id, action, epoch| {
        jobs.send(Job(id, action, epoch)).unwrap();
        responses.recv_timeout(Duration::from_secs(5)).unwrap()
    };
    assert!(step(1, Action::Restore, 0).playback == Playback::Running);
    let pid = fs::read_to_string(root.join("pid")).unwrap();
    let process = Path::new("/proc").join(&pid);
    let unchanged = step(2, Action::SetQuiet(false), 0);
    assert_eq!(unchanged.quiet_epoch, 0);
    assert!(
        unchanged.quiet == Quiet::Off
            && unchanged.playback == Playback::Running
            && process.exists()
    );

    let on = step(3, Action::SetQuiet(true), 0);
    assert!(on.quiet == Quiet::On && on.playback == Playback::Paused && !on.retry);
    assert!(crate::quiet::enabled(&dir).unwrap() && !process.exists());
    assert!(
        step(4, Action::Resume, on.quiet_epoch)
            .text
            .starts_with("Turn off Quiet")
    );
    let off = step(5, Action::SetQuiet(false), on.quiet_epoch);
    assert!(off.quiet == Quiet::Off && off.playback == Playback::Paused);
    assert_eq!(fs::read_to_string(root.join("pid")).unwrap(), pid);
    assert!(step(6, Action::Resume, off.quiet_epoch).playback == Playback::Running);
    assert_ne!(fs::read_to_string(root.join("pid")).unwrap(), pid);
    assert_eq!(fs::read_to_string(&disk).unwrap(), saved);
    drop(jobs);
    worker.join().unwrap();
}

#[test]
fn quiet_restart_loads_draft_and_clears_parked_retry_instead_of_replaying_it() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let mut c = quiet_fixture(root);
    private_dir(&c.dir).unwrap();
    let saved = seed("{policy = 'all'}") + "brightness = 27\n";
    let disk = c.dir.join(store::PROFILE_FILENAME);
    fs::write(&disk, &saved).unwrap();
    fs::write(root.join("absent"), "").unwrap();
    let shader = root.join("new.glsl");
    fs::write(&shader, "new source").unwrap();
    let apply = || {
        Action::Apply(
            ShaderSource::Library(shader.clone()),
            DisplayTarget::All,
            Default::default(),
            AudioMode::Off,
            AudioRecipe::ShaderOnly,
            Default::default(),
            100,
        )
    };
    c.work(Job(1, Action::LoadDraft, 0)).unwrap();
    assert!(c.work(Job(2, apply(), 0)).unwrap().contains("Waiting"));
    assert!(c.waiting.is_some() && c.retry);
    c.work(Job(3, Action::SetQuiet(true), 0)).unwrap();
    assert!(c.waiting.is_none() && !c.retry);
    fs::remove_file(root.join("absent")).unwrap();
    let pid = fs::read_to_string(root.join("pid")).unwrap();
    for action in [apply(), Action::Resume, Action::Retry] {
        assert!(
            c.work(Job(4, action, 1))
                .unwrap_err()
                .starts_with("Turn off Quiet")
        );
    }
    drop(c);

    for startup in [Action::Restore, Action::LoginRestore, Action::LoadDraft] {
        let mut c = quiet_fixture(root);
        assert_eq!(c.quiet(), Quiet::On);
        c.work(Job(1, startup, 0)).unwrap();
        assert_eq!(
            c.restored.take().unwrap().5,
            Path::new("/missing/seed.glsl")
        );
        assert_eq!(c.restored_brightness, Some(27));
        assert_eq!(fs::read_to_string(root.join("pid")).unwrap(), pid);
    }
    let mut c = quiet_fixture(root);
    c.work(Job(1, Action::Restore, 0)).unwrap();
    c.work(Job(2, Action::SetQuiet(false), 0)).unwrap();
    c.work(Job(3, Action::Retry, 1)).unwrap();
    assert_eq!(fs::read_to_string(root.join("pid")).unwrap(), pid);
    assert_eq!(fs::read_to_string(&disk).unwrap(), saved);
    assert!(
        c.work(Job(4, apply(), 1))
            .unwrap()
            .contains("Confirmed new")
    );
}

#[test]
fn quiet_persistence_errors_reconcile_visible_on_and_off() {
    let tmp = tempfile::tempdir().unwrap();
    let mut c = quiet_fixture(tmp.path());
    private_dir(&c.dir).unwrap();
    fs::write(c.dir.join(store::PROFILE_FILENAME), seed("'test-output'")).unwrap();
    c.work(Job(1, Action::Restore, 0)).unwrap();
    assert!(
        c.set_quiet_with(true, |_, _| Err(io::Error::other("write failed")))
            .is_err()
    );
    assert!(c.quiet() == Quiet::Off && c.renderer.is_some());
    for (enable, state) in [(true, Quiet::On), (false, Quiet::Off)] {
        let why = c
            .set_quiet_with(enable, |dir, enable| {
                crate::quiet::set_enabled(dir, enable)?;
                Err(io::Error::other("injected directory sync failure"))
            })
            .unwrap_err();
        assert!(why.starts_with("Could not save Quiet mode:"));
        assert!(why.contains(state.status()));
        assert_eq!(c.quiet(), state);
        assert!(c.renderer.is_none());
        assert_eq!(crate::quiet::enabled(&c.dir).unwrap(), enable);
    }
}

#[test]
fn quiet_stops_both_controllers_on_one_profile_and_reports_repair_once() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let primary_root = root.join("first-display");
    let peer_root = root.join("other-display");
    fs::create_dir(&primary_root).unwrap();
    fs::create_dir(&peer_root).unwrap();
    let primary = quiet_fixture(&primary_root);
    let dir = primary.dir.clone();
    private_dir(&dir).unwrap();
    let disk = dir.join(store::PROFILE_FILENAME);
    let saved = seed("'test-output'") + "audio = 'system-playback'\nrecipe = 'soft-glow'\n";
    fs::write(&disk, &saved).unwrap();
    let fixture = quiet_fixture(&peer_root);
    let peer = Controller::new(
        fixture.bin,
        peer_root.clone(),
        dir.clone(),
        Default::default(),
    );
    let start = |c: Controller| {
        let (jobs, incoming) = mpsc::channel();
        let (reports, response) = mpsc::channel();
        let worker = std::thread::spawn(move || c.run(incoming, |r| reports.send(r).unwrap()));
        jobs.send(Job(1, Action::Restore, 0)).unwrap();
        let report = response.recv_timeout(Duration::from_secs(3)).unwrap();
        assert!(report.playback == Playback::Running);
        (jobs, response, worker)
    };
    let (one, from_one, first) = start(primary);
    let (two, from_two, other) = start(peer);
    let first_pid = fs::read_to_string(primary_root.join("pid")).unwrap();
    let other_pid = fs::read_to_string(peer_root.join("pid")).unwrap();
    let recv = |rx: &mpsc::Receiver<Report>| rx.recv_timeout(Duration::from_secs(3)).unwrap();
    one.send(Job(2, Action::SetQuiet(true), 0)).unwrap();
    assert_eq!(recv(&from_one).quiet, Quiet::On);
    let notice = recv(&from_two);
    assert!(notice.quiet_event && notice.quiet == Quiet::On && notice.id == 1);
    assert!(notice.playback == Playback::Paused && !notice.retry);
    for pid in [&first_pid, &other_pid] {
        assert!(!Path::new("/proc").join(pid).exists());
    }
    one.send(Job(3, Action::SetQuiet(false), 1)).unwrap();
    let off = recv(&from_one);
    let peer_off = recv(&from_two);
    assert!(off.quiet == Quiet::Off && peer_off.quiet == Quiet::Off && peer_off.quiet_event);
    assert!(off.playback == Playback::Paused && peer_off.playback == Playback::Paused);

    let record = dir.join(crate::quiet::FILENAME);
    fs::write(&record, b"bad").unwrap();
    assert_eq!(recv(&from_one).quiet, Quiet::Unavailable);
    assert_eq!(recv(&from_two).quiet, Quiet::Unavailable);
    assert!(
        from_two.recv_timeout(QUIET_POLL * 3).is_err(),
        "repeated unreadable state churned"
    );
    fs::write(&record, b"off\n").unwrap();
    assert_eq!(recv(&from_one).quiet, Quiet::Off);
    let repaired = recv(&from_two);
    assert!(repaired.quiet_event && repaired.quiet == Quiet::Off);
    assert_eq!(
        fs::read_to_string(primary_root.join("pid")).unwrap(),
        first_pid
    );
    assert_eq!(
        fs::read_to_string(peer_root.join("pid")).unwrap(),
        other_pid
    );
    assert_eq!(fs::read_to_string(&disk).unwrap(), saved);
    drop((one, two));
    first.join().unwrap();
    other.join().unwrap();
}

#[test]
fn quiet_missed_cycle_stops_old_wallpaper_and_rejects_stale_jobs() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let c = quiet_fixture(root);
    crate::quiet::set_enabled(&c.dir, true).unwrap();
    crate::quiet::set_enabled(&c.dir, false).unwrap();
    let disk = c.dir.join(store::PROFILE_FILENAME);
    fs::write(&disk, seed("'test-output'")).unwrap();
    let mut c = quiet_fixture(root);
    c.work(Job(1, Action::Restore, 0)).unwrap();
    let pid = fs::read_to_string(root.join("pid")).unwrap();
    let old_record = c.quiet.identity;
    crate::quiet::set_enabled(&c.dir, true).unwrap();
    crate::quiet::set_enabled(&c.dir, false).unwrap();

    let stale = c.work(Job(2, Action::Retry, 0)).unwrap_err();
    assert!(stale.starts_with("Quiet mode changed"));
    assert_eq!(c.quiet(), Quiet::Off);
    assert_ne!(
        c.quiet.identity, old_record,
        "missed cycle kept old identity"
    );
    assert!(!Path::new("/proc").join(&pid).exists() && !c.retry && c.paused);
    assert!(c.work(Job(3, Action::Resume, 0)).is_err());
    c.work(Job(4, Action::Resume, 1)).unwrap();
    assert_ne!(fs::read_to_string(root.join("pid")).unwrap(), pid);
}

#[test]
fn quiet_interrupts_a_stalled_renderer_handshake_without_waiting_for_timeout() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let c = quiet_fixture(root);
    let dir = c.dir.clone();
    private_dir(&dir).unwrap();
    let disk = dir.join(store::PROFILE_FILENAME);
    let saved = seed("'test-output'");
    fs::write(&disk, &saved).unwrap();
    fs::write(root.join("hold-ready"), "").unwrap();
    let (jobs, incoming) = mpsc::channel();
    let (reports, responses) = mpsc::channel();
    let worker = std::thread::spawn(move || c.run(incoming, |r| reports.send(r).unwrap()));
    jobs.send(Job(1, Action::Restore, 0)).unwrap();
    let deadline = Instant::now() + Duration::from_secs(3);
    while !root.join("at-ready").exists() {
        assert!(Instant::now() < deadline, "fixture never blocked startup");
        std::thread::sleep(Duration::from_millis(10));
    }
    let pid = fs::read_to_string(root.join("pid")).unwrap();
    crate::quiet::set_enabled(&dir, true).unwrap();
    let result = responses.recv_timeout(Duration::from_secs(2)).unwrap();
    assert!(result.id == 1 && result.quiet == Quiet::On && !result.retry);
    assert!(!Path::new("/proc").join(pid).exists());
    assert_eq!(fs::read_to_string(&disk).unwrap(), saved);
    drop(jobs);
    worker.join().unwrap();
}

#[test]
fn screensaver_is_explicit_and_does_not_change_wallpaper_state() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let bin = root.join("renderer");
    fs::write(&bin, include_str!("mock_renderer.py")).unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("custom-profile");
    let snapshot = dir.join(SCREENSAVER_FILENAME);
    let disk = dir.join(store::PROFILE_FILENAME);
    let source = root.join("Library.glsl");
    let selected = b"// from the library \xc3\xa9\r\nvoid mainImage() {}";
    fs::write(&source, selected).unwrap();
    let mut c = Controller::new(bin, root.into(), dir.clone(), Default::default());

    c.work(Job(1, Action::LoadDraft, 0)).unwrap();
    c.work(Job(2, Action::Retry, 0)).unwrap();
    assert!(!dir.exists());
    let save = || Action::UseAsScreensaver(source.clone());
    assert!(c.work(Job(3, save(), 0)).unwrap().contains("Saved Library"));
    assert_eq!(fs::read(&snapshot).unwrap(), selected);
    assert_eq!(dir.metadata().unwrap().mode() & 0o777, 0o700);
    assert_eq!(snapshot.metadata().unwrap().mode() & 0o777, 0o600);
    assert!(!disk.exists() && !root.join("argv").exists());
    assert!(c.defer_restore && c.revision.is_none() && c.renderer.is_none());

    let saved = seed("'new-output'") + "audio = 'system-playback'\nrecipe = 'soft-glow'\n";
    fs::write(&disk, &saved).unwrap();
    c.work(Job(4, Action::Restore, 0)).unwrap();
    let renderer_pid = fs::read(root.join("pid")).unwrap();
    let argv = fs::read(root.join("argv")).unwrap();
    assert_eq!(fs::read(&snapshot).unwrap(), selected);
    let mut old = File::open(&snapshot).unwrap();
    let replacement = b"// replacement\n";
    fs::write(&source, replacement).unwrap();
    c.work(Job(5, save(), 0)).unwrap();
    let mut old_bytes = Vec::new();
    old.read_to_end(&mut old_bytes).unwrap();
    assert_eq!(
        old_bytes, selected,
        "reader on the old inode must see old bytes"
    );
    assert_eq!(fs::read(&snapshot).unwrap(), replacement);
    assert_ne!(
        old.metadata().unwrap().ino(),
        snapshot.metadata().unwrap().ino()
    );
    assert_eq!(c.revision, Some(7));
    assert_eq!(fs::read(root.join("pid")).unwrap(), renderer_pid);
    assert!(!root.join("apply-source").exists());
    assert_eq!(
        c.renderer.as_ref().unwrap().audio,
        AudioMode::SystemPlayback
    );
    assert_eq!(c.renderer.as_ref().unwrap().recipe, AudioRecipe::SoftGlow);
    assert_eq!(fs::read(&disk).unwrap(), saved.as_bytes());
    assert_eq!(fs::read(root.join("argv")).unwrap(), argv);
}

#[test]
fn screensaver_rejects_bad_sources_and_unsafe_destinations() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let dir = root.join("profile");
    let source = root.join("Library.glsl");
    let snapshot = dir.join(SCREENSAVER_FILENAME);
    fs::write(&source, "old source").unwrap();
    save_screensaver(&dir, &source).unwrap();
    let old_inode = snapshot.metadata().unwrap().ino();

    for bytes in [
        vec![],
        vec![0],
        vec![255],
        vec![b'x'; store::MAX_SHADER_SOURCE_BYTES + 1],
    ] {
        fs::write(&source, bytes).unwrap();
        assert!(
            save_screensaver(&dir, &source)
                .unwrap_err()
                .contains("Cannot read Library file")
        );
    }
    fs::remove_file(&source).unwrap();
    assert!(save_screensaver(&dir, &source).is_err());
    symlink(&snapshot, &source).unwrap();
    assert!(save_screensaver(&dir, &source).is_err());
    fs::remove_file(&source).unwrap();
    fs::write(&source, "new source").unwrap();
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(
        save_screensaver(&dir, &source)
            .unwrap_err()
            .contains("private user-owned directory")
    );
    assert_eq!(fs::read(&snapshot).unwrap(), b"old source");
    assert_eq!(snapshot.metadata().unwrap().ino(), old_inode);
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 1);

    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    let alias = root.join("profile-alias");
    symlink(&dir, &alias).unwrap();
    assert!(save_screensaver(&alias, &source).is_err());
    let target = root.join("unrelated.glsl");
    fs::rename(&snapshot, &target).unwrap();
    symlink(&target, &snapshot).unwrap();
    assert!(
        save_screensaver(&dir, &source)
            .unwrap_err()
            .contains("not a regular file")
    );
    assert_eq!(fs::read_link(&snapshot).unwrap(), target);
    assert_eq!(fs::read(&target).unwrap(), b"old source");
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 1);
    fs::remove_file(&snapshot).unwrap();
    save_screensaver(&dir, &source).unwrap();
    assert_eq!(fs::read(&snapshot).unwrap(), b"new source");
}

#[test]
fn screensaver_report_does_not_retag_later_renderer_loss() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let bin = root.join("renderer");
    fs::write(&bin, include_str!("mock_renderer.py")).unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("config");
    private_dir(&dir).unwrap();
    fs::write(dir.join(store::PROFILE_FILENAME), seed("'test-output'")).unwrap();
    let shader = root.join("Screen.glsl");
    fs::write(&shader, "// screensaver").unwrap();
    let controller = Controller::new(bin, root.into(), dir, Default::default());
    let (jobs, incoming) = mpsc::channel();
    let (reports, responses) = mpsc::channel();
    let worker = std::thread::spawn(move || {
        controller.run(incoming, |r| {
            let _ = reports.send(r);
        })
    });
    let report = || responses.recv_timeout(Duration::from_secs(5)).unwrap();
    jobs.send(Job(1, Action::Restore, 0)).unwrap();
    assert!(report().playback == Playback::Running);
    jobs.send(Job(2, Action::UseAsScreensaver(shader), 0))
        .unwrap();
    let saved = report();
    assert!(saved.screensaver && saved.text.contains("Saved Screen"));

    let pid = fs::read_to_string(root.join("pid"))
        .unwrap()
        .parse()
        .unwrap();
    // SAFETY: the fixture wrote its own child PID and the worker still owns it.
    assert_eq!(unsafe { libc::kill(pid, libc::SIGTERM) }, 0);
    let loss = report();
    assert!(!loss.screensaver && loss.retry && loss.id == 1);
    assert!(loss.text.starts_with("Renderer stopped:"), "{}", loss.text);
    drop(jobs);
    worker.join().unwrap();
}

#[test]
fn draft_bootstrap_and_retry_do_not_start_or_create_anything_before_apply() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let bin = root.join("renderer");
    fs::write(&bin, include_str!("mock_renderer.py")).unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("config");
    let disk = dir.join(store::PROFILE_FILENAME);
    let mut c = Controller::new(bin, root.into(), dir.clone(), Default::default());

    assert_eq!(
        c.work(Job(1, Action::LoadDraft, 0)).unwrap(),
        "Idle. Choose a shader and apply it."
    );
    assert!(!dir.exists());
    assert!(c.revision.is_none() && c.renderer.is_none());

    private_dir(&dir).unwrap();
    let corrupt = b"version = [\n";
    fs::write(&disk, corrupt).unwrap();
    assert!(
        c.work(Job(2, Action::Retry, 0))
            .unwrap_err()
            .contains("Recovery needed")
    );
    assert!(c.retry && c.renderer.is_none());
    assert_eq!(fs::read(&disk).unwrap(), corrupt);

    let repaired = seed("'new-output'") + "brightness = 27\n";
    fs::write(&disk, &repaired).unwrap();
    assert!(
        c.work(Job(3, Action::Retry, 0))
            .unwrap()
            .contains("Use Apply wallpaper")
    );
    assert!(!c.retry && c.renderer.is_none() && !root.join("argv").exists());
    assert_eq!(c.revision, Some(7));
    assert_eq!(c.restored_brightness, Some(27));
    assert_eq!(
        c.restored.take().unwrap().0,
        DisplayTarget::Named("new-output".into())
    );
    assert_eq!(fs::read_to_string(&disk).unwrap(), repaired);

    let apply = Action::Apply(
        ShaderSource::Confirmed,
        DisplayTarget::Named("new-output".into()),
        Default::default(),
        AudioMode::Off,
        AudioRecipe::ShaderOnly,
        Default::default(),
        27,
    );
    assert!(c.work(Job(4, apply, 0)).unwrap().contains("revision 8"));
    assert_eq!(fs::read_to_string(root.join("source")).unwrap(), "seed");
    assert_eq!(
        fs::read_to_string(root.join("argv")).unwrap(),
        "--no-audio\n--output\nnew-output\n--brightness\n27"
    );
    assert!(c.renderer.is_some());
}

#[test]
fn settings_only_apply_keeps_the_confirmed_source_even_if_the_file_is_gone() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let bin = root.join("renderer");
    fs::write(&bin, include_str!("mock_renderer.py")).unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("config");
    private_dir(&dir).unwrap();
    let disk = dir.join(store::PROFILE_FILENAME);
    fs::write(&disk, seed("{policy = 'all'}")).unwrap();
    let mut c = Controller::new(bin, root.into(), dir.clone(), Default::default());
    assert!(
        c.work(Job(1, Action::Restore, 0))
            .unwrap()
            .contains("Restored seed")
    );
    assert_eq!(
        c.restored.take().unwrap().5,
        Path::new("/missing/seed.glsl")
    );
    let apply = |brightness| {
        Action::Apply(
            ShaderSource::Confirmed,
            DisplayTarget::All,
            Default::default(),
            AudioMode::Off,
            AudioRecipe::ShaderOnly,
            Default::default(),
            brightness,
        )
    };
    assert!(
        c.work(Job(2, apply(50), 0))
            .unwrap()
            .contains("Confirmed seed")
    );
    let saved = store::load(&dir).unwrap().unwrap();
    assert_eq!(saved.revision, 8);
    assert_eq!(saved.profile.shader_path, "/missing/seed.glsl");
    assert_eq!(saved.profile.shader_source, "seed");
    assert_eq!(saved.profile.brightness, 50);
    assert_eq!(fs::read_to_string(root.join("source")).unwrap(), "seed");
    let changed = seed("'new-output'")
        .replace("revision = 7", "revision = 9")
        .replace(
            "shader_source = 'seed'",
            "shader_source = 'external winner'",
        )
        + "brightness = 35\n";
    fs::write(&disk, &changed).unwrap();
    assert!(
        c.work(Job(3, apply(25), 0))
            .unwrap_err()
            .contains("saved wallpaper changed")
    );
    assert!(c.retry);
    assert_eq!(fs::read_to_string(&disk).unwrap(), changed);

    assert!(
        c.work(Job(4, Action::Retry, 0))
            .unwrap()
            .contains("Restored seed on new-output")
    );
    assert_eq!(fs::read_to_string(&disk).unwrap(), changed);
    assert_eq!(
        fs::read_to_string(root.join("source")).unwrap(),
        "external winner"
    );
    assert_eq!(
        fs::read_to_string(root.join("argv")).unwrap(),
        "--no-audio\n--output\nnew-output\n--brightness\n35"
    );
    assert!(
        c.work(Job(5, apply(25), 0))
            .unwrap()
            .contains("revision 10")
    );
    let saved = store::load(&dir).unwrap().unwrap();
    assert_eq!(saved.profile.shader_source, "external winner");
    assert_eq!(saved.profile.brightness, 25);
}

#[test]
fn restore_waits_for_ready_before_reporting_saved_gain_without_rewriting() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let bin = root.join("renderer");
    fs::write(&bin, include_str!("mock_renderer.py")).unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("config");
    private_dir(&dir).unwrap();
    let disk = dir.join(store::PROFILE_FILENAME);
    let bytes = seed("{policy = 'all'}") + "brightness = 27\n";
    fs::write(&disk, &bytes).unwrap();
    fs::write(root.join("absent"), "").unwrap();
    let mut c = Controller::new(bin, root.into(), dir, Default::default());
    assert!(
        c.work(Job(1, Action::Restore, 0))
            .unwrap()
            .contains("Waiting")
    );
    assert_eq!(c.restored.take().unwrap().0, DisplayTarget::All);
    assert_eq!(c.restored_brightness, None);
    fs::remove_file(root.join("absent")).unwrap();
    assert!(
        c.work(Job(2, Action::Retry, 0))
            .unwrap()
            .contains("Restored")
    );
    assert_eq!(c.restored_brightness, Some(27));
    assert_eq!(
        fs::read_to_string(root.join("argv")).unwrap(),
        "--all-displays\n--no-audio\n--brightness\n27"
    );
    assert_eq!(fs::read_to_string(disk).unwrap(), bytes);
    assert_eq!(c.revision, Some(7));
}

#[test]
fn single_child_routes_policy_change_then_applies_transactionally() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let bin = root.join("renderer");
    fs::write(&bin, include_str!("mock_renderer.py")).unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("config");
    private_dir(&dir).unwrap();
    let disk = dir.join(store::PROFILE_FILENAME);
    // This is a real connector name, not the spelling of the policy.
    let legacy = seed("'All Displays'");
    fs::write(&disk, &legacy).unwrap();
    let name = store::load(&dir).unwrap().unwrap().profile.selected_output;
    let controller = Controller::new(bin, root.to_owned(), dir.clone(), Default::default());
    let (jobs, incoming) = mpsc::channel();
    let (reports, responses) = mpsc::channel();
    let worker = std::thread::spawn(move || {
        controller.run(incoming, |r| {
            let _ = reports.send(r);
        })
    });
    let report = || responses.recv_timeout(Duration::from_secs(10)).unwrap();
    let read = |file: &str| fs::read_to_string(root.join(file)).unwrap();
    jobs.send(Job(1, Action::Restore, 0)).unwrap();
    assert!(report().text.starts_with("Restored seed"));
    assert_eq!(read("argv"), "--no-audio\n--output\nAll Displays");
    assert_eq!(read("source"), "seed");
    let first = read("pid");
    assert_eq!(fs::read_to_string(&disk).unwrap(), legacy);

    // Obtain the public policy value without relying on a magic connector string.
    let policy_file = root.join(store::PROFILE_FILENAME);
    fs::write(policy_file, seed("{ policy = 'all' }")).unwrap();
    let all = store::load(root)
        .expect("All Displays is a supported policy")
        .unwrap()
        .profile
        .selected_output;
    let path = root.join("next.glsl");
    let render = RenderPreferences {
        resolution: Some([320, 240]),
        fps_cap: Some(24),
    };
    let apply = |id, source: &str, target, prefs, audio| {
        fs::write(&path, source).unwrap();
        jobs.send(Job(
            id,
            Action::Apply(
                ShaderSource::Library(path.clone()),
                target,
                prefs,
                audio,
                AudioRecipe::ShaderOnly,
                Default::default(),
                store::FULL_BRIGHTNESS,
            ),
            0,
        ))
        .unwrap();
    };
    let wait_gate = |phase: &str| {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !root.join(format!("at-{phase}")).exists() {
            assert!(Instant::now() < deadline, "mock never reached {phase}");
            std::thread::sleep(Duration::from_millis(5));
        }
    };
    // Only the target changes. No save until the replacement's aggregate READY.
    fs::write(root.join("hold-ready"), "").unwrap();
    apply(
        2,
        "all-one",
        all.clone(),
        Default::default(),
        AudioMode::Off,
    );
    wait_gate("ready");
    assert_ne!(first, read("pid"));
    assert_eq!(read("argv"), "--all-displays\n--no-audio");
    assert_eq!(fs::read_to_string(&disk).unwrap(), legacy);
    fs::remove_file(root.join("hold-ready")).unwrap();
    assert_eq!(
        report().text,
        "Confirmed next on All Displays (revision 8)."
    );
    let bytes = fs::read(&disk).unwrap();
    let pid = read("pid");
    fs::write(root.join("hold-swapped"), "").unwrap();
    apply(
        3,
        "all-two",
        all.clone(),
        Default::default(),
        AudioMode::Off,
    );
    wait_gate("swapped");
    assert_eq!(read("pid"), pid);
    assert_eq!(read("apply-source"), "all-two");
    assert_eq!(fs::read(&disk).unwrap(), bytes);
    fs::remove_file(root.join("hold-swapped")).unwrap();
    assert_eq!(
        report().text,
        "Confirmed next on All Displays (revision 9)."
    );
    let bytes = fs::read(&disk).unwrap();
    apply(4, "reject", all.clone(), Default::default(), AudioMode::Off);
    assert!(report().text.contains("compile error"));
    assert_eq!(read("pid"), pid);
    assert_eq!(fs::read(&disk).unwrap(), bytes);

    // Running loss discards the trial. Retry restores the disk decision, not 'lose'.
    apply(5, "lose", all.clone(), Default::default(), AudioMode::Off);
    let waiting = report();
    assert_eq!(
        waiting.text,
        "Waiting for display. Connect a display, then Retry."
    );
    assert!(waiting.retry);
    jobs.send(Job(6, Action::Retry, 0)).unwrap();
    assert!(report().text.contains("Restored next on All Displays"));
    assert_eq!(read("source"), "all-two");
    assert_eq!(fs::read(&disk).unwrap(), bytes);

    // Missing at startup retains precisely the new requested source and settings.
    fs::write(root.join("absent"), "").unwrap();
    apply(7, "all-three", all, render, AudioMode::SystemPlayback);
    let waiting = report();
    assert_eq!(
        waiting.text,
        "Waiting for display. Connect a display, then Retry."
    );
    assert_eq!(waiting.waiting_apply, Some(7));
    assert_eq!(waiting.confirmed_apply, None);
    assert_eq!(fs::read(&disk).unwrap(), bytes);
    fs::remove_file(root.join("absent")).unwrap();
    fs::remove_file(&path).unwrap();
    jobs.send(Job(8, Action::Retry, 0)).unwrap();
    let confirmed = report();
    assert!(
        confirmed
            .text
            .contains("Confirmed next on All Displays (revision 10)")
    );
    assert_eq!(confirmed.confirmed_apply, Some(7));
    assert_eq!(confirmed.waiting_apply, None);
    assert_eq!(
        read("argv"),
        "--all-displays\n--resolution\n320x240\n--frame-rate\n24\n--audio-reactive"
    );
    assert_eq!(read("source"), "all-three");
    // Returning to a literal name preserves the old launch order.
    apply(9, "named", name, render, AudioMode::SystemPlayback);
    assert!(report().text.contains("revision 11"));
    assert_eq!(
        read("argv"),
        "--audio-reactive\n--output\nAll Displays\n--resolution\n320x240\n--frame-rate\n24"
    );
    let last = read("pid");
    let before = fs::read(&disk).unwrap();
    jobs.send(Job(
        10,
        Action::Apply(
            ShaderSource::Library(path),
            DisplayTarget::All,
            render,
            AudioMode::Off,
            AudioRecipe::SoftGlow,
            Default::default(),
            store::FULL_BRIGHTNESS,
        ),
        0,
    ))
    .unwrap();
    assert!(report().text.contains("requires System playback"));
    assert_eq!(read("pid"), last);
    assert!(Path::new("/proc").join(&last).exists());
    assert_eq!(fs::read(&disk).unwrap(), before);
    drop(jobs);
    worker.join().unwrap();
    assert!(!Path::new("/proc").join(last).exists());
}
