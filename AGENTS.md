# Notes for agents and contributors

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

## Branches, PRs and releases

- `main` is the only long-lived branch. Branch from it, one change per branch.
- Open a PR into `main` with `Fixes #N` when there is an issue. GitHub runs `make check` on it.
- The maintainer tries it on real hardware (TESTING.md), then it is squash merged.
- Releases are a tag on `main` with short notes.
- `main` has **no test switches**. Every `getenv("FL_...")` in `engine.m` is a test hook and belongs on a test branch. `make check` fails if one appears.
- Do not merge experiment code, replay code or register experiments.
- Commit only what is tested, and say in the commit message what was tested and on which link (USB 2.0 or USB 3.0).
- No history rewrites and no force pushes.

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
