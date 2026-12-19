# Testing

Hardware tests need the adapter and a monitor, so they can't run in CI. This file says what to run before a release.

## 1. Automatic gate: `make check`

Run from the repo root. It must pass before anything else.

1. Builds `engine.o` and `usbdisplay`, and compiles `engine.m`, `cli.m` and `app/main.m` with warnings as errors.
2. Fails if `engine.m` or `cli.m` contains a test switch (`getenv("FL_`). Test switches belong on the test branch only.
3. Fails if a tracked file contains a word listed in `tools/private-words.txt` (create that file locally; it is not committed).
4. Runs the unit tests (`make unit-test`, `tests/unit_test.m`): version comparison for the update check, the modes built from a made-up EDID (including the USB 2.0 limit), and the order of the weak-link steps for each "When the connection is weak" choice. They need no adapter and no GPU.
5. Runs `tools/check-content.sh`: file types, binaries, licence notices, decompiler names and new libraries.

GitHub runs the same target on every PR and on `main`.

## 2. Hardware checks (manual, before a release)

Record the result of each in the release notes or the issue.

| # | Check | Pass when |
|---|---|---|
| H1 | USB 3.0 port, auto mode, 1080p60 raw | Picture is stable for 10 minutes, no stall lines in the log |
| H2 | USB 2.0 link (cable or hub), auto mode | 720p60 compressed is the default; picture stable for 30 minutes |
| H3 | USB 2.0 link, pick 800x600 then 1080p30 | Both show a picture; 1080p60 is not offered |
| H4 | USB 2.0 link, stall recovery | Each stall line is followed by "picture back" within about 150 ms |
| H5 | Unplug and replug the adapter | App recovers without a relaunch or reports a clear error |
| H6 | Sleep and wake | Picture returns; sleep/wake lines are in the log |
| H7 | Change the display resolution in System Settings | App follows within a few seconds |
| H8 | Quit from the menu | No orphan processes; the adapter can start again |
| H9 | USB 3.0, 1080p60 raw, 5 minutes of normal use | A few late frames a minute at most; the queue starts at 2 and settles |
| H10 | Turn Night Shift on and move its slider | The adapter's screen follows and matches the other displays by eye |
| H11 | USB 3.0 through a slow path, 1080p; repeat for each "When the connection is weak" choice, with a still desktop too | `link check:` below 57, then `weak link: sending ...`; macOS still shows 1080p; sound plays |
| H12 | Quit while the display is still starting (menu, and SIGTERM), at a few different moments | The app exits once start-up finishes; it never freezes; the log shows `quitting` then `stopped` |
| H13 | USB 2.0, start at 720p and at 800x600, a few times each | No `!! USB stall` line after start-up |
| H14 | Sleep the Mac for a long time (overnight), then unlock | The picture returns within about 20 s of unlocking; a later `wake` report does not restart it |
| H15 | Pull the HDMI cable, wait, plug it back; TV standby; start with the cable out, then plug it in | Display removed, then back within about 15 s; standby changes nothing; with the cable out the menu says it is waiting for a monitor |
| H16 | Unplug and replug the adapter's USB cable with the installed app running, after `tccutil reset SystemPolicyRemovableVolumes com.gatohusmeador.fl2000display` | `installer drive: ejected` in the log; no prompt about removable volumes |
| H17 | A build with an older version number, `lastupdatecheck` cleared, started while the display comes up | After 20 s a popup offers the newest release; the display comes up even while the popup is open; Skip This Version stops it asking |
| H18 | `make gpu-test` (no adapter), then on a weak link `./usbdisplay 120 1080p comp` | 32 of 32 cases pass; the log says `GPU conversion on (compressed 24-bit)`; a still and a moving picture look right; CPU use is far lower than before |
| H19 | USB 2.0: replug the adapter, then start the app or `./usbdisplay 25` eight times in a row | Every start brings the picture up with no stall; the installer drive is ejected once, a few seconds after the first picture, and never on later starts |

Watch the TV while H2 runs: a stall should look like a short flicker, not a long black screen.

## 3. What the logs must show

- Each stall: `!! USB stall #n`, then `picture back N ms` (fast watchdog) or `restarting stream`.
- No `hashcheck` or `replay` lines (test code only).

## 4. Adding a test

- Put a hardware check in the table above, with a pass condition you can see on screen or in the log.
- Put a pure-software check in `make check`, not in a shell script that depends on a machine.
