# Papertoy Settings and tray

The Linux Wayland package `.#desktop` adds **Papertoy Settings** and a tray item. The standalone renderer packages (`.#default`, `.#audio`, and `.#foreign`) do not need Rune or the desktop package. The desktop package was tested in disposable `x86_64-linux` profiles; [human desktop and physical reconnect checks](../../docs/desktop-dogfood.md) are separate.

## Install

1. **Home Manager:** Add `papertoy.url = "github:bigFin/papertoy";` to your
   flake inputs. Import the module in your Home Manager configuration, with
   `inputs` in scope:

   ```nix
   {
     imports = [ inputs.papertoy.homeManagerModules.default ];
     programs.papertoy.enable = true;
     # programs.papertoy.startInTray = false;
   }
   ```

   Enabling the module installs the flake's desktop package. Set
   `programs.papertoy.package` to use a different package or a wrapper that
   provides `bin/papertoy-desktop` and forwards `--tray-only`. The module
   installs that package for you; don't also add the default desktop package
   to `home.packages` if you're using a wrapper.

   The `papertoy-tray.service` user unit runs at graphical sign-in, not at
   boot. Home Manager may also start it when enabling it in an already
   active graphical session. Your Wayland session must
   import its Wayland environment into the user systemd manager and start
   `graphical-session.target`. PaperToy starts without opening Settings or
   restoring wallpaper. Quit leaves the service stopped until the next sign-in;
   you can still open Settings from the menu. Set `programs.papertoy.startInTray = false`
   to keep Settings but remove the unit and its managed-startup marker. The
   module never edits an app-created autostart entry, so a previously enabled
   entry can take effect again after opting out.
2. **Manual:** From this checkout, run `nix profile add .#desktop` and open
   **Papertoy Settings** from the application menu. This installs the desktop
   without a tray-at-sign-in service. Manual login restore is separate and is
   off by default; it can be enabled from Settings if you want it.

**Using the package:** Put a `.glsl` file in `${XDG_DATA_HOME:-$HOME/.local/share}/papertoy/shaders`, open **Papertoy Settings** and select a shader and display. Leave audio **Off**, then choose **Apply wallpaper**. **System playback** monitors the default playback output, not the microphone. Closing Settings hides it without stopping the wallpaper; launch Settings again to reopen it. The controller never takes over a manually started renderer.

On a compositor without wallpaper layer-shell, the Settings window still opens, but Apply cannot start a wallpaper. On Weston 16, Settings reported the missing protocol and left the profile unconfirmed. Use a compositor with layer-shell support such as Sway; changing the shader will not fix a missing protocol.

## Creating a shader

In **Library**, the preview sits beside the shader list on wide windows and
below it on narrow ones. The selected shader’s code opens below the library
controls. **Edit a copy** jumps to the source field. **Save a copy** writes a
new file to the default library without modifying the original or applying
the copy. If you try to switch shaders with unsaved edits, PaperToy asks
before discarding them.

**Live preview** is on by default in the packaged app. It follows your
selection and stops when you leave Library or hide the window.
When you edit the shader, it previews the unsaved source after you stop typing
briefly. If compilation fails, it keeps the last frame from that shader.
The silent preview can run up to 60 frames per second with a supported GPU.
Without an eligible render device it uses a slower software preview. It
doesn't use your display settings or change the running wallpaper.

Turn off **Live preview** at the top of Library to show a still instead.
Each selection renders a silent 384×216 frame of the file at a fixed shader
time of 0.75 seconds. Neither preview uses your display settings, starts audio
capture, or changes the running wallpaper.

Open **Shader render preferences** for the selected Library item to recommend
a resolution, an FPS cap, or both. A blank field leaves that choice to
Wallpaper defaults. **Save preferences** and **Clear preferences** only write
to your private profile directory; they do not edit the source or watched
folder, change the preview, or apply the wallpaper. Two files with the same
name in different folders have separate preferences. Moving or renaming a file
does not carry its old recommendation to the new path. Unsaved text stays with
that item while Settings is running.

Choose **New Shader** to start with a working amber template. Enter a file name without an extension, then edit the GLSL source. Tab and Shift+Tab move into and out of the code editor. **Save** creates a new `.glsl` in the default library (or `--shader-dir`), not in another watched folder. It never overwrites an existing file. The new row appears without selecting it or changing the wallpaper. Select it yourself and use **Apply wallpaper** when ready.

Edits stay in memory until you save or explicitly discard them. **Validate** checks the current GLSL without a file name, Save or Apply. It reports the compiler backend, keeps driver diagnostics, and distinguishes invalid GLSL from a missing or stalled compiler. Editing the source clears the old result. A successful compile and link does not promise the same result on your wallpaper driver. If Save fails, change the name or fix the folder permissions and try again. Editing existing files is not supported.

In **Library**, choose **Use as screensaver** beside the preview to save a separate copy of the selected file. This replaces `screensaver.glsl` in the companion's private profile directory (the effective `--profile-dir`, or `${XDG_CONFIG_HOME:-$HOME/.config}/papertoy` by default). The action uses the on-disk file, not editor contents or the saved wallpaper. If you have unsaved edits, discard them or save a copy and select it first. The file must meet Library's source limits; saving does not compile the shader or guarantee that it will run. Wallpaper and audio settings stay unchanged. This only supplies the shader: your desktop idle manager controls when it runs and manages display power. PaperToy does not configure idle timing or lock the session.

**Format GLSL** runs `glsl_analyzer` and updates only the editor draft. It does
not save or apply anything, and it leaves the draft alone if formatting fails
or you edit the source while it runs. Use **Validate** for compatibility
diagnostics; formatting does not fix unsupported GLSL.

The validation worker gives each compile four seconds from when it starts the helper, not from the button press. A request can wait behind a previous compile. The packaged helper uses Bubblewrap namespaces with no session sockets, sound devices, or user files mounted. Validation and still preview use pinned Mesa software rendering, without access to GPU devices. Hardware live preview gives its separate helper access to one render node and that GPU's device metadata. Namespace or EGL failures do not fall back to Wayland. From an unpackaged build, `--validator PATH` selects a helper. Supplying `--validator` twice is an error. Without that option the companion invokes its renderer with `--validate-glsl`. That direct invocation is **not** a sandbox. The CLI reads up to 1 MiB from stdin; exits are 0 (valid), 2 (fragment compile or program link error), 3 (unavailable), and 4 (oversized input).

## Building the companion from source

**Build:** `nix-shell shell.nix --run 'cargo build --locked --jobs 6'` here, or `cargo build --locked` with the Wayland/xkbcommon development libraries and Rune runtime loaders available. The executable is `${CARGO_TARGET_DIR:-target}/debug/papertoy-companion`. Its separate name preserves the Phase 1 spike binary when sharing a Cargo target. Rune and the patched crates are pinned in `Cargo.lock`.

**Inputs:** `papertoy-companion --renderer PATH --output NAME --shader-dir DIR --profile-dir DIR`. In a fresh private Wayland session, this opens Settings without starting a renderer until Apply. A repeat invocation only raises the existing window in that session. Without an override, Settings watches `.glsl` files in `$XDG_DATA_HOME/papertoy/shaders` and uses `$XDG_CONFIG_HOME/papertoy` for its private profile. XDG defaults are `~/.local/share` and `~/.config`. The profile directory must be private and owned by the launching user; use a stable local filesystem. With a saved profile the original target wins over `--output` and the renderer starts from the saved bytes, not the shader library. No installer or pipeline import is included.

## Pause and login restore

For an overnight job, choose **Turn on Quiet mode** from the tray or in
Settings. PaperToy stops its managed wallpaper, audio capture, automatic
previews, and the screensaver started by its packaged launcher. Quiet mode
stays on across sign-ins. **Turn off Quiet mode** lets the screensaver run at
the next idle interval; choose **Resume wallpaper** or **Apply wallpaper**
yourself when you want the wallpaper back. Quiet mode does not change saved
shaders or affect a standalone renderer, your screen locker, or other apps.

With Home Manager tray startup enabled, PaperToy uses the existence of
`$XDG_CONFIG_HOME/papertoy-desktop/start-in-tray-managed` to suppress automatic
wallpaper restore, including calls from a leftover app-created autostart entry.
You can still apply wallpaper explicitly from Settings. Home Manager does not
manage the writable wallpaper profile. The login restore controls below apply
to manual installations or when `startInTray` is off.

- **Pause wallpaper** stops this controller's wallpaper surfaces and recorder without changing the shader, profile, or draft. **Resume wallpaper** starts from the confirmed profile on disk, not the draft or the original shader file; shader time restarts. The same control is at the top of the window on every page, and the tray offers a shortcut when available. Closing or reopening Settings does not resume a paused wallpaper. **Quit Papertoy Desktop** stops the owned wallpaper and controller, without changing the login preference.
- **Enable login restore** is an explicit opt-in. It creates `$XDG_CONFIG_HOME/autostart/io.github.bigFin.PapertoyDesktop.desktop` (`~/.config/autostart/…` by default). It does not launch a session or change the wallpaper when clicked. This requires the desktop package installed in a stable profile: its `share` directory must be in the XDG application search path, with the matching `bin/papertoy-desktop` in that prefix. A store-only `nix run` is not a stable login command. A conflicting custom entry is not overwritten.
- An XDG-autostart-capable desktop runs the installed profile's `bin/papertoy-desktop` with **`--background`**. The entry keeps the profile symlink path rather than pinning the current store generation. When Home Manager is not managing tray startup, this restores saved source, display and audio preferences without opening Settings or taking focus. Desktops that do not process XDG autostart entries need their own equivalent session-start rule. A second background invocation leaves an existing session alone, including a paused session. A normal launcher invocation opens Settings on that controller.
- A missing or damaged profile leaves the controller idle: no wallpaper, capture, profile rewrite or focus change. Open **Papertoy Settings** to see why. If there is no usable Wayland session, the command exits with a diagnostic. On Wayland without wallpaper layer-shell support, Settings remains usable and explains the renderer failure.
- **Disable login restore** removes the app-created entry without stopping a running wallpaper. Before removing or reverting the desktop package, disable login restore, then Quit. To clean up after an uninstall, inspect that single autostart file and remove it if it is the Papertoy entry. Do not delete the shader library or `papertoy/launcher.toml`.

## Back up, roll back or uninstall

1. **Before upgrading**, quit the controller and copy `${XDG_CONFIG_HOME:-$HOME/.config}/papertoy/launcher.toml` to a private backup location if it exists. Keep the exact file labeled with the working package generation. It contains the last confirmed settings and shader source, not the whole shader library. Keep the original `.glsl` files too.
2. **To revert an installed package**, turn off the configured startup method, then quit. For Home Manager, set `startInTray = false` before switching to a package that does not support `--tray-only`. For a manual install, disable login restore in Settings. In a dedicated Nix profile, `nix profile rollback --profile "$profile"` switches the **whole Nix profile** to its previous generation; `profile` must name that specific profile. It does not roll back the user's `launcher.toml`. Do not roll back a shared profile unless you intend to revert its other changes too.
3. **If the older app shows “Recovery needed,”** quit without applying anything. In the tested downgrade, the old version refused the newer `overrides` field, launched no renderer and left the file untouched. **Copy the newer `launcher.toml` separately and verify the copy before restoring anything.** Then copy the known-good older backup into the original location and reopen Settings. With no compatible backup, return to the version that wrote the file rather than deleting it or stripping fields. Never delete shaders or clear the config directory as a recovery step.
4. **To uninstall instead**, quit and set `programs.papertoy.enable = false` if you installed with Home Manager. For a manual install, disable login restore first, quit, then remove just the desktop package from its profile. Removing the package does not delete the saved profile, backup or shaders.

## Displays

Settings uses **Osaka Jade Transparent**, based on OpenCode Rune's Osaka Jade palette. Dark mode lets a little of the wallpaper show through; light mode and reduced transparency use an opaque background. On Linux, you can also launch Settings with `RUNE_REDUCE_TRANSPARENCY=1`.

In **Manage folders → Add bundled shaders**, try **Pipes**, a retro screensaver with growing copper, teal, and violet tubes. Keep audio **Off** for Pipes. **Tidelines** is the audio-reactive example; choose **System playback → Shader only** to see the shader's own response to playback. Adding the folder does not change your wallpaper.

**Wallpaper brightness** takes a whole percentage from 0 to 100. Open it with Return, Tab to the percentage field and type a value, or choose **Reset to 100%**. Neither takes effect until **Apply wallpaper**. A named target changes only that output; **All Displays** uses the same brightness on every output. Brightness multiplies the final wallpaper RGB, after playback effects; it does not change monitor settings, opacity, the shader source, or the fixed Tidelines still.

Applying a changed brightness stops the old renderer before starting its replacement. Expect a brief interruption and a restart of shader time. If the new shader fails to start, Settings attempts to restore the saved wallpaper, including its old brightness, and reports the outcome. It never confirms the failed draft. If the saved profile itself needs recovery, follow the backup instructions above.

Select **All Displays** to use one shader across outputs, or select a named Wayland output. **Native** or **Custom** (`widthxheight`) sets the render buffer, not the monitor mode. **Display rate** follows compositor pacing; **FPS cap** limits it to 1–360. These are the Wallpaper defaults.

1. **Use shader preferences** (the default) uses the selected shader's saved
   recommendation independently for size and rate. Each missing field uses the
   corresponding Wallpaper default.
2. **Override with display defaults** ignores the shader recommendations.
3. For either choice, explicit per-display assignments take priority for that
   connector. With All Displays selected, open **Overrides**, choose a
   connector, and set **Custom** or **FPS cap**. **Inherit size** and **Inherit
   rate** independently follow the effective global values; selecting both
   removes the saved assignment on Apply. **Defaults** returns to global
   editing. Editing an override never selects or excludes a display. The
   assignment is kept for a disconnected name; a different name at the same
   geometry gets no assignment.

Only **Apply wallpaper** passes the resolved preferences to the renderer. All Displays launches one managed child with `--all-displays`, any effective global `--resolution WxH` / `--frame-rate N`, one private `--render-override SIZE:CAP:NAME` argument pair per assignment, the selected audio flag, then the shader snapshot. Empty SIZE or CAP inherits its global value; the rest is the literal connector name. A named target uses the original argument shape: audio flag, `--output NAME`, effective `--resolution` and `--frame-rate` flags, then the snapshot. Another connector with the same geometry never inherits a named selection. The companion does not enumerate a connector list to simulate All Displays.

Changing the output, resolution, or cap stops the owned renderer before starting its replacement; a visible gap or failure is possible. A failed launch does not replace the saved profile; Retry can restore that profile from its original source snapshot. Recovery refreshes settings you haven’t edited and leaves your unapplied edits in the draft. Unchanged display and audio settings allow shader-only Apply to use the existing managed process. Successful restores do not rewrite the profile. Older profiles without render preferences use Native and Display rate.

### Local render preferences format

`render-preferences.toml` lives beside, but is independent of, `launcher.toml`
in the private profile directory. An example:

```toml
version = 1

[shaders."/home/example/shared/Tidelines.glsl"]
fps_cap = 30

[wallpaper]
policy = "use-shader" # or "override"

[wallpaper.defaults]
resolution = [1280, 720]
```

The shader keys are exact absolute UTF-8 source paths, not basenames or file
contents. Both `resolution = [width, height]` and `fps_cap` are optional and
use the same limits as Display settings. Clearing both fields removes that
entry. `wallpaper` is optional: until needed, Wallpaper defaults are seeded
from the existing confirmed profile. Apply saves the Wallpaper policy and raw
defaults here before submitting an effective render choice that would otherwise
replace those defaults, or when changing a policy/defaults record that already
exists. These UI choices can persist even when the renderer fails; the
launcher revision and snapshot do not advance unless the wallpaper is
confirmed. Restore and Retry use the exact resolved render values in the
confirmed launcher (or the already resolved, parked Apply when waiting for
an output), not the latest recommendations.

Other modes can add independent optional top-level tables and use the
field-by-field resolver in `desktop/companion/src/render_preferences.rs` with
their own defaults. Unsupported or malformed preferences are not overwritten.
An older reader that does not recognize a new table refuses to edit the file.

## Audio

**Off** opens no recorder and clears the playback effect. It is the default for profiles with no audio field. **System playback** requests the default output monitor, never a microphone. Under **Playback effect**, **Shader only** leaves the shader’s own audio response unchanged. **Soft Glow** adds a fixed glow, saturation and contrast lift driven by playback, even on shaders that don’t use audio uniforms. Choose an effect, then **Apply wallpaper**. Drafting neither restarts the wallpaper nor opens capture. Applying a changed mode or effect replaces the renderer, with the same interruption and recovery rules as changing displays.

The companion passes `--no-audio` or `--audio-reactive`. Soft Glow adds the private argument `--audio-recipe soft-glow` before the snapshot path; the renderer owns the single `glow_grade` pass at strength 0.70. There is no effect import, device override, microphone selector, live update, or tray audio action. Restore uses the confirmed mode, effect and exact saved source, not the library file. A wallpaper confirmation means the renderer swapped a frame; it does not show whether a playback stream was available. Missing PipeWire, recorder or sink can leave the wallpaper running without audio input.

A native regression fixture, `tests/desktop-audio-recipe.py`, takes the same arguments as `tests/desktop-audio.py`. It compares a stationary shader during silence, a generated tone on a private synthetic sink, and silence after the tone. No live audio or desktop configuration is needed.

## Apply and recovery

- After launch restores a wallpaper, applying display, brightness, or audio changes keeps the saved shader, even if its original file changed or is missing. Choose a shader in **Library** to apply the current bytes from a file instead.
- Selecting a file edits only the draft. Apply snapshots its source once (regular file, UTF-8, 1 MiB maximum). A single worker owns the renderer and revision token; the Rune thread can change the draft or hide Settings without blocking. A second Apply during an active request is ignored. An old UI result or wire ID cannot confirm a different request.
- Cold start passes a private temporary copy to one owned child and waits for READY. A subsequent shader-only Apply with the same output, render preferences and audio mode sends the snapshot over the child's stdin and waits for SWAPPED. Only then can the worker atomically save that snapshot through `../profile-store` and send FINALIZE. Rejection leaves the previous process, wallpaper and profile alone. A successful EGL swap is **not** proof of physical presentation.
- If saving fails before rename, a running trial gets ROLLBACK. A conflicting writer's file is reloaded and its revision shown; replacing it needs a fresh Apply. An uncertain post-rename directory sync stops the trial child, reports the visible revision without claiming durability, and offers Retry to restore rather than write again.
- Each v1 request/reply has an eight-second deadline, an exact header and a transaction ID. Stderr drains separately to a 4 KiB tail. A fatal protocol error, timeout or child death invalidates those pipes; only the owned renderer process group is stopped, including its recorder helper. No automatic crash restart: Retry reloads the saved profile. With no confirmed profile, choose a shader and apply it again.
- A `WAITING_FOR_OUTPUT` startup reply keeps the exact request and revision in memory. A terminal `OUTPUT_LOST` instead discards any in-flight trial: Retry reloads the profile on disk. Settings names the connector for a named selection; for All Displays it says **Waiting for display** without inventing a missing connector. Neither condition triggers an automatic restart.
- Before READY or SWAPPED, the child waits for a Wayland sync on its own connection after the successful EGL swap. If the compositor has removed the bound output by that fence, the child reports loss instead of acknowledging the candidate. A later disconnect cannot undo a profile already saved, even if FINALIZE has not completed. This does not guarantee physical presentation or continued display availability.
- A corrupt or unsupported profile is not rewritten. Inspect the reported `launcher.toml` and follow [Back up, roll back or uninstall](#back-up-roll-back-or-uninstall) before replacing anything.

## Native gate

Run from the repository root with the tools/environment in `spikes/001-desktop-handoff/smoke.md`. Use the renderer built from the managed sources (not an older standalone-only binary). The test creates its **own** XDG/profile directories, D-Bus session, virtual pointer, compositor, and software-rendered target. `--evidence` must be a fresh path. Do not launch the companion on the live desktop to run this test.

```sh
python3 tests/desktop-transaction.py --renderer "$renderer" \
  --companion "$CARGO_TARGET_DIR/debug/papertoy-companion" \
  --egl-vendor "$mesa/share/glvnd/egl_vendor.d/50_mesa.json" \
  --vulkan-icd "$host_mesa/share/vulkan/icd.d/lvp_icd.x86_64.json" \
  --evidence "$TMPDIR/pt-desktop-transactions-new"
```

The native gate clicks real Rune buttons, samples Grim pixels outside Settings, captures errors, holds the first cyan EGL swap, checks profiles and PIDs, and restarts without the original file. It also checks deletion before Apply, a duplicate Apply with a changed draft, a stale profile revision, injected directory-sync failure followed by read-only Retry, and a missing named target. It does not physically unplug a display, simulate power loss, exercise the full crash/timeout/interruption matrix, or repeat Phase 1's native tray/activation checks on this binary. `tests/managed-apply.py` is the v1 wire contract and independent renderer gate.

Run `python3 tests/desktop-audio.py` with the same arguments and a fresh evidence directory to test the actual Settings controls against a private PipeWire server, WirePlumber policy, synthetic stereo sinks and synthetic sources. The fixture monitors node and link events throughout, including switching Off with a stalled recorder; it does not use a real microphone or the user's audio configuration. It needs the PipeWire and WirePlumber CLI tools, SPA audiotestsrc and `stdbuf` in addition to the native GUI fixture tools.

Run `python3 tests/desktop-displays.py` with the same four executable/driver flags and its own fresh `--evidence` path. This test additionally needs `wtype`. It selects a real second output in Settings, verifies native and custom attached `wl_shm` buffers on mixed scales, measures capped attach intervals, checks same-PID shader switching, and retries both a failed replacement and a missing saved name after restart. A new connector at identical geometry models a rename; this is not physical hotplug, loss of every output, or disconnect during an in-flight Apply.

`python3 tests/desktop-render-preferences.py` takes the same flags and needs
`wtype`. It exercises Library Save and Clear, duplicate shader names, both
Wallpaper policies, per-output precedence, explicit Apply, and restoring the
last confirmed choices after restart and a failed renderer replacement.

`tests/desktop-output-loss.py` uses the same flags plus the private audio fixture tools. It removes the named output before releasing a real candidate EGL swap, and separately removes every virtual output while idle. `--case after-save` removes the target after a real profile directory sync but before FINALIZE. The expected Retry pixels and saved revision differ on the two sides of the disk decision.

`tests/desktop-lifecycle.py` accepts the same four executable/driver flags plus `--case pause`, `--case login`, `--case tray` or `--case services` (stop the private tray host, then the private session bus, while Settings is hidden). Pass `--package /nix/store/…-papertoy-desktop-…` to install the actual package into a disposable profile: `--companion` and `--renderer` must then name its exact referenced executables. The login test dispatches the explicitly enabled entry through GIO on a **private** bus/compositor, not through the user's login services. It needs `gio`, `foot` and `busctl`; tray testing also needs `swaybar` and `wtype`. `tests/desktop-unsupported.py` needs Weston with its Wayland backend and kiosk shell; it exercises actual Settings inside Weston nested in the same private Sway fixture.
