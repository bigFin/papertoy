# Use PaperToy with an idle manager or screen locker

PaperToy can render an animated screensaver on a Wayland desktop that supports
layer shell. Your idle manager starts and stops it. Your screen locker still
locks the session, handles authentication, and decides what appears while
locked. A PaperToy overlay is **not** a screen lock.

## Pick a screensaver

In PaperToy Settings, select a shader in **Library** and choose **Use as
screensaver**. This saves a separate copy of the selected shader as
`screensaver.glsl` in the companion's profile directory. The default directory
is `$XDG_CONFIG_HOME/papertoy` (usually `~/.config/papertoy`); if the launcher
passes `--profile-dir`, use that directory instead. Applying wallpaper, editing
the original shader, or changing a preview does not replace this copy.

An idle manager can also use a regular `.glsl` file directly. You don't need
PaperToy Settings running for either setup.

Save a shader's preferred render size and frame-rate cap in **Library**.
Under **Settings → Screensaver**, choose whether to use those preferences or
use only the Screensaver defaults. If you use shader preferences, any field
the shader leaves blank falls back to its Screensaver default. Wallpaper has
its own settings and applies independently. Changing a recommendation
doesn't replace the saved shader bytes. Older selections and filesystems
that can't keep the Library link still use the Screensaver defaults.

## Run it only while idle

Try the command below from a terminal first so you can stop it with `Ctrl+C`.
Replace the output name and shader path. This runs the command-line renderer,
not the Settings launcher.

```sh
papertoy --screensaver --no-audio --output 'id=eDP-1,layer=overlay,frame-rate=30' \
  "$HOME/.config/papertoy/screensaver.glsl"
```

`--screensaver` lets PaperToy Settings' managed wallpaper stop drawing
animation frames on each display after the overlay submits its first frame.
It keeps the wallpaper's last buffer and resumes the same wallpaper when the
overlay closes or crashes. Other displays, standalone renderers and ordinary
overlays are unaffected. Add a separate `--output` argument for each display
you want to cover. If the renderer cannot share coverage information, the
screensaver still works and the wallpaper keeps drawing.

For automatic startup, put that command in a **separate user service** that
your idle manager starts when idle and stops on input. Use the absolute path
to your installed `papertoy` executable in the service. Stop that service
rather than killing processes by name, so the idle manager doesn't touch
your desktop wallpaper or PaperToy Settings. Keep the session's existing
lock and suspend actions independent of the screensaver. To run only on
external power, configure that policy in the idle integration and have it
stop the overlay on unplug, not just check power before launch.

If you installed PaperToy Settings, its `papertoy-screensaver` command can
open the saved selection and start the matching renderer without opening
Settings or the tray. Pass the profile directory and a fallback shader as
absolute paths, and pass each active output separately:

```sh
papertoy-screensaver --profile-dir "$HOME/.config/papertoy" \
  --fallback /path/to/Pipes.glsl --output eDP-1
```

It uses the fallback only when there is no saved screensaver. It never starts
wallpaper, changes display power, or locks or unlocks the session.

The packaged launcher honors **Quiet mode** for the same profile, even when
the tray is not running. New idle launches skip rendering, and a running
overlay closes when you turn Quiet mode on. Turn it off in the tray or
Settings when you want the next idle launch to run. Direct `papertoy`
commands do not consult the profile and are not stopped. Quiet mode does not
infer whether a connected monitor is powered on.

## Match the lock screen

Save the still's resolution under **Settings → Lock screen**. Select a shader
in **Library** and choose **Export lock-screen still**. The packaged app saves
an opaque PNG as `lock-screen.png` in its profile directory and shows the
path when it finishes. You can cancel a slow export or retry at a smaller
size; a failed or cancelled export leaves the previous PNG in place.

To use the PNG, point your locker to it using the locker's normal image
setting. Export does not change the existing lock background, wallpaper, or
screensaver. Keep a fallback image and never run the export during locking.
A still has no frame-rate setting. Showing a live animation **while locked**
needs support in the locker; a PaperToy overlay cannot draw on its lock
surface.
