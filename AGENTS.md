# Notes for agents and contributors

See also `CONTRIBUTING.md` (rules for outside contributors) and `TESTING.md` (release test plan).

This repo is a macOS driver and menu-bar app for the FL2000 USB 3.0 to HDMI adapter (GPL-2.0). Read this before changing code.

## Layout

- `engine.m` / `engine.h`: the driver engine (USB, register setup, encoding, virtual display, watchdog).
- `cli.m`: command-line front end (`usbdisplay`).
- `app/main.m`: menu-bar app (`FL2000Display.app`).
- `tools/`: small diagnostic tools. Not part of the app.
- `Makefile`: builds everything. `make check` is the quick gate (see TESTING.md).

## Build

- Needs Xcode command line tools and libusb (`/opt/homebrew/bin/brew install libusb`). Use `/opt/homebrew/bin/brew`, not the Intel one under `/usr/local`.
- Build with `make`. Warnings are not allowed in new code.
- Installing into `/Applications` resets the Screen Recording permission. Ask first.
- To try a change on hardware, quit the app and run `./usbdisplay <seconds> 1080p` from a terminal. It uses the terminal's permission and leaves the installed app alone.
- Quit a running app normally. SIGTERM, SIGINT and SIGHUP shut it down cleanly; do not use SIGKILL while it is streaming.

## Branches, PRs and releases

- `main` is the only long-lived branch. Branch from it, one change per branch.
- Open a PR into `main` with `Fixes #N` when there is an issue. GitHub runs `make check` on it.
- The maintainer tries it on real hardware (TESTING.md, tiers T1 and T2), then it is squash merged. Releases need the full plan (T0 to T4).
- After a merge, check the commits you meant to ship are on `main`: a push made after the merge is not included.
- `main` has **no test switches**. Every `getenv("FL_...")` in `engine.m` is a test hook and belongs on a test branch. `make check` fails if one appears.
- Do not merge experiment code, replay code or register experiments.
- Commit only what is tested, and say in the commit message what was tested and on which link (USB 2.0 or USB 3.0).
- No history rewrites and no force pushes.

## Releases

Only when the maintainer asks.

1. Set the version in `app/Info.plist` (PR into `main`).
2. On a clean `main`: `make check`, then `make FL2000Display.app`.
3. Zip it as `FL2000 Display.app` (with the space). The in-app updater looks for that name; the Makefile builds `FL2000Display.app`.
4. Unzip the result, verify the signature, and publish it as a GitHub release tagged `v<version>` with short notes that include the results template from TESTING.md section 0.

## If libusb stops working on a new macOS

Everything the adapter needs (set-up, registers, chip events, frames) goes through libusb, which on macOS sits on Apple's older IOUSBLib interface.
Until 0.4.9 the engine could also send raw frames through Apple's IOUSBHost framework (mapped buffers, about 3% of a core less CPU). It was removed
because it gave more late frames and a rougher mode switch than libusb in every test (#56), and a second path is a second place for bugs. The last
release that has it is 0.4.9 (commit `1b7f9f5`; `git show 1b7f9f5:engine.m` and look for `iousb_open`). Frames through IOUSBHost need one fixed buffer
length, so they cannot carry the compressed formats, and the set-up still needs libusb, so bringing it back only helps if libusb's frame transfers
alone are broken. If libusb stops working altogether, the fix is a port of the control transfers and the frame path to IOUSBHost.

## Measuring

- The log is `~/Library/Logs/FL2000Display.log`. It is cleared at app start when it grows past 1 MB, so copy it before restarting.
- Count lines containing `late frame:`. The command-line tool has no timestamps, so do not search with a leading space.
- Late frames are not recorded for the first 20 seconds. A "clean" result from a shorter run means nothing.
- Uncompressed 1080p60 needs about 373 MB/s. Some USB-C converters and docks link at 5 Gbps but deliver much less, with no USB errors. Check the path before blaming the code.
- Run one case and read its output before starting a long batch.

## Source comments

- Comments state the behaviour and the licence/credit only.
- Do not describe how the driver was built, and do not say "like the Windows driver". Fresco Logic's public GPL-2.0 Linux driver may be cited with credit.

## Vendor material

- Windows driver files, disassembly and USB captures stay out of the repo and out of issues.
- Fresco's GPL Linux driver may be quoted, with credit.

`tools/check-content.sh` (run by `make check`) rejects other file types, binaries, incompatible licence notices, decompiler names and new libraries. It cannot tell where hand-written code came from, so that stays your responsibility.

## Public text (commits, PRs, issues, README)

- No hostnames, machine names, IP addresses, email addresses or personal details.
- Say "Linux desktop" or "the other computer", not hostnames.
- Grep the text for machine names before posting.
- Post or close issues, push, tag a release or open a PR only after the maintainer says so.

## Commit and PR attribution

- Commit trailers: `Co-Authored-By: <model> <noreply@anthropic.com>` and `Claude-Session: <session URL>`, as set by the session.
- PR descriptions end with the "Generated with Claude Code" line and the session URL.

## Account

- Use the GatoHusmeador `gh` login for this repo: `export GH_TOKEN=$(gh auth token -u GatoHusmeador)`.
- Push with the `gh` credential helper, not the SSH remote, so the right account is used.
