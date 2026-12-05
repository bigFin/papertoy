# Desktop dogfood — not run

Neither the human checks nor the physical cable test below has been run. Private compositor, PipeWire and launcher tests do not establish what a person sees, hears or can operate on a real desktop. Wait for the user's approval of the machine, test account and candidate before installing anything, changing login settings or unplugging a monitor. Use a disposable profile and test shaders; leave the production setup alone.

## Human desktop session

- [ ] Open **Papertoy Settings** from the app menu. Using only the keyboard, choose a shader and display, keep audio **Off**, and apply. Check visible focus, screen-reader names and status announcements, light/dark contrast, enlarged scale and reduced-motion behavior. Record anything unreachable, clipped or unexpectedly moving.
- [ ] Hide Settings and reopen it from the menu. Test **Pause wallpaper** and **Resume wallpaper** with and without a tray; Pause should release the wallpaper, Resume should restore the confirmed shader. If testing **System playback**, use a test track, verify only output-monitor channels are connected, then Apply **Off** and check the recording stream disappears.
- [ ] With explicit login-test approval, enable login restore in the test account. Log in again: the saved wallpaper should return without opening or focusing Settings. Reopen from the launcher, disable login restore and quit. Check a subsequent login does not restart it.

## Physical cable reconnect

- [ ] On an approved two-monitor setup, record both connector names and select only the external display. With audio Off, apply a recognizable test shader, then unplug **its physical cable**. Check the wallpaper does not move to the other monitor; record the status shown in Settings.
- [ ] Reconnect the cable, record the name actually reported, and use **Retry** if offered. For the same name, check the confirmed shader and saved render settings on the physical panel and that the other screen stays untouched. A different name must not inherit the old assignment. Record whether Retry was needed; do not count a virtual disconnect or a screenshot alone as a cable pass.

Record the candidate generation, compositor, tray and monitor setup, expected versus observed behavior, and pass/fail/skip for each item. Finish by disabling login restore, quitting and removing only the test package; keep the profile and shader backups as described in the [recovery guide](../desktop/companion/README.md#back-up-roll-back-or-uninstall).