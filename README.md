# fl2000-mac

A user-space macOS driver and menu-bar app for **Fresco Logic FL2000** USB 3.0 → HDMI adapters (`1d5c:2000`,
ITE IT66121 HDMI transmitter), written because the vendor's Mac driver is Intel-only kexts and does not run on
Apple Silicon.

It gives an Apple Silicon Mac an **extra external monitor** beyond the one-external-display limit of the base M1,
by doing what DisplayLink does: create a virtual display, capture it in software, and send the pixels over USB.
No kext or DriverKit extension, no reduced security needed.

> **Current release: [0.4.13](https://github.com/GatoHusmeador/fl2000-mac/releases/latest).** Proven on one adapter and one
> Mac and used daily. Expect rough edges elsewhere. Use at your own risk: it writes registers on the adapter.

## New in 0.4.13

- **The adapter's installer drive is no longer mounted** (#96). The app refuses the mount and starts once macOS has finished with the drive; starting while macOS was still reading it could drop or stall the adapter.
- **A failed register access is tried again** instead of failing the whole start, and the quick retry of a failed start now works.
- **The log says more** about failed and recovered starts.

## New in 0.4.12

- **A blank screen after plugging in the adapter is fixed in our tests** (#90). The app now ejects the adapter's installer drive first and starts the picture only when that has finished; before, the adapter could reset or send nothing. A start takes a few seconds longer for it.
- **A start that fails anyway is retried sooner**: a stream that never gets a frame through, or an adapter that drops off USB during set-up.
- **Changing the resolution keeps the display**, so it stays where you arranged it and its windows stay on it (#89). If it cannot be reused, a new one is made as before.
- **More of the log explains a failed start**: step times, drive events and the adapter's registers.
- For contributors: tests for the compressed stream, log trimming and the stall counters (#63).

## New in 0.4.11

- **Adapters without an IT66121 now start** (the FL2000's VGA output feeds a separate converter). They used to fail at start-up and retry forever; the app now skips the bridge and HDMI audio set-up (#72, contributed by mackybean). The HDMI audio menu item is greyed out on those adapters (#85).
- **The weak-link fallback and the resolution list follow the monitor's EDID.** It steps down only to 50, 40 or 30 Hz if the monitor lists that rate (#69), the "Lower refresh rate to use" menu is hidden while an EDID decides (#81), and the list offers the modes the EDID lists (#73). The last step is 720p, or the largest listed mode below it.
- **A USB plug-in no longer drops the picture to 50 Hz for the rest of the session** (#68). The one-time blip itself is not avoidable.
- **The capture start retries** a few times, for the first start after a reboot (#70; not confirmed on a real reboot yet). **The 5-minute summary no longer prints a wrapped number** after a restart (#71).
- **Hidden `ignoreEDID` setting** for a monitor, TV or converter with a wrong EDID (#82).
- For contributors: `make test-app` builds a test copy with its own name and permission entry, marked TEST in the menu bar (#75).

## New in 0.4.10

- **Sleeping displays no longer cause a restart loop.** With every display off, macOS cannot create the virtual display, so the app used to retry every ~40 seconds all night. It now waits for a display to wake and starts within about 15 seconds of it. The app also no longer keeps an idle Mac from sleeping (#54).
- **Unlocking no longer restarts a healthy stream.** The extra display used to disappear for about 15 seconds at every unlock; now the app restarts only if no frames arrive after it (#55).
- **Frames go through libusb only.** The IOUSBHost frame path is removed: in side-by-side runs it gave more late frames and a rougher mode switch (#56).
- **The About window and the log's first line show the build** (the commit the app was made from).
- For contributors: [CONTRIBUTING.md](CONTRIBUTING.md), a release test plan in [TESTING.md](TESTING.md), issue and PR templates, and unit tests that run without the adapter.

## New in 0.4.9

- **All picture work is on the GPU.** Every format (24-bit, 16-bit, 16-bit dithered, compressed 24-bit and the compressed 15-bit one USB 2.0 uses) is now converted and compressed by Metal compute shaders; the CPU only hands finished frames to USB. Measured on one adapter: compressed 24-bit went from about 21% to about 5% of a core, the USB 2.0 format from about 12% to about 5%. The GPU is about 10% busy on average while doing it. A Mac without a working Metal GPU now says so instead of falling back.
- **USB 2.0 start-up:** the installer drive is only ejected when it is mounted, and not until the picture has been running a few seconds. Ejecting at the very start could kill the pixel stream on USB 2.0 (#50).
- The hidden `gpu` override is gone, since there is no CPU path to switch to.

## New in 0.4.8

- **HDMI cable:** pulling it out of the adapter removes the extra display, so your windows move back; plugging it in brings it back. A TV in standby keeps the display.
- **After sleep:** unlocking restarts the picture without waiting for macOS to report that it woke, which could take a minute.
- **Update popup:** once a day the app asks about a newer release (see [Updates](#updates)).
- **No removable-volume prompt:** the adapter's installer drive is ejected without reading it, and the display does not wait for the eject.

0.4.8 was run as a long stability test before 0.4.9. Unlock after a long sleep and the prompt fix have had little real-world use.

## Install

1. Download the zip from the [latest release](https://github.com/GatoHusmeador/fl2000-mac/releases/latest) (Apple Silicon only).
   Tested only on the latest macOS (27). The download is built on it and may not open on older versions. We don't test
   those and don't plan to, but you're welcome to try by building from source.
2. Unzip it and move **FL2000 Display** to Applications.
3. Open it. The app is ad-hoc signed and not notarised, so macOS blocks it the first time: allow it under System Settings >
   Privacy & Security > **Open Anyway**.
4. Allow it under System Settings > Privacy & Security > **Screen & System Audio Recording** (it captures only its own
   virtual display), then quit and reopen it.
5. Plug the adapter in and connect a monitor to its HDMI port. If macOS asks how to use the new display, pick
   **Extend Display**.

## What works

- 1080p60 uncompressed 24-bit on a USB 3 link; compressed 720p60 on a USB 2.0 link.
- A short frame queue (two frames, growing only when frames are late) for low delay.
- HDMI audio, Night Shift and f.lux tints, the monitor's own name and color from its EDID.
- Unplug and replug, sleep and wake, and resolution changes from System Settings.
- Pulling the HDMI cable removes the extra display, and plugging it back brings it back. A TV in standby keeps it.
- **Weak USB 3 links** (some converters, docks and ports cannot carry 1080p60): the app steps down while macOS keeps its
  1080p desktop. See [Weak USB 3 connections](#weak-usb-3-connections).

## Weak USB 3 connections

Uncompressed 1080p60 needs about 373 MB/s, and not every 5 Gbps path delivers it. When frames arrive late the app steps
down, at start-up or while running. Choose what gives way in the menu under **When the connection is weak**:

| Choice | What you get |
|---|---|
| **Sharp picture** (default) | 1080p in full color at a lower refresh rate: 50, 40 or 30 Hz, whichever your monitor lists (read from its EDID) |
| **Smooth picture** | 720p at 60 Hz in full color |
| **Sharp and smooth** | 1080p at 60 Hz in dithered 16-bit color |
| **Compressed (experimental)** | 1080p in full color, compressed; it can freeze for a moment now and then, and lowers the refresh rate if it must |

720p is the last resort for all of them (or the largest mode below it that your monitor lists, if it does not list 720p). The app only steps **down**: replug the adapter to have the link checked again.
A change of size or refresh rate blanks the screen for a moment. This is for USB 3 only.

## Not finished

- **Very slow paths.** A path too slow even for 720p raw still fails.
- Not supported: DDC/CI input switching (#2: closed, no way found through this adapter), other FL2000 variants, multiple adapters.

## Updates

Once a day the app looks for a newer release and, if there is one, asks whether to install it: **Install Update**,
**Later** (asks again the next day) or **Skip This Version**. **Check for Updates…** in the menu does the same on demand;
the hidden `updatecheck` default turns the daily check off. It asks GitHub's public release list, sending only the app name and version. **Install Update** downloads the release zip, checks it is a newer copy of this app with a valid
signature, then quits, replaces the app, clears the old Screen Recording entry (it belongs to the old signature) and
reopens it. You allow Screen Recording once more afterwards. If the app is not in a writable folder it just opens the
release page.

## Build from source

```sh
brew install libusb
make
cp -R FL2000Display.app "/Applications/FL2000 Display.app"
open "/Applications/FL2000 Display.app"
```

Plug the adapter in and connect a monitor to its HDMI port. On first launch, allow **FL2000 Display** under
System Settings > Privacy & Security > **Screen & System Audio Recording** (it captures only its own virtual
display). The app is ad-hoc signed, so macOS asks again after every rebuild.

## The menu-bar app

- Starts the extra display when the adapter is plugged in and reconnects after it is unplugged and replugged.
- **Picture format is automatic:** plain **24-bit** on a USB 3 link (1080p60), stepping down if the link is weak. On a USB 2.0 link (a USB 2.0 cable or hub) the app uses compressed **720p60** by default; 800x600 and 1080p30 are also offered. 1080p60 needs USB 3. If the link stalls, the app restarts the stream within about 100 ms.
- **Resolution is chosen in System Settings > Displays** like any monitor (1080p, 720p and 640x480, plus the other
  progressive modes the monitor's EDID lists, up to 1920x1080 and 75 Hz; the app follows within a couple of seconds).
- The display is named and identified from the monitor's own **EDID** (name, size, color primaries), so macOS treats it
  like that monitor and color management matches an identical monitor on another port.
- **Night Shift and f.lux** tints are applied to the frames (the capture is taken before any tint).
- The adapter's built-in installer drive is left unmounted: while the app is running it refuses the mount, and starts the
  picture once macOS has finished with the drive. A drive that is already mounted is ejected. Its files are not read.
- Menu: status, Enable extra display, HDMI audio, When the connection is weak, Open at login, Show log
  (`~/Library/Logs/FL2000Display.log`, timestamped), Check for Updates, About, Quit.

Arrange the display in System Settings > Displays like any other monitor.

Hidden overrides for troubleshooting (`defaults write com.gatohusmeador.fl2000display ...`): `format` (0 compressed,
1 16-bit dithered, 2 16-bit, 3 24-bit raw, 4 compressed 24-bit experimental, 5 auto), `deepbuf` (true = always the
deep queue, false = always the short queue with about 30 ms less delay but more flicker risk; unset = adaptive),
`chunks` (split each frame into N USB transfers, experimental), and `ignoreEDID` (true = act as if the monitor gave no
EDID: the built-in modes are offered and the saved refresh-rate setting decides the weak-link fallback. For a monitor, TV or
converter whose EDID is wrong; the display then shows a generic name in System Settings; takes effect at the next start).

## Command line

```sh
./usbdisplay                      # 1080p until Ctrl-C (default 1 hour); raw 24-bit on USB 3, compressed on USB 2.0
./usbdisplay 300 720p             # 5 minutes at 720p
./usbdisplay 300 1080p smooth     # weak link: give up sharpness (also: color, comp; 40 or 50 allow those rates)
```

Quit the app first; only one program can hold the adapter. The command line uses the app's defaults; the app's hidden
settings are in the section above.

`tools/` has small helpers: `probe` (dump USB descriptors), `i2c_id` (read the HDMI bridge ID),
`nightshade_status` (read Night Shift state through the private CoreBrightness API), `virtual_display_test`.

## How it works

1. Brings up the FL2000 (PLL, timing, scan-out) and its IT66121 HDMI bridge over the FL2000's I2C passthrough, using libusb. Frames go through libusb too.
2. Reads the monitor's EDID through the adapter and creates a virtual display with the private `CGVirtualDisplay` API,
   carrying the monitor's identity, and forces it to the chosen resolution.
3. Captures it with ScreenCaptureKit, converts the frames and streams them over the adapter's bulk endpoint. The raw
   formats (24-bit, 16-bit, 16-bit dithered) are packed, dithered, tinted and byte-swapped by a **Metal compute shader**
   reading the captured surface without a copy. The compressed formats are compressed on the GPU too: compressed 24-bit in
   pieces of 1,024 pixels per row (frames come out under 1% larger), the 15-bit format and any compressed frame with a byte
   budget row by row, so the budget stays exact. `make gpu-test` checks the GPU output against the old CPU encoders (kept in
   `tools/gpucomp_test.m`): raw formats byte for byte, compressed ones by decoding the stream.
4. Keeps two to six frames queued from a real-time thread, because the chip has no frame buffer: a late frame is a
   visible flicker. The queue is **adaptive**: it deepens at once after a late frame and relaxes after 90 quiet seconds.
   Every late frame is logged with whether the queue was full (bus-side) or had run dry (our side).
5. Watches for stalls (the stream occasionally stops with no USB error) and restarts it, typically within about 100 ms.
6. Listens on the chip's interrupt endpoint. A report only says that something changed; the app then reads the status
   register to see whether a monitor is still connected. The reports do not help with stalls or weak links.

### The adapter on Windows

On a direct USB 3 port, the adapter on Windows streams plain **uncompressed 24-bit 1080p at 60 frames per second**
(about 373 MB/s, even for a still desktop). Moving the adapter to a dock's own port reduced flicker on both machines,
but did not remove it: on Windows it is mostly stable, not perfect.

## Tested

- Adapter: FL2000 `1d5c:2000` with IT66121 HDMI bridge, USB 3.0 SuperSpeed (5 Gb/s).
- Adapter without an IT66121: XTREME XHV1-1056-BLK (`1d5c:2000`), USB 3.0, on an M2 Pro MacBook Pro. It shows a picture;
  HDMI audio is not set up on this kind of adapter.
- Mac: MacBook Pro 13" M1 (MacBookPro17,1), macOS 27.0.1.
- Dell U2424H (1080p) on HDMI, at 24-bit raw with adaptive buffering: video, window dragging, moving windows between
  screens, and resolution switching, checked by eye. Night Shift and color match with an identical monitor also checked.
  An occasional brief flicker can still happen.
- A TV over HDMI: picture, and HDMI audio (HZD100) with a clean 1 kHz tone and music.
- 0.4.6 with the two-frame queue: about 35 minutes on USB 3 with no stalls. Not yet tested with that queue on USB 2.0.
- Long runs of 0.4.2 and 0.4.3 on the Dell with raw 24-bit: the app's 5-minute summaries reported no stalls.
- Weak USB 3 link (0.4.7, one marginal path): each choice stepped down and held its picture; a 20 minute compressed run
  had four brief freezes. Not yet checked on a fast link that nothing steps down when it should not.
- All formats on the GPU (0.4.9), one adapter, moving test picture, 60 s runs: compressed 24-bit on USB 3 CPU 20.9% to
  4.9% of a core (a 5 minute run: 2 stalls in the first minute, none after; GPU about 10% busy, peak 27%); raw 24-bit and
  16-bit dithered about 3%; the compressed 15-bit format on USB 2.0 about 12% to 5.1%, three starts in a row without a
  stall. Same latency; the TV picture looked right in each. Plain 16-bit was only checked against the old CPU output
  without an adapter.
- USB 2.0 (0.4.7): eight starts at 720p and 800x600 with no stall.
- 0.4.8: HDMI cable unplug and replug, TV standby, and starting with no cable, on a TV. Unlock after sleep was only
  simulated. The update popup offered and installed a newer release once.
- 0.4.10, USB 3.0 direct port, 1080p60 raw: 10 minutes with 0 stalls and 0 late frames; adapter replug; quit and restart;
  displays off for 10 minutes and for a whole night with no failed starts (the picture was back within 15 s of the wake);
  lock and unlock with no restart; sleep and wake of the Mac. Not run: the weak-link fallback, USB 2.0 and a 24-hour soak.
- 0.4.11 (commit `7773427`), USB 3.0 through a hub, 1080p60 raw, one adapter with an IT66121: 49 unit tests; 10 minutes with
  0 stalls and 0 late frames; adapter power cycle (back in 49 s); quit and restart; quit while starting (7 cases); resolution
  changes; lock and unlock; Mac sleep and wake (longest about 90 minutes); displays off for 10 minutes with the Mac awake;
  Night Shift; the forced weak-link steps on all three settings; and a USB drive plugged in three times, where 0.4.10 then
  dropped to 50 Hz and 0.4.11 did not. Not run: USB 2.0, a monitor with no or a wrong EDID, the first start after a real
  reboot (#70), and an adapter without the IT66121 on this Mac. In a 24-hour soak (about 7.5
  hours streaming, the rest mostly asleep) the app did not crash or fail a start; there were three brief stalls, and one
  plug-in left the screen blank for about 45 seconds before recovering
  ([#90](https://github.com/GatoHusmeador/fl2000-mac/issues/90)). A further stall came from a deliberate resolution change.
- 0.4.12 (test builds of the same changes), 1080p60 raw and compressed 720p60, one adapter with an IT66121: 13 reconnects after
  the eject change with no dead start (before it, 4 of 9 starts were dead); USB 2.0, two replugs, a sleep and wake and about
  50 minutes of streaming with no stream restart; a USB 3.0 wake after a night asleep. Not run: a 24-hour soak on the final build.
- 0.4.13 (test build of the same code), 1080p60 raw and compressed 720p60, through a dock, one adapter with an IT66121: 10
  replugs on USB 2.0 that all started; repeated replugs and wakes on USB 3.0 over three days with no failed start (two
  failed register reads, both fine on the second try). Not run: a 24-hour soak.
- Sleep/wake: a short sleep resumes within a few seconds of the Mac waking. The extra display appears only after you
  unlock.

## Known limitations

**Flicker and bandwidth**
- **Anything else busy on the same USB path can cause flicker**, because the stream uses bulk transfers with no reserved
  bandwidth. Worst seen: sharing a chained hub with a DisplayLink dock chip. Plug the adapter into the dock's own port or
  directly into the Mac.
- Rearranging displays causes a brief flash (macOS redraws everything at once).
- The frame is resent 60 times a second even when nothing changes. CPU use is about 0 to 4% on a still screen and up to
  roughly 20% of one core while the picture is changing.
- Each queued frame adds about 17 ms of delay. The queue starts at two frames and grows only when frames are late.
- Some USB-C converters and docks connect at 5 Gbps but cannot carry uncompressed 1080p60; the app then steps down (see
  [Weak USB 3 connections](#weak-usb-3-connections)). Another port or path may carry it in full.

- **Plugging a USB drive into another port on the same Mac blips the screen once** (the picture flashes). Unplugging does
  not. The app restarts the stream within about a quarter of a second, and since 0.4.11 the late frames that follow are not
  read as a weak link. We are not chasing a way to avoid the blip itself.

**Picture**
- The compressed formats are lossy or limited (15-bit, or 8-8-7 bits for compressed 24-bit) and can show banding.
- The resolution list is what the monitor's EDID lists (tested on one monitor; with no EDID the built-in modes are offered); interlaced modes and anything above 1920x1080 are
  not offered. No HiDPI/Retina scaled modes.
- The extra display only exists while a user is logged in; it does not appear on the login screen.
- **HDMI audio (new, tested on one TV).** The adapter contains a separate USB audio chip that shows up on the Mac as an
  output named **HZD100**. The app now puts the HDMI chip in real HDMI mode (infoframes, 48 kHz stereo) so that sound sent
  to HZD100 comes out of the HDMI cable. Choose HZD100 in System Settings > Sound > Output; volume is on the monitor/TV.
  It is on by default; the menu item "HDMI audio" turns it off (plain DVI signalling, no audio). A monitor without
  speakers simply ignores the audio. Tested with one TV (clean 1 kHz tone and music); other monitors, other sample rates
  and a DVI-only display on an HDMI-to-DVI cable are untested. Only 48 kHz stereo is configured.
- Night Shift uses the color macOS applies to the other screens (read through a private interface, with a
  temperature-based approximation as the fallback); f.lux uses the gamma table it sets.

**Hardware and software**
- Supported: FL2000 + IT66121, and HDMI adapters where nothing answers at the IT66121's address, which are driven through
  the FL2000's VGA output without HDMI audio set-up. That support was written and tested by its contributor on one adapter
  (an M2 Pro MacBook Pro); the maintainer's adapter has the IT66121, so the greyed-out HDMI audio menu item on such an
  adapter (0.4.11) and the 0.4.11 weak-link and EDID changes there have not been checked. Reports are welcome. The program
  stops if a different chip answers at that address. VGA dongles, other bridges,
  multiple adapters and Intel Macs are untested.
- Uses the **private `CGVirtualDisplay`, CoreBrightness and ScreenCaptureKit APIs**, which Apple can change at any time.
- The adapter can stop giving a picture after a long test run or heat-up, while the app still shows it as running. Unplug
  the adapter's USB cable, wait a few seconds, and plug it back in. A plain app restart did not fix it in our tests.
- The extra display appears only after you unlock the Mac, because macOS does not create it on the lock screen. While every display is off the app waits instead of retrying, and the picture returns when one wakes.
- Every update, and every rebuild, resets the Screen Recording permission, so you allow it again afterwards.
- 0.4.3 and earlier can freeze after sleep/wake (the menu-bar icon disappears and the screen stays black). Fixed in
  0.4.4. Open at login is implemented but not properly tested.
- A monitor that mirrors from another monitor's DisplayPort-out will keep showing that input; select the HDMI input
  on the monitor or unplug the daisy-chain cable.
- The program writes adapter registers. It never writes the EEPROM or touches HDCP. It reads the EDID over the chip's DDC
  command. There is no warranty.

## Planned

- Remove the saved refresh-rate setting once the monitor's EDID decides every case (#69).

To help, read [CONTRIBUTING.md](CONTRIBUTING.md) first: it covers how to propose a change, what to test and on which link, the licence rules, and how to report an issue.

## Credits and licence

Released under **GPL-2.0** (see `LICENSE`). No code or binaries from the vendor's drivers are included.
Thanks to [Fresco Logic's FL2000 repository](https://github.com/FrescoLogic/FL2000) (GPL-2.0), the manufacturer's open-source
driver for this adapter, and to [klogg/fl2000_drm](https://github.com/klogg/fl2000_drm) (GPL-2.0), another open-source driver
for it. Neither is affiliated with this project.

Thanks to [mackybean](https://github.com/mackybean) for support for adapters without an IT66121, which are driven through the
FL2000's VGA output (#72, 0.4.11): the diagnosis, the code and the tests on their own adapter.

Everyone who has contributed is listed in [CONTRIBUTORS.md](CONTRIBUTORS.md).

The app bundle includes a copy of [libusb](https://libusb.info) (LGPL-2.1). Both licence texts are inside the app.

Not affiliated with Fresco Logic, ITE or Apple. All trademarks belong to their owners.
