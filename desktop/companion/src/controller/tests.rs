use super::*;
use std::os::unix::fs::PermissionsExt;
use std::sync::mpsc;
use std::time::Instant;

fn seed(target: &str) -> String {
    format!(
        "# do not rewrite on restore\nversion = 1\nrevision = 7\n[last_confirmed]\nshader_path = '/missing/seed.glsl'\nshader_source = 'seed'\nselected_output = {target}\n"
    )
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
        c.work(Job(1, Action::LoadDraft)).unwrap(),
        "Idle. Choose a shader and apply it."
    );
    assert!(!dir.exists());
    assert!(c.revision.is_none() && c.renderer.is_none());

    private_dir(&dir).unwrap();
    let corrupt = b"version = [\n";
    fs::write(&disk, corrupt).unwrap();
    assert!(
        c.work(Job(2, Action::Retry))
            .unwrap_err()
            .contains("Recovery needed")
    );
    assert!(c.retry && c.renderer.is_none());
    assert_eq!(fs::read(&disk).unwrap(), corrupt);

    let repaired = seed("'new-output'") + "brightness = 27\n";
    fs::write(&disk, &repaired).unwrap();
    assert!(
        c.work(Job(3, Action::Retry))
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
    assert!(c.work(Job(4, apply)).unwrap().contains("revision 8"));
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
        c.work(Job(1, Action::Restore))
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
        c.work(Job(2, apply(50)))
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
        c.work(Job(3, apply(25)))
            .unwrap_err()
            .contains("saved wallpaper changed")
    );
    assert!(c.retry);
    assert_eq!(fs::read_to_string(&disk).unwrap(), changed);

    assert!(
        c.work(Job(4, Action::Retry))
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
    assert!(c.work(Job(5, apply(25))).unwrap().contains("revision 10"));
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
    assert!(c.work(Job(1, Action::Restore)).unwrap().contains("Waiting"));
    assert_eq!(c.restored.take().unwrap().0, DisplayTarget::All);
    assert_eq!(c.restored_brightness, None);
    fs::remove_file(root.join("absent")).unwrap();
    assert!(c.work(Job(2, Action::Retry)).unwrap().contains("Restored"));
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
    jobs.send(Job(1, Action::Restore)).unwrap();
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
    jobs.send(Job(6, Action::Retry)).unwrap();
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
    jobs.send(Job(8, Action::Retry)).unwrap();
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
