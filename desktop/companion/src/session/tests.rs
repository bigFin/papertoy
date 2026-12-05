use super::*;
use std::os::unix::fs::PermissionsExt;
use std::sync::mpsc;

#[test]
fn same_display_forwards_without_stealing_and_sessions_are_independent() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    for d in [&a, &b] {
        fs::set_permissions(d.path(), fs::Permissions::from_mode(0o700)).unwrap()
    }
    let display = OsStr::new("wayland-1");
    let primary = claim(a.path(), display, true).unwrap().unwrap();
    // No listener thread exists yet: a duplicate login must not send an activation.
    assert!(claim(a.path(), display, false).unwrap().is_none());
    let other_display = claim(a.path(), OsStr::new("wayland-2"), true)
        .unwrap()
        .unwrap();
    let other_runtime = claim(b.path(), display, true).unwrap().unwrap();
    let (tx, rx) = mpsc::channel();
    // Bound the server to one forwarded request in the test; production serves until process exit.
    let listener = primary.listener.try_clone().unwrap();
    let server = thread::spawn(move || {
        let (mut s, _) = listener.accept().unwrap();
        let mut token = Vec::new();
        s.read_to_end(&mut token).unwrap();
        tx.send(()).unwrap();
        s.write_all(&[1]).unwrap();
    });
    assert!(
        claim(a.path(), a.path().join(display).as_os_str(), true)
            .unwrap()
            .is_none()
    );
    rx.recv_timeout(TIMEOUT).unwrap();
    server.join().unwrap();
    drop((other_runtime, other_display, primary));
    assert!(claim(a.path(), display, true).unwrap().is_some());
}
#[test]
fn rejects_runtime_exposed_to_other_users() {
    let d = tempfile::tempdir().unwrap();
    fs::set_permissions(d.path(), fs::Permissions::from_mode(0o755)).unwrap();
    assert!(claim(d.path(), OsStr::new("wayland-0"), true).is_err());
}
