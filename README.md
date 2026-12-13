# fl2000-mac (beta)

A user-space macOS driver and menu-bar app for **Fresco Logic FL2000** USB 3.0 → HDMI adapters (`1d5c:2000`,
ITE IT66121 HDMI transmitter), written because the vendor's Mac driver is Intel-only kexts and does not run on
Apple Silicon.

It gives an Apple Silicon Mac an **extra external monitor** beyond the one-external-display limit of the base M1,
by doing what DisplayLink does: create a virtual display, capture it in software, and send the pixels over USB.
No kext or DriverKit extension, no reduced security needed.

> **Status: beta (0.4.3).** Proven on one adapter and one Mac and used daily. Most of the earlier flicker was traced to
> our USB library's thread being scheduled late and is fixed in 0.4.1 (see [Still being worked on](#still-being-worked-on)).
> Expect rough edges elsewhere. Use at your own risk: it writes registers on the adapter.

## Still being worked on

This is the honest list of what is not finished, so you know what to expect:

- **Flicker (mostly fixed in 0.4.1).** Earlier builds logged 60 to 90 late frames an hour and called them "bus-side".
  Most were in fact our USB library's event thread being woken late by macOS. Giving that thread real-time scheduling
  (on by default) removed them in A/B tests: 0 late events in 4 x 10 minutes with it, 124 without; a 60-minute run with
  the CPU and GPU saturated, and a 60-minute run at queue depth 3, were also clean. Long-term use, sleep/wake and
  fullscreen video still need more testing. Windows on the same hardware was *mostly* stable, not perfect.
- **Chip event reports (new, unproven).** The chip reports events on a 1-byte interrupt endpoint (0x83, interface 2);
  the Windows driver treats one as a "frame error". The app now listens and logs each one next to the late-frame lines.
  What the byte values mean is not known yet.
- **Compressed 24-bit (experimental, hidden, not recommended).** On a USB 3 link raw 24-bit is stable and compression
  gains nothing. Compressed streams sometimes make the chip stop taking data mid-frame (it still answers control
  requests; only restarting the stream recovers it). The vendor's own Windows driver with compression switched on shows
  the same stalls (about 2 seconds each), so this looks like a chip-side problem, not just our encoder. Test streams
  made only of literals, or only of short runs, ran 40 minutes clean, so it depends on the picture content; how often
  it happens varies from session to session. Compression stays off by default.
- **GPU encoding for the compressed formats** (the raw formats are already converted on the GPU; see below).
- **Sleep/wake:** after a long sleep the extra display once did not come back on its own.
- **Not done yet:** more EDID modes, DDC/CI input switching, other FL2000 variants.

## Updates

The menu has **Check for Updates…** (and a quiet check once a day, which only changes the menu text; the hidden
`updatecheck` default turns it off). It asks GitHub's public release list, sending only the app name and version. If a newer release exists
it offers **Install Update**: it downloads the release zip, checks it is a newer copy of this app with a valid
signature, then quits, replaces the app, clears the old Screen Recording entry (it belongs to the old signature) and
reopens it. You allow Screen Recording once more afterwards. If the app is not in a writable folder it just opens the
release page.

## Build and install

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
- **Picture format is automatic, like the Windows driver:** plain **24-bit** on a USB 3 link, compressed on USB 2.
- **Resolution is chosen in System Settings > Displays** like any monitor (1080p, 720p and 640x480 at 60 Hz are offered;
  the app follows within a couple of seconds).
- The display is named and identified from the monitor's own **EDID** (name, size, colour primaries), so macOS treats it
  like that monitor and colour management matches an identical monitor on another port.
- **Night Shift and f.lux** tints are applied to the frames (the capture is taken before any tint).
- The adapter's built-in installer drive is ejected when the app connects.
- Menu: status, Enable extra display, Open at login, Show log (`~/Library/Logs/FL2000Display.log`, timestamped), Quit.

Arrange the display in System Settings > Displays like any other monitor.

Hidden overrides for troubleshooting (`defaults write com.gatohusmeador.fl2000display ...`): `format` (0 compressed,
1 16-bit dithered, 2 16-bit, 3 24-bit raw, 4 compressed 24-bit experimental, 5 auto), `deepbuf` (true = always the
deep queue, false = always the short queue with about 30 ms less delay but more flicker risk; unset = adaptive),
`gpu` (false = convert on the CPU instead of the GPU) and `chunks` (split each frame into N USB transfers, experimental).

## Command line

```sh
./usbdisplay                      # 1080p compressed until Ctrl-C (default 1 hour)
./usbdisplay 300 720p             # 5 minutes at 720p
FL_RGB565=1 ./usbdisplay          # raw 16-bit, dithered
FL_RGB888=1 ./usbdisplay          # raw 24-bit
FL_RGB888=1 FL_GPU=1 ./usbdisplay # raw 24-bit converted on the GPU (the app does this by default)
```

Quit the app first; only one program can hold the adapter. Debug variables: `FL_TRACE` (report late frames),
`FL_VERBOSE` (print every register write), `FL_DITHER` (experimental row dithering in compressed mode), `FL_GPU_CHECK`
(compare the first 30 GPU frames with the CPU conversion byte for byte), `FL_CHUNKS`, `FL_ADAPT`, `FL_DEEP`, `FL_TOL`.

`tools/` has small helpers: `probe` (dump USB descriptors), `i2c_id` (read the HDMI bridge ID),
`nightshade_status` (read Night Shift state through the private CoreBrightness API), `virtual_display_test`.

## How it works

1. Brings up the FL2000 (PLL, timing, scan-out) and its IT66121 HDMI bridge over the FL2000's I2C passthrough, using libusb.
2. Reads the monitor's EDID through the adapter and creates a virtual display with the private `CGVirtualDisplay` API,
   carrying the monitor's identity, and forces it to the chosen resolution.
3. Captures it with ScreenCaptureKit, converts the frames and streams them over the adapter's bulk endpoint. The raw
   formats (24-bit, 16-bit dithered) are packed, dithered, tinted and byte-swapped by a **Metal compute shader** reading
   the captured surface without a copy (output is byte-identical to the CPU path, about half the CPU use). The compressed
   formats use NEON on the CPU.
4. Keeps four to six frames queued from a real-time thread, because the chip has no frame buffer: a late frame is a
   visible flicker. The queue is **adaptive**: it deepens at once after a late frame and relaxes after 90 quiet seconds.
   Every late frame is logged with whether the queue was full (bus-side) or had run dry (our side).
5. Watches for stalls (the stream occasionally stops with no USB error) and restarts it in about half a second.
6. Listens on the chip's interrupt endpoint and logs what it reports.

### What the Windows driver does

A USB capture of the vendor's Windows driver on a direct USB 3 port showed: plain **uncompressed 24-bit 1080p at exactly
60 frames per second** (about 373 MB/s, even for a still desktop), no compression, and a startup that matches ours
(configuration, pixel clock and timing registers, bridge setup, EDID read over the chip's DDC command). Its registry
settings suggest compression and 16-bit output are fixed choices made by link speed, not live adaptation. The adapter's
installer drive is hidden there only because the driver binds the whole device, so nothing drives that interface.
Moving the adapter to the dock's own port removed most flicker on both machines, but not all of it: it is *mostly*
stable on Windows too, and on the Mac a few late frames an hour remain. Compressing the stream did not clearly change
the ordinary jitter, which suggests it is not simply a shortage of bandwidth.

## Tested

- Adapter: FL2000 `1d5c:2000` with IT66121 HDMI bridge, USB 3.0 SuperSpeed (5 Gb/s).
- Mac: MacBook Pro 13" M1 (MacBookPro17,1), macOS 27.0.1.
- A 1080p monitor over HDMI through a USB-C dock, at 24-bit raw with adaptive buffering: video, window dragging and the
  Dock moving between screens, with the occasional brief flicker described above. Resolution switching, Night Shift (including the slider), colour match with an
  identical monitor, and the hidden installer drive were checked by eye.

## Known limitations

**Flicker and bandwidth**
- **Anything else busy on the same USB path can cause flicker**, because the stream uses bulk transfers with no reserved
  bandwidth. Worst seen: sharing a chained hub with a DisplayLink dock chip. Plug the adapter into the dock's own port or
  directly into the Mac. On a slow link, set the hidden `format` override to a compressed or 16-bit format.
- Rearranging displays causes a brief flash (macOS redraws everything at once).
- The frame is resent 60 times a second even when nothing changes. CPU use is about 0 to 4% on a still screen and up to
  roughly 20% of one core while the picture is changing.
- The deep queue adds roughly 30 ms of delay compared with the short queue.

**Picture**
- The compressed formats are lossy or limited (15-bit, or 8-8-7 bits for compressed 24-bit) and can show banding.
- Only 1080p, 720p and 640x480 at 60 Hz; the monitor's other EDID modes are not offered. No HiDPI/Retina scaled modes.
- The extra display only exists while a user is logged in; it does not appear on the login screen.
- **HDMI audio (new, tested on one TV).** The adapter contains a separate USB audio chip that shows up on the Mac as an
  output named **HZD100**. The app now puts the HDMI chip in real HDMI mode (infoframes, 48 kHz stereo) so that sound sent
  to HZD100 comes out of the HDMI cable. Choose HZD100 in System Settings > Sound > Output; volume is on the monitor/TV.
  It is on by default; the menu item "HDMI audio" turns it off (plain DVI signalling, no audio). A monitor without
  speakers simply ignores the audio. Tested with one TV (clean 1 kHz tone and music); other monitors, other sample rates
  and a DVI-only display on an HDMI-to-DVI cable are untested. Only 48 kHz stereo is configured.
- Night Shift colour is an approximation (black-body curve scaled by its strength); f.lux uses the gamma table it sets.

**Hardware and software**
- Only FL2000 + IT66121 is supported; the program stops if the bridge ID is different. VGA dongles, other bridges,
  multiple adapters and Intel Macs are untested.
- Uses the **private `CGVirtualDisplay`, CoreBrightness and ScreenCaptureKit APIs**, which Apple can change at any time.
- Sleep/wake handling and Open at login are implemented but not properly tested.
- A monitor that mirrors from another monitor's DisplayPort-out will keep showing that input; select the HDMI input
  on the monitor or unplug the daisy-chain cable.
- The program writes adapter registers. It never writes the EEPROM or touches HDCP. It reads the EDID over the chip's DDC
  command, as the Windows driver does. Still: alpha, no warranty.

## Planned

- **DDC/CI input switching** so the app can tell a daisy-chained monitor to show its HDMI input.
- Offer more of the monitor's EDID modes, which needs arbitrary timing support in the engine.
- Work out what the chip's interrupt reports mean, and use them to react (for example step down to 16-bit when the
  link keeps starving the chip).
- Fix the compressed 24-bit stalls, then compare it with raw on the same workload.
- Idle optimisation; other FL2000 variants and multiple adapters.

## Credits and licence

Register layouts and the bring-up sequence were learned by reading the documentation and source of
[klogg/fl2000_drm](https://github.com/klogg/fl2000_drm) (GPL-2.0) and its fork lineage. This is an independent
implementation, not a port, but because it follows that programming sequence it is released under
**GPL-2.0** (see `LICENSE`). No code or binaries from the vendor's drivers are included.

The app bundle you build includes a copy of [libusb](https://libusb.info) (LGPL-2.1).

Not affiliated with Fresco Logic, ITE or Apple. All trademarks belong to their owners.
