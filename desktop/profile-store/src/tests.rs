use super::*;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::process::{Command, ExitStatus};
use tempfile::tempdir;

#[test]
fn explicit_all_policy_and_literal_names_roundtrip_without_migration_writes() {
    let dir = tempdir().unwrap();
    let path = dir.path().join(PROFILE_FILENAME);
    let doc = |target: &str| {
        format!(
            "# keep my comment\nversion = 1\nrevision = 7\n[last_confirmed]\nshader_path = '/shader'\nshader_source = 'exact'\nselected_output = {target}\n"
        )
    };
    for target in ["'DP-1'", "'all'", "'All Displays'", "{ policy = 'all' }"] {
        let original = doc(target);
        fs::write(&path, &original).unwrap();
        let saved = load(dir.path())
            .expect("read named or All Displays")
            .unwrap();
        assert_eq!(saved.revision, 7);
        assert_eq!(fs::read_to_string(&path).unwrap(), original);
        assert_eq!(
            save_confirmed(dir.path(), Some(7), &saved.profile).unwrap(),
            8
        );
        let reread: toml::Value = toml::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        let expected: toml::Value = toml::from_str(&original).unwrap();
        assert_eq!(reread["last_confirmed"], expected["last_confirmed"]);
    }
    for invalid in [
        "{}",
        "{ policy = 'any' }",
        "{ policy = 'all', name = 'DP-1' }",
    ] {
        let original = doc(invalid);
        fs::write(&path, &original).unwrap();
        assert!(matches!(
            save_confirmed(dir.path(), Some(7), &profile("new")),
            Err(StoreError::Corrupt(_))
        ));
        assert_eq!(fs::read_to_string(&path).unwrap(), original);
    }
}

#[test]
fn display_preferences_survive_save_and_restore() {
    let dir = tempdir().unwrap();
    let path = dir.path().join(PROFILE_FILENAME);
    let legacy = "version = 1\nrevision = 4\n[last_confirmed]\nshader_path = '/shader'\nshader_source = 'exact'\nselected_output = 'DP-1'\n";
    fs::write(&path, legacy).unwrap();
    assert!(load(dir.path()).unwrap().is_some());
    assert_eq!(fs::read_to_string(&path).unwrap(), legacy);
    let fields = "[last_confirmed.render]\nresolution = [321, 181]\nfps_cap = 8\n";
    fs::write(&path, format!("{legacy}{fields}")).unwrap();
    let restored = load(dir.path())
        .expect("read custom render preferences")
        .unwrap();
    save_confirmed(dir.path(), Some(4), &restored.profile).unwrap();
    let value: toml::Value = toml::from_str(&fs::read_to_string(path).unwrap()).unwrap();
    let want: toml::Value = toml::from_str(fields).unwrap();
    assert_eq!(
        value["last_confirmed"]["render"],
        want["last_confirmed"]["render"]
    );
}

#[test]
fn playback_roundtrips_but_is_never_inferred_from_an_old_profile() {
    let root = tempdir().unwrap();
    let dir = root.path();
    let path = dir.join(PROFILE_FILENAME);
    let legacy = "version = 1\nrevision = 1\n[last_confirmed]\nshader_path = '/shader'\nshader_source = 'exact'\nselected_output = 'DP-1'\n";
    fs::write(&path, legacy).unwrap();
    assert_eq!(load(dir).unwrap().unwrap().profile.audio, AudioMode::Off);
    assert_eq!(fs::read_to_string(&path).unwrap(), legacy);
    fs::write(&path, format!("{legacy}audio = 'system-playback'\n")).unwrap();
    let saved = load(dir).expect("restore playback").unwrap();
    save_confirmed(dir, Some(1), &saved.profile).unwrap();
    assert_eq!(load(dir).unwrap().unwrap().profile, saved.profile);
    let doc: toml::Value = toml::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(
        doc["last_confirmed"]["audio"].as_str(),
        Some("system-playback")
    );
    let unknown = format!("{legacy}audio = 'microphone'\n");
    fs::write(&path, &unknown).unwrap();
    assert!(matches!(
        save_confirmed(dir, Some(1), &saved.profile),
        Err(StoreError::Corrupt(_))
    ));
    assert_eq!(fs::read_to_string(path).unwrap(), unknown);
}

#[test]
fn playback_recipe_roundtrips_and_invalid_recipes_require_recovery() {
    let root = tempdir().unwrap();
    let path = root.path().join(PROFILE_FILENAME);
    let doc = "version = 1\nrevision = 3\n[last_confirmed]\nshader_path = '/missing'\nshader_source = 'exact'\nselected_output = 'DP-1'\n";
    let playback = "audio = 'system-playback'\n";
    let glow = "recipe = 'soft-glow'\n";
    fs::write(&path, format!("{doc}{playback}{glow}")).unwrap();
    let saved = load(root.path())
        .expect("supported playback recipe")
        .unwrap();
    save_confirmed(root.path(), Some(3), &saved.profile).unwrap();
    let encoded: toml::Value = toml::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(
        encoded["last_confirmed"]["recipe"].as_str(),
        Some("soft-glow")
    );
    for suffix in [
        glow.to_owned(),
        format!("{playback}recipe = 'custom.toml'\n"),
    ] {
        let bad = format!("{doc}{suffix}");
        fs::write(&path, &bad).unwrap();
        assert!(matches!(load(root.path()), Err(StoreError::Corrupt(_))));
        assert!(matches!(
            save_confirmed(root.path(), Some(3), &saved.profile),
            Err(StoreError::Corrupt(_))
        ));
        assert_eq!(fs::read_to_string(&path).unwrap(), bad);
    }
}

#[test]
fn sparse_exact_overrides_roundtrip_without_rewriting_on_load() {
    let root = tempdir().unwrap();
    let path = root.path().join(PROFILE_FILENAME);
    let doc = "# keep bytes\nversion = 1\nrevision = 4\n[last_confirmed]\nshader_path = '/shader'\nshader_source = 'exact'\nselected_output = { policy = 'all' }\n[last_confirmed.overrides.'DP-1']\nfps_cap = 8\n[last_confirmed.overrides.'DP-10']\nresolution = [320, 180]\n";
    fs::write(&path, doc).unwrap();
    let saved = load(root.path()).expect("read sparse overrides").unwrap();
    assert_eq!(fs::read_to_string(&path).unwrap(), doc);
    save_confirmed(root.path(), Some(4), &saved.profile).unwrap();
    let after: toml::Value = toml::from_str(&fs::read_to_string(path).unwrap()).unwrap();
    let before: toml::Value = toml::from_str(doc).unwrap();
    assert_eq!(before["last_confirmed"], after["last_confirmed"]);
}

fn profile(name: &str) -> ConfirmedProfile {
    ConfirmedProfile {
        brightness: FULL_BRIGHTNESS,
        shader_path: format!("/shaders/{name}.frag"),
        shader_source: format!("// {name}\nvoid main() {{}}\n"),
        selected_output: DisplayTarget::Named("DP-2".into()),
        audio: AudioMode::Off,
        recipe: AudioRecipe::ShaderOnly,
        render: Default::default(),
        overrides: Default::default(),
    }
}

#[test]
fn brightness_is_optional_validated_and_never_an_override() {
    let temp = tempdir().unwrap();
    let dir = temp.path();
    let p = dir.join(PROFILE_FILENAME);
    let mut candidate = profile("red");
    save_confirmed(dir, None, &candidate).unwrap();
    let legacy = fs::read_to_string(&p).unwrap();
    assert!(!legacy.contains("brightness"));
    assert_eq!(load(dir).unwrap().unwrap().profile.brightness, 100);
    candidate.brightness = 101;
    assert!(matches!(
        save_confirmed(dir, Some(1), &candidate),
        Err(StoreError::InvalidCandidate(_))
    ));
    assert_eq!(fs::read_to_string(&p).unwrap(), legacy);
    for field in [
        "brightness = -1",
        "brightness = 101",
        "brightness = '50'",
        "brightness = 50.0",
        "[last_confirmed.overrides.DP-2]\nbrightness = 50",
    ] {
        let bytes = format!("{legacy}\n{field}\n");
        fs::write(&p, &bytes).unwrap();
        assert!(matches!(load(dir), Err(StoreError::Corrupt(_))));
        assert_eq!(fs::read_to_string(&p).unwrap(), bytes);
    }
}

#[test]
fn restore_recovers_exact_source_after_origin_is_deleted() {
    let root = tempdir().unwrap();
    let dir = root.path();
    let origin = dir.join("café shader.frag");
    let source = "\n\u{feff}// café 🦀\r\nvoid main() { /* \"\"\" and ''' */ }\r\n";
    fs::write(&origin, source).unwrap();
    let mut candidate = profile("exact");
    candidate.shader_path = origin.to_str().unwrap().to_owned();
    candidate.shader_source = fs::read_to_string(&origin).unwrap();
    fs::write(&origin, "// changed since confirmation").unwrap();
    save_confirmed(dir, None, &candidate).unwrap();
    fs::remove_file(&origin).unwrap();
    let restored = load(dir).unwrap().unwrap().profile;
    assert_eq!(restored.shader_source.as_bytes(), source.as_bytes());
    assert_eq!(restored.shader_path, candidate.shader_path);
}

#[test]
fn source_roundtrips_at_byte_limit_and_across_toml_string_styles() {
    let root = tempdir().unwrap();
    let mut expected = None;
    let at_limit = "é".repeat(MAX_SHADER_SOURCE_BYTES / 2);
    for source in [
        "x",
        "\r\n",
        "\n\n",
        "// tabs\tand \\tabs\r\nvoid main() {}",
        "\r\"'''\"\r",
        at_limit.as_str(),
    ] {
        let mut candidate = profile("exact");
        candidate.shader_source = source.to_owned();
        expected = Some(save_confirmed(root.path(), expected, &candidate).unwrap());
        assert_eq!(
            load(root.path())
                .unwrap()
                .unwrap()
                .profile
                .shader_source
                .as_bytes(),
            source.as_bytes()
        );
    }
}

#[test]
fn revision_exhaustion_preserves_readable_profile() {
    let root = tempdir().unwrap();
    let dir = root.path();
    let path = dir.join(PROFILE_FILENAME);
    let bytes = toml::to_string(&Document {
        version: VERSION,
        revision: i64::MAX,
        last_confirmed: profile("old"),
    })
    .unwrap();
    fs::write(&path, &bytes).unwrap();
    let observed = load(dir).unwrap().unwrap().revision;
    assert_eq!(observed, i64::MAX);
    assert!(matches!(
        save_confirmed(dir, Some(observed), &profile("late")),
        Err(StoreError::RevisionExhausted)
    ));
    assert_eq!(fs::read(&path).unwrap(), bytes.as_bytes());
}

#[test]
fn stale_session_cannot_replace_newer_confirmation() {
    if let Some(dir) = std::env::var_os(CHILD_DIR) {
        let dir = Path::new(&dir);
        let observed = load(dir).unwrap().map(|s| s.revision);
        save_confirmed(dir, observed, &profile("winner")).unwrap();
        std::process::exit(73);
    }
    let root = tempdir().unwrap();
    let dir = root.path();
    // The parent session spans a second process's entire load/confirm/save cycle.
    // The second round is an identical-payload replacement, not just a content change.
    for next in [1, 2] {
        let observed = load(dir).unwrap().map(|s| s.revision);
        assert_eq!(
            subprocess(
                "tests::stale_session_cannot_replace_newer_confirmation",
                dir
            )
            .code(),
            Some(73)
        );
        let winner = fs::read(dir.join(PROFILE_FILENAME)).unwrap();
        let err = save_confirmed(dir, observed, &profile("late")).unwrap_err();
        assert!(
            matches!(err, StoreError::Conflict {expected, actual} if expected == observed && actual == Some(next))
        );
        assert_eq!(fs::read(dir.join(PROFILE_FILENAME)).unwrap(), winner);
        assert_eq!(load(dir).unwrap().unwrap().profile, profile("winner"));
    }
}

#[test]
fn successful_write_replace_and_reopen() {
    let root = tempdir().unwrap();
    let dir = root.path();
    let path = dir.join(PROFILE_FILENAME);
    assert_eq!(load(dir).unwrap(), None);
    assert_eq!(fs::read_dir(dir).unwrap().count(), 0);
    let revision = save_confirmed(dir, None, &profile("old")).unwrap();
    let mut old_handle = File::open(&path).unwrap();
    let next = profile("café with \"quotes\" and \\ slash");
    assert_eq!(save_confirmed(dir, Some(revision), &next).unwrap(), 2);
    assert_eq!(
        load(dir).unwrap(),
        Some(SavedProfile {
            revision: 2,
            profile: next
        })
    );
    assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o077, 0);
    let mut old = String::new();
    old_handle.read_to_string(&mut old).unwrap();
    assert!(old.contains("/shaders/old.frag")); // rename, not truncate-and-rewrite
    assert_eq!(fs::read_dir(dir).unwrap().count(), 1);
}

#[test]
fn corrupt_documents_are_preserved_byte_for_byte() {
    let root = tempdir().unwrap();
    let dir = root.path();
    let path = dir.join(PROFILE_FILENAME);
    let valid = "version = 1\nrevision = 1\n[last_confirmed]\nshader_path = '/shader'\nshader_source = 'void main() {}'\nselected_output = 'DP-1'\n";
    for bytes in [
        vec![0xff],
        b"garbage".to_vec(),
        b"[last_confirmed]".to_vec(),
        b"version = 1".to_vec(),
        valid.replace("revision = 1\n", "").into_bytes(),
        valid.replace("revision = 1", "revision = 0").into_bytes(),
        valid.replace("revision = 1", "revision = -1").into_bytes(),
        valid
            .replace("shader_source = 'void main() {}'\n", "")
            .into_bytes(),
        valid
            .replace("void main() {}", &"x".repeat(MAX_SHADER_SOURCE_BYTES + 1))
            .into_bytes(),
        valid.replace("'/shader'", "'relative'").into_bytes(),
        valid.replace("'DP-1'", "''").into_bytes(),
        format!("{valid}future_field = 42").into_bytes(),
        format!("{valid}[last_confirmed.render]\nfps_cap = 0").into_bytes(),
        format!("{valid}[last_confirmed.render]\nresolution = [1]").into_bytes(),
        format!("{valid}[last_confirmed.render]\nresolution = [8192, 8192]").into_bytes(),
        format!("{valid}[last_confirmed.render]\nunknown_option = 1").into_bytes(),
        format!("{valid}\n[future_table]").into_bytes(),
        vec![b' '; MAX_DOCUMENT_BYTES + 1],
    ] {
        fs::write(&path, &bytes).unwrap();
        assert!(matches!(load(dir), Err(StoreError::Corrupt(_))));
        assert!(matches!(
            save_confirmed(dir, None, &profile("next")),
            Err(StoreError::Corrupt(_))
        ));
        assert_eq!(fs::read(&path).unwrap(), bytes);
    }
}

#[test]
fn unsupported_version_wins_over_unknown_payload_and_is_preserved() {
    let root = tempdir().unwrap();
    let path = root.path().join(PROFILE_FILENAME);
    let bytes = b"# do not rewrite\nversion = 77\n[entirely_new]\nalpha = true\n";
    fs::write(&path, bytes).unwrap();
    assert!(matches!(
        load(root.path()),
        Err(StoreError::UnsupportedVersion(77))
    ));
    assert!(matches!(
        save_confirmed(root.path(), None, &profile("next")),
        Err(StoreError::UnsupportedVersion(77))
    ));
    assert_eq!(fs::read(path).unwrap(), bytes);
}

#[test]
fn refuses_a_dangling_profile_symlink() {
    let root = tempdir().unwrap();
    let path = root.path().join(PROFILE_FILENAME);
    symlink("missing", &path).unwrap();
    assert!(matches!(
        save_confirmed(root.path(), None, &profile("next")),
        Err(StoreError::Corrupt(_))
    ));
    assert_eq!(fs::read_link(path).unwrap(), Path::new("missing"));
}

#[test]
fn invalid_or_oversized_candidate_cannot_replace_confirmed() {
    let root = tempdir().unwrap();
    let old = profile("old");
    let revision = save_confirmed(root.path(), None, &old).unwrap();
    let mut too_long = profile("large");
    too_long.shader_source = "é".repeat(MAX_SHADER_SOURCE_BYTES / 2);
    too_long.shader_source.push('x');
    for invalid in [
        profile("invalid\0name"),
        profile(&"x".repeat(MAX_IDENTIFIER_BYTES)),
        too_long,
    ] {
        assert!(matches!(
            save_confirmed(root.path(), Some(revision), &invalid),
            Err(StoreError::InvalidCandidate(_))
        ));
        assert_eq!(load(root.path()).unwrap().unwrap().profile, old);
    }
}

#[test]
fn error_before_rename_leaves_old_bytes_and_cleans_staging_file() {
    let root = tempdir().unwrap();
    let dir = root.path();
    let path = dir.join(PROFILE_FILENAME);
    let revision = save_confirmed(dir, None, &profile("old")).unwrap();
    let old = fs::read(&path).unwrap();
    let err = save_impl(
        dir,
        Some(revision),
        &profile("next"),
        || Err(io::ErrorKind::Interrupted.into()),
        |_| panic!("not renamed"),
    )
    .unwrap_err();
    assert!(matches!(err, StoreError::Io(e) if e.kind() == io::ErrorKind::Interrupted));
    assert_eq!(fs::read(path).unwrap(), old);
    assert_eq!(fs::read_dir(dir).unwrap().count(), 1);
}

#[test]
fn directory_sync_error_reports_replacement_not_rollback() {
    let root = tempdir().unwrap();
    let dir = root.path();
    let revision = save_confirmed(dir, None, &profile("old")).unwrap();
    let err = save_impl(
        dir,
        Some(revision),
        &profile("new"),
        || Ok(()),
        |_| Err(io::Error::other("injected directory fsync failure")),
    )
    .unwrap_err();
    assert!(matches!(err, StoreError::DurabilityUncertain(_)));
    assert_eq!(
        load(dir).unwrap(),
        Some(SavedProfile {
            revision: 2,
            profile: profile("new")
        })
    );
    assert!(matches!(
        save_confirmed(dir, Some(revision), &profile("retry")),
        Err(StoreError::Conflict {
            actual: Some(2),
            ..
        })
    ));
}

// Re-exec one test, not a Cargo build. Only the subprocess receives the fixture directory.
const CHILD_DIR: &str = "PAPERTOY_PROFILE_STORE_TEST_CHILD_DIR";
fn subprocess(test: &str, dir: &Path) -> ExitStatus {
    Command::new(std::env::current_exe().unwrap())
        .args(["--exact", test])
        .env(CHILD_DIR, dir)
        .status()
        .unwrap()
}

#[test]
fn process_death_before_rename_keeps_old_profile_and_releases_lock() {
    if let Some(dir) = std::env::var_os(CHILD_DIR) {
        save_impl(
            Path::new(&dir),
            Some(1),
            &profile("uncommitted"),
            || std::process::exit(71),
            |_| unreachable!(),
        )
        .unwrap();
        unreachable!();
    }
    let root = tempdir().unwrap();
    let dir = root.path();
    let path = dir.join(PROFILE_FILENAME);
    let revision = save_confirmed(dir, None, &profile("old")).unwrap();
    let old = fs::read(&path).unwrap();
    assert_eq!(
        subprocess(
            "tests::process_death_before_rename_keeps_old_profile_and_releases_lock",
            dir
        )
        .code(),
        Some(71)
    );
    assert_eq!(fs::read(path).unwrap(), old);
    assert_eq!(load(dir).unwrap().unwrap().profile, profile("old"));
    save_confirmed(dir, Some(revision), &profile("later")).unwrap();
    assert_eq!(load(dir).unwrap().unwrap().profile, profile("later"));
}

#[test]
fn contender_is_busy_in_other_process_until_directory_sync_finishes() {
    if let Some(dir) = std::env::var_os(CHILD_DIR) {
        let dir = Path::new(&dir);
        assert!(matches!(load(dir), Err(StoreError::Busy)));
        assert!(matches!(
            save_confirmed(dir, None, &profile("contender")),
            Err(StoreError::Busy)
        ));
        std::process::exit(72); // also proves --exact matched and executed this case
    }
    let root = tempdir().unwrap();
    let dir = root.path();
    let contend = || {
        assert_eq!(
            subprocess(
                "tests::contender_is_busy_in_other_process_until_directory_sync_finishes",
                dir
            )
            .code(),
            Some(72)
        )
    };
    save_impl(
        dir,
        None,
        &profile("winner"),
        || {
            contend();
            Ok(())
        },
        |directory| {
            contend();
            directory.sync_all()
        },
    )
    .unwrap();
    assert_eq!(load(dir).unwrap().unwrap().profile, profile("winner"));
}
