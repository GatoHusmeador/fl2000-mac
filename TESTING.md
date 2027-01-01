# Testing

Hardware tests need the adapter and a monitor, so they can't run in CI. This file says what to run before a release, how to run it, and how to compare two builds.

## 0. Release test plan

A release is cut only when every tier below has passed on the build that will ship (the exact commit, built with `make release-zip`, and the zip it makes is the one to attach). After publishing, use **Check for Updates** in the previous release and confirm that it installs the new one. Write the results into the release notes or the release issue using the template at the end of this section.

| Tier | What | Who | Gate |
|---|---|---|---|
| T0 | `make check` (section 1), and the pure-software tests under `make check` as they are added (section 5) | CI and the author | Must pass; fixes go in the PR |
| T1 | Smoke on a USB 3.0 port: H1, H5, H8, H9 | Maintainer | All pass |
| T2 | Checks for what the change touched (matrix below) | Maintainer, author reports what they ran | All listed checks pass |
| T3 | Soak: the installed build runs for at least 24 hours of normal use. Read the log at the end (section 3) | Maintainer | No restart loop, no `could not create the virtual display` streak, stall rate no worse than the previous release (below) |
| T4 | A/B against the previous release, only when the change touches the USB path, buffering, the watchdog, or frame timing (section 6) | Maintainer | No worse on late frames and hard stalls per hour |

If T1 or T2 fails, fix and start the tiers over for the new commit. If only T3 or T4 fails, do not release; open an issue with the log and the numbers.

### Which checks for which change

| The change touches | Run in T2 |
|---|---|
| USB transfers, queue depth, buffers, the watchdog | H1, H2, H4, H9, H11, H13, H19, and T4 |
| Registers, timing, resolution list, EDID | H1, H2, H3, H7, H10 |
| Compression or GPU encoding | H2, H18, and a soak with compressed frames (`./usbdisplay 1800 1080p c24`) |
| Weak-link step-down, fallback modes | H11, and T4 with forced switches |
| Sleep, wake, lock, display sleep, virtual display | H6, H14, H20, H21, H12 |
| Updater or installer drive | H16, H17 |
| App menu or settings | H8, H12, plus the menu item changed |
| Audio | H1 with audio on, and a 10-minute audio check by ear |
| Docs or comments only | T0 only |

### Results template (paste into the release notes)

```
Commit:
Mac / macOS:
Adapter and link (USB 3.0 direct, hub or dock, USB 2.0):
Monitor:
T0: pass
T1: H1 H5 H8 H9  pass / fail
T2: (checks run)  pass / fail
T3: hours run, late frames per hour, hard stalls per hour, CPU of one core
T4: (if it applied) A runs, B runs, numbers
Notes:
```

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
| H16 | Unplug and replug the adapter's USB cable with the installed app running, after `tccutil reset SystemPolicyRemovableVolumes com.gatohusmeador.fl2000display` | `mount refused`, then `ready: mount refused` in the log, and no eject; the drive never appears in Finder; no prompt about removable volumes |
| H17 | A build with an older version number, `lastupdatecheck` cleared, started while the display comes up | After 20 s a popup offers the newest release; the display comes up even while the popup is open; Skip This Version stops it asking |
| H18 | `make gpu-test` (no adapter), then on a weak link `./usbdisplay 120 1080p comp` | 32 of 32 cases pass; the log says `GPU conversion on (compressed 24-bit)`; a still and a moving picture look right; CPU use is far lower than before |
| H19 | USB 2.0: replug the adapter eight times in a row with the app running | Every start brings the picture up with no stall; each replug logs `mount refused` before `adapter set-up begins`, with no eject and no `failed start` |
| H20 | Turn all displays off (screen sleep) for 10 minutes with the app running, then wake | The log has no repeating `start failed` lines; at most one restart; the Mac can sleep (see #54) |
| H21 | Lock the screen for a minute, then unlock | The extra display stays; no `screen unlocked: restarting the stream` for a healthy stream (see #55) |
| H22 | Start the app with a 1 MB log already in place, twice | The old log is kept (rotated), not deleted |
| H23 | An HDMI adapter without an IT66121 (for example XTREME XHV1-1056-BLK), USB 3.0, auto mode | The log says `no IT66121 on this adapter`, then `adapter up`; the picture is stable. On an adapter with an IT66121 that line never appears |

Watch the TV while H2 runs: a stall should look like a short flicker, not a long black screen.

## 3. What the logs must show

- Each stall: `!! USB stall #n`, then `picture back N ms` (fast watchdog) or `restarting stream`.
- No `hashcheck` or `replay` lines (test code only).
- After a soak (T3): no run of `start failed: could not create the virtual display` lines, no stream restart more often than every few minutes without a cause, no `screen unlocked: restarting the stream` for a stream that was healthy, and no stall counter that is huge or negative.
- Copy the log before restarting the app; it is trimmed at 1 MB.

## 4. Baselines (fill in at each release)

Measure on a USB 3.0 direct port, 1080p60 raw, HDMI audio on, 20 minutes, after the first 20 seconds. Count `!! USB stall #` (hard stalls) and `late frame:` lines; read CPU from the `process CPU` lines of `./usbdisplay`.

| Release | Hard stalls per hour | Late frames per hour | CPU of one core | Notes |
|---|---|---|---|---|
| 0.4.9 (libusb) | | | | |

## 5. Software tests without the adapter

`make check` runs `tests/unit_test.m` (also `make unit-test`). It includes `engine.m`, so it can reach the engine's static functions, and needs no adapter and no GPU.

Covered today:
- Version comparison used by the updater (`app/version.h`).
- Mode selection from a made-up EDID, no duplicates, fallback-only modes hidden, the USB 2.0 limit.
- The weak-link step order for each "When the connection is weak" choice.
- Stalled streams, with the USB calls faked: transfers still in flight are not sent again, a stall is not read as a weak link, and when a full restart is asked for.
- The compressed stream: the engine's run writers and black start frames, read back by a small decoder (every pixel, the ending, the padding). Which pixels join a run is decided on the GPU, so that part is `make gpu-test`.
- The log limit: kept up to 1 MB, removed above it.
- The stall counters: one count per stall, and late-frame counts that start from zero with each stream.

Still to add (each is a good first contribution; use made-up data, never a captured EDID that carries a serial number):
- Log rotation that keeps the old file (the app removes it today).

When you add a test, break the code on purpose once and check the test fails.

## 6. Comparing two builds (A/B)

Used when a change might alter timing or reliability. This is the method that found the IOUSBHost problem (#56).
1. Change one thing between A and B; same Mac, adapter, cable, monitor, content and settings.
2. Run one case first and read its real output (late-frame lines, `USB stall` lines). Only then start the batch.
3. Alternate the order A B B A (or A B A B) so warm-up and time of day do not favour one side, and wake the displays before each run (a sleeping display makes the virtual display fail, see #54).
4. Count per run: hard stalls, late frames (and which were real stalls), CPU. For a forced mode switch, use at least 48 switches per side.
5. Report the counts and a two-sided p-value, and say when the numbers are too small to settle it.
Test switches for forcing switches or choosing a path live in a scratch copy, never on `main`.
Run a test build of the app with `make test-app`: it is named "FL2000 Display - Test Build" and has its own bundle identifier, so its Screen Recording permission (allowed once in System Settings) is kept apart from the installed app's. Quit the installed app first: only one program can hold the adapter.

## 7. Adding a test

- Put a hardware check in the table in section 2, with a pass condition you can see on screen or in the log.
- Put a pure-software check in `make check`, not in a shell script that depends on a machine.
