# Last-confirmed launcher profile

`launcher.toml` stores the display target, the exact UTF-8 source confirmed for that target, the shader's original absolute path, and a revision. Restore from `profile.shader_source`, **not** from `profile.shader_path`: the file may have changed or disappeared. The store never opens the shader path, checks outputs or compiles shaders. This is not renderer pipeline TOML.

```toml
version = 1
revision = 1

[last_confirmed]
shader_path = "/home/example/shaders/Northern lights.frag"
shader_source = "void main() {}\n"
selected_output = "DP-1"
```

## Caller contract

`brightness` is an optional integer directly in `[last_confirmed]`, not in `render` or a connector override. Missing means 100%; confirming 100% omits it again. Other accepted values are 0–99 and apply uniformly to the selected output(s). Old strict readers reject and preserve a document with this field rather than silently ignoring it. Before downgrading, confirm a reset to 100% using the newer app, or keep a compatible backup. Neither opening Settings nor restoring a saved wallpaper migrates its revision.

`selected_output = "DP-1"` means `DisplayTarget::Named("DP-1")`. Every v1 string remains a literal name, including `"all"` and `"All Displays"`; reading it never rewrites the file. All Displays uses a distinct table: `selected_output = { policy = "all" }` (equivalently, `[last_confirmed.selected_output]` with `policy = "all"`). Unknown policies and extra fields require recovery. Older strict readers preserve All Displays profiles they cannot read. One profile has one shader and one audio mode. Its global render preferences may have sparse per-connector overrides. For example, `[last_confirmed.overrides."DP-1"]` with `fps_cap = 24` changes only this output’s cap. An omitted field inherits the global value; omitting the entire table means no overrides. The same bounds as global render preferences apply. A named selection keeps these assignments on disk but ignores them when launching.

Audio is a launch preference, not stream telemetry. Missing `last_confirmed.audio` means **Off**, including all older profiles; loading does not migrate or rewrite them. **System playback** persists as `audio = "system-playback"` in `[last_confirmed]`. Saving Off omits the field again. Missing `last_confirmed.recipe` means **Shader only**, and saving Shader only omits that field. **Soft Glow** persists as `recipe = "soft-glow"` and requires `audio = "system-playback"`. Unknown modes or recipes, and a recipe paired with Off, require explicit recovery. An older strict reader preserves a file it cannot interpret.

Phase 2 profiles have no render settings and read as **Native / Display rate** without migration or a write. A non-default confirmation can add the following optional table; either field can be omitted independently. Old strict readers reject and preserve a document containing this table rather than dropping settings. Restoring the defaults omits the table again.

```toml
[last_confirmed.render]
resolution = [1280, 720]
fps_cap = 30
```

Dimensions are integer pixels (1–8192 per side, at most 33,177,600 pixels total); the cap is an integer from 1 to 360. Invalid stored values require recovery, not a silent fallback.

1. `load(&dir) -> Result<Option<SavedProfile>, StoreError>` returns `None` for a missing document, otherwise `SavedProfile { revision: i64, profile: ConfirmedProfile }`. Capture `expected = saved.as_ref().map(|s| s.revision)` **before** submitting a candidate. Retain both that token and the exact submitted text for the lifetime of the request.
2. Only after the renderer confirms this active request for the selected target (aggregate READY or SWAPPED for All Displays), call `save_confirmed(&dir, expected, &candidate) -> Result<i64, StoreError>`. `None` means “must still be absent”, not an unconditional write. Success returns the new durable revision, starting at 1 and increasing even for identical content. The store does not persist drafts, requests or renderer readiness.
3. `Conflict { expected, actual }` means another session changed the profile. The winner is untouched. Reload to show the current selection; do not attach a fresh revision to the stale confirmation. Replacing the winner requires a fresh confirmation. `Busy` means a lock conflict; any retry of the same confirmation must retain its original token.

`ConfirmedProfile` requires a nonempty, NUL-free `shader_source` of at most 1 MiB, an absolute NUL-free `shader_path`, and a display target. A named target must be nonblank and NUL-free. The path and connector name are each limited to 4096 UTF-8 bytes. No field is normalized. The serialized document may occupy up to 8 MiB to allow for TOML escaping. Source syntax and output availability are the caller's responsibility.

## Filesystem and recovery contract

- Supply an existing, stable, private directory on a local Linux filesystem supporting advisory locks, atomic rename and directory `fsync`. The caller owns directory creation, XDG resolution and durability of the entry in its parent. All writers must honor the lock; this does not protect against external deletion, replacement of the directory or writers ignoring the contract.
- Lock the directory inode, not `launcher.toml`, which changes on rename. Reads use a shared lock. Saves hold an exclusive lock from existing-document validation and revision comparison through directory sync. A conflicting lock returns `Busy` without blocking.
- Unknown versions, malformed or oversized files, unknown v1 fields and non-regular entries require explicit recovery. The unreleased path-only draft lacks the required source and revision; it is not migrated by reopening the shader. Read and save preserve these files. Report the path and error rather than substituting defaults. The maximum `i64` revision remains readable but rejects updates with `RevisionExhausted` rather than wrapping.
- A save writes a private `.launcher-*` file in the directory, syncs its contents, renames it over `launcher.toml`, then syncs the directory. Pre-rename failures leave the original untouched. Abrupt exit may leave an ignored staging file, not a stale lockfile.
- `DurabilityUncertain` means rename succeeded and the new revision is visible, but persistence across power loss is unconfirmed. Reload to reconcile; do not report rollback, retry blindly, or claim durability. Successful syncs do not establish that a physical monitor displayed a frame.

## Verification

Run `cargo fmt --check`, `cargo test --locked` and `cargo clippy --locked --all-targets -- -D warnings` from this directory (add `--offline` to test and Clippy if dependencies are cached). Tests use real temporary directories and subprocesses for stale confirmations, lock contention and death before rename. The directory-sync failure is injected, not a power-loss test. No compositor, renderer or live settings are used.
