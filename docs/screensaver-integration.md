# Use PaperToy with an idle manager or screen locker

PaperToy can render an animated screensaver on a Wayland desktop that supports
layer shell. Your idle manager starts and stops it. Your screen locker still
locks the session, handles authentication, and decides what appears while
locked. A PaperToy overlay is **not** a screen lock.

## Run it only while idle

Choose a standalone GLSL file and replace the path and output name below.
Try it in a terminal first and stop it with `Ctrl+C`. The `--screensaver`
flag requires `--no-audio` and explicit outputs with `layer=overlay`.

```sh
papertoy --screensaver --no-audio --output 'id=eDP-1,layer=overlay,frame-rate=30' \
  "$HOME/.config/papertoy/screensaver.glsl"
```

`--screensaver` lets a managed PaperToy wallpaper stop drawing
animation frames on each display after the overlay submits its first frame.
It keeps the wallpaper's last buffer and resumes the same wallpaper when the
overlay closes or crashes. Other displays, standalone renderers and ordinary
overlays are unaffected. Add a separate `--output` argument for each display
you want to cover. If the renderer cannot share coverage information, the
screensaver still works and the wallpaper keeps drawing.

Add `--dismiss-on-input` to have PaperToy exit on a key or pointer button
press, scroll, touch down, or pointer movement more than 8 logical pixels
from its first motion position. Input is ignored for 500 ms after startup.
If a seat sends input during that window, PaperToy uses the first event's
Wayland timestamp and the time remaining to mark the end of grace on that
seat's clock. An event stamped before that deadline is ignored even if it
was queued and delivered later. If a seat's first event is delivered after
grace, there is no timestamp to anchor against, so PaperToy uses the local
startup timer alone.
Without the flag, the overlay remains click-through and does not take keyboard focus.

For automatic startup, put that command in a **separate user service** that
your idle manager starts when idle and stops on input. Use the absolute path
to your installed `papertoy` executable in the service. Stop that service
rather than killing processes by name, so the idle manager doesn't touch
your wallpaper. Keep the session's existing
lock and suspend actions independent of the screensaver. To run only on
external power, configure that policy in the idle integration and have it
stop the overlay on unplug, not just check power before launch.

## Match the lock screen

For clients that generate lock images, the renderer can export a single frame:

```sh
papertoy --export-still-glsl 1920 1080 < shader.glsl > frame.bin
```

The output is **not a PNG**. Read the `papertoy-still/1 1920 1080 rgba8`
header line, then encode the remaining RGBA bytes in a format your locker
accepts. Generate the image before locking, configure your locker separately,
and keep a fallback image. Only the locker can display content on its lock
surface. For graphical controls, see [RunePaper](https://github.com/bigFin/runepaper).
