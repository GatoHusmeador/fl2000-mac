# fl2000-mac (alpha)

A user-space macOS driver for **Fresco Logic FL2000** USB 3.0 → HDMI adapters (`1d5c:2000`, ITE IT66121 HDMI
transmitter), written because the vendor's Mac driver is Intel-only kexts and does not run on Apple Silicon.

It gives an Apple Silicon Mac an **extra external monitor** beyond the one-external-display limit of the base M1,
by doing what DisplayLink does: create a virtual display, capture it in software, and send the pixels over USB.
No kext or DriverKit extension, no reduced security needed.

> **Status: alpha.** Proven on exactly one adapter, one Mac and one monitor (see Tested). It is a command-line
> tool you start by hand. Expect rough edges. Use at your own risk: it writes registers on the adapter.

## How it works

1. Brings up the FL2000 (PLL, timing, scan-out) and its IT66121 HDMI bridge over the FL2000's I2C passthrough, using libusb.
2. Creates a virtual 1920x1080 display with the private `CGVirtualDisplay` API. macOS treats it as a normal monitor
   you can arrange and drag windows onto in System Settings > Displays.
3. Captures it with ScreenCaptureKit, converts the frames (NEON) and streams them over the adapter's bulk endpoint.
   1080p defaults to RGB565 with an ordered dither (see Limitations for why).
4. Watches for stalls (the stream occasionally stops with no USB error) and restarts it in about half a second.

## Build and run

```sh
brew install libusb
make
./usbdisplay                 # 1080p until Ctrl-C (default 1 hour)
./usbdisplay 300 720p        # 5 minutes at 720p
FL_RGB888=1 ./usbdisplay 60 720p   # 24-bit colour (fine at 720p, flickers at 1080p)
```

The first run needs **Screen Recording** permission for your terminal (System Settings > Privacy & Security).
Plug the adapter in and connect a monitor to its HDMI port first.

Modes: `480p`, `720p`, `1080p` (60 Hz). Environment: `FL_RGB888`, `FL_NODITHER`, `FL_VERBOSE` (print every register write).

`tools/` has small read-only helpers: `probe` (dump USB descriptors), `i2c_id` (read the HDMI bridge ID),
`nightshade_status` (read Night Shift state through the private CoreBrightness API), `virtual_display_test`.

## Tested

- Adapter: FL2000 `1d5c:2000` with IT66121 HDMI bridge, connected at USB 3.0 SuperSpeed (5 Gb/s).
- Mac: MacBook Pro 13" M1 (MacBookPro17,1), macOS 27.0.1.
- Monitor: one 1080p monitor over HDMI.
- Soak: 150 s runs at 1080p RGB565 and 120 s at 720p with 0 USB errors; a 9-minute test-pattern soak earlier.

## Known limitations

**Not done yet**
- Command-line only. No menu-bar app, no start at login.
- **No hotplug or sleep handling.** Unplugging the adapter, sleeping the Mac or unplugging the monitor while it runs is unhandled; restart the program.
- Only fixed modes (480p, 720p, 1080p at 60 Hz). The monitor's EDID is not read, so native or other resolutions and refresh rates are not detected or offered. No HiDPI/Retina scaled modes.
- **No audio.** Output is DVI signalling (no HDMI infoframes), so no HDMI audio.
- **No Night Shift / f.lux / colour management** on this display. The virtual display is captured before any colour adjustment is applied. (Planned: read Night Shift state and apply a matching tint.)
- Only the FL2000 + IT66121 combination is supported; the program stops if the bridge ID is not an IT66121. VGA dongles (FL2000DX with a VGA DAC), other bridges, multiple adapters and Intel Macs are untested.

**Bandwidth and image quality**
- **1080p at 24-bit colour (about 373 MB/s) flickers** for a second or two every 20 to 30 seconds even with zero USB errors, because it sits at the practical ceiling of USB 3.0. That is why 16-bit RGB565 (about 249 MB/s) with a 4x4 ordered dither is the default at 1080p. Banding is largely hidden by the dither but 16-bit colour is still 16-bit colour.
- 720p at 24-bit colour was clean.
- The frame is resent about 60 times a second even when nothing changes (the chip has no frame buffer), so the USB link and some CPU stay busy continuously. Conversion costs about 3 to 5 ms a frame on an M1.
- The chip has a compression mode that the vendor's driver uses; this project does not implement it. It would allow 24-bit 1080p and likely more.

**Reliability and risk**
- Uses the **private `CGVirtualDisplay` API**, which Apple can change or remove at any time. Also private: CoreBrightness (only in the optional `nightshade_status` tool).
- The stream stall recovery is a heuristic (cancel transfers, clear the endpoint halt, resubmit). It recovered every stall seen, but is lightly tested.
- The program writes adapter registers. It deliberately never touches the read-to-clear status register (0x8000), the SPI/EEPROM bits, or HDCP/DDC registers, and no EEPROM is ever written. Still: alpha, no warranty.
- Frame pacing is driven by transfer completion, not a real vblank, and the capture rate depends on how much changes on screen.

## Planned features

**Compression** (the biggest quality win)
- Investigate the FL2000's hardware compression mode (control bit 24 of the pixel-clock register, which the vendor's drivers use and open drivers leave off). The format is undocumented, so this needs independent analysis and a clean-room encoder.
- Goal: full 24-bit colour at 1080p without flicker, plus headroom for higher resolutions or more than one adapter.
- Adaptive quality: raise or lower the compression level based on measured USB throughput.
- Optional, never the default until proven: uncompressed RGB565/RGB888 stay available.

**Night Shift (preferred) and f.lux support**
- Night Shift: read its state through the private CoreBrightness `CBBlueLightClient` (enabled, schedule, colour temperature) and apply a matching warm tint in the frame-conversion step, so the extra monitor follows Night Shift like the built-in display. Needs verification of which status fields are reliable (the `nightshade_status` tool exists for this).
- f.lux and other gamma-table tools: the virtual display accepts and stores a gamma table, so the app can read the table set on it and apply it to the captured frames.
- Both live in the converter (a per-channel lookup table), so the cost should be negligible.

**App and reliability**
- Menu-bar app with start at login and a resolution/colour-depth menu.
- Hotplug, sleep/wake and monitor-unplug handling with automatic reconnect.
- Read the monitor's EDID (via the bridge's DDC) and offer native modes; more refresh rates.
- Idle optimisation: reduce work when nothing on screen is changing.
- HDMI audio (needs infoframes and an audio path; research needed).
- Support for other FL2000 variants and bridge chips, and multiple adapters.

## Credits and licence

Register layouts and the bring-up sequence were learned by reading the documentation and source of
[klogg/fl2000_drm](https://github.com/klogg/fl2000_drm) (GPL-2.0) and its fork lineage. This is an independent
implementation, not a port, but because it follows that programming sequence it is released under
**GPL-2.0** (see `LICENSE`). No code or binaries from the vendor's drivers are included or used.

Not affiliated with Fresco Logic, ITE or Apple. All trademarks belong to their owners.
