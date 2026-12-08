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

## Match the lock screen

For a matching lock background, give the locker a still image from the shader
using the locker's normal image setting. Prepare the image before locking and
keep a fallback image; a failed or slow render must not delay locking.
Showing a live animation **while locked** needs support in the locker. An
ordinary PaperToy overlay cannot draw onto its lock surface.
