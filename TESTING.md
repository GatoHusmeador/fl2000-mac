# Testing

Hardware tests need the adapter and a monitor, so they can't run in CI. This file says what to run before a release.

## 1. Automatic gate: `make check`

Run from the repo root. It must pass before anything else.

1. Builds `engine.o`, `usbdisplay`, the app and the tools with `-Wall`, and fails on any warning in `engine.m` or `cli.m`.
2. Fails if `engine.m` or `cli.m` contains a test switch (`getenv("FL_`). Test switches belong on the test branch only.
3. Fails if a tracked file contains a machine-name list from `tools/private-words.txt` (create that file locally; it is not committed).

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

Watch the TV while H2 runs: a stall should look like a short flicker, not a long black screen.

## 3. What the logs must show

- Each stall: `!! USB stall #n`, then `picture back N ms` (fast watchdog) or `restarting stream`.
- No `hashcheck` or `replay` lines (test code only).

## 4. Adding a test

- Put a hardware check in the table above, with a pass condition you can see on screen or in the log.
- Put a pure-software check in `make check`, not in a shell script that depends on a machine.
