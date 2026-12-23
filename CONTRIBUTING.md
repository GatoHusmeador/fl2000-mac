# Contributing

Thanks for helping. This is a macOS driver and menu-bar app for the FL2000 USB 3.0 to HDMI adapter, released under GPL-2.0. `AGENTS.md` has the layout and build notes; `TESTING.md` says what is tested and how.

## Before you start

- For anything larger than a small fix, open an issue first and say what you want to change. It saves you work if the idea does not fit.
- One change per pull request, branched from `main`.
- Say what you tested, on which adapter and link, in the PR (the template asks).

## What you need

- A Mac with Apple Silicon (say which) and the adapter. Many changes can only be judged on hardware. If you have no adapter, say so in the PR; the maintainer will test it, and the change must still pass `make check`.
- Xcode command line tools and libusb (`/opt/homebrew/bin/brew install libusb`).

## Rules for code

1. `make check` must pass. GitHub runs it on every pull request.
2. No test switches on `main`: no `getenv("FL_...")` in `engine.m` or `cli.m`. Put experiments on a test branch or in a scratch copy and send only the result.
3. No experiment, replay or register-poking code. Registers are written from a documented place or not at all.
4. New behaviour comes with a check in `TESTING.md` (a hardware case with a pass condition you can see) or a software test in `make check`.
5. Comments state what the code does, and the licence or credit. They do not say how the driver was made.
6. Warnings are errors. American spelling ("color").
7. Changes that touch the USB path, buffering, the watchdog or frame timing need an A/B against the current release (`TESTING.md`, section 6), with the numbers in the PR.

## Licence and where code comes from

- By contributing you agree your work is released under GPL-2.0.
- Do not add anything derived from the vendor's Windows driver: no files, no disassembly, no decompiler output, no USB captures, and do not describe what such material shows. Fresco Logic's public GPL-2.0 Linux driver may be quoted with credit.
- Only code you wrote, or code with a compatible licence and a clear source. `make check` rejects binaries, other file types, licence notices that do not fit and new libraries. It cannot tell where hand-written code came from, so that is on you.
- You keep the copyright on what you write, released under GPL-2.0. You can add yourself to [CONTRIBUTORS.md](CONTRIBUTORS.md) in your PR.
- If you used an AI assistant, say so in the PR. You are still responsible for the licence and for having tested it.

## Rules for text (commits, PRs, issues)

- No hostnames, machine names, IP addresses, email addresses or other personal details. Say "the Linux desktop", not its name. Check logs before pasting them: they can name your monitor and Mac.
- Commit messages say what changed and what was tested and on which link (USB 2.0 or USB 3.0).
- No history rewrites and no force pushes on shared branches.

## Reporting issues

Before you open an issue:
1. **Search the existing issues, open and closed** (use the search box with a few words, and remove the `is:open` filter). Many problems are known, and a closed issue may already say it is fixed in a newer release or explain a workaround. The README and `TESTING.md` also list known limits.
2. **Update first.** Check you are on the latest release (menu bar icon, About, or the Releases page). If it is already fixed there, you are done.
3. **If the same problem is already reported**, add to that issue instead of opening a new one: say what is different about your setup, and add your log lines. A "+1" alone does not help; the Mac, adapter, link and monitor do.
4. **One problem per issue.** If you have two, open two. Keep a bug report and a feature request separate.
5. **Give the expected and the actual result, and the steps.** Write what you expected to happen and what happened instead, as two separate statements, then the steps that lead to it and how often it happens (every time, or once in a few hours). Say what you tried already (replug, another port, another mode).
6. **Present your log (required).** `~/Library/Logs/FL2000Display.log` is trimmed at 1 MB, so copy it before restarting the app, and paste the lines around the problem. Remove anything that names your computer. A report without a log may be closed until one is added.
7. **Describe your setup.** Mac model and chip, macOS version, how the adapter connects (direct USB 3.0 port, hub, dock, USB 2.0), the monitor, and the mode and format you chose. Results through hubs and docks differ from direct ones, so say which.
8. **Be specific and keep it factual.** "It flickers about once a second at 1080p60 raw, log attached" is a report. "It does not work" is not.

Use the bug template for faults and the hardware template to share how it works on your setup. For questions or ideas, open an issue and say so in the title.

Maintainers may close an issue that duplicates an existing one, that cannot be reproduced after a request for details, or that describes something outside this project (for example the monitor's own settings). A closed issue can be reopened if you add the missing information.

## Releases

Only the maintainer cuts releases, after the tiers in `TESTING.md` section 0 have passed. A merged pull request is not a release.
