# fl2000-mac (alpha)

A user-space macOS driver and menu-bar app for **Fresco Logic FL2000** USB 3.0 → HDMI adapters (`1d5c:2000`,
ITE IT66121 HDMI transmitter), written because the vendor's Mac driver is Intel-only kexts and does not run on
Apple Silicon.

It gives an Apple Silicon Mac an **extra external monitor** beyond the one-external-display limit of the base M1,
by doing what DisplayLink does: create a virtual display, capture it in software, and send the pixels over USB.
No kext or DriverKit extension, no reduced security needed.

> **Status: alpha.** Proven on exactly one adapter and one Mac. It works well day to day on the author's desk, but
> expect rough edges. Use at your own risk: it writes registers on the adapter.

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
- **Resolution:** 720p, 1080p, 480p (60 Hz).
- **Picture format:**

  | Format | USB data at 1080p | Notes |
  |---|---|---|
  | Compressed (default) | varies with content, often 10–30% of raw 16-bit | 15-bit colour; some banding ("splotches") in gradients. Best on a weak or shared USB path |
  | 16-bit raw, dithered | about 249 MB/s | Looks very close to 24-bit. Good everyday choice |
  | 16-bit raw | about 249 MB/s | |
  | 24-bit raw | about 373 MB/s | Best picture, least headroom |

- **Open at login**, **Show log** (`~/Library/Logs/FL2000Display.log`).

Arrange the display in System Settings > Displays like any other monitor.

## Command line

```sh
./usbdisplay                      # 1080p compressed until Ctrl-C (default 1 hour)
./usbdisplay 300 720p             # 5 minutes at 720p
FL_RGB565=1 ./usbdisplay          # raw 16-bit, dithered
FL_RGB888=1 ./usbdisplay          # raw 24-bit
```

Quit the app first; only one program can hold the adapter. Debug variables: `FL_TRACE` (report late frames),
`FL_VERBOSE` (print every register write), `FL_DITHER` (experimental row dithering in compressed mode).

`tools/` has small helpers: `probe` (dump USB descriptors), `i2c_id` (read the HDMI bridge ID),
`nightshade_status` (read Night Shift state through the private CoreBrightness API), `virtual_display_test`.

## How it works

1. Brings up the FL2000 (PLL, timing, scan-out) and its IT66121 HDMI bridge over the FL2000's I2C passthrough, using libusb.
2. Creates a virtual display with the private `CGVirtualDisplay` API and forces it to the chosen resolution.
3. Captures it with ScreenCaptureKit, converts the frames (NEON) and streams them over the adapter's bulk endpoint.
4. Keeps six frames queued from a real-time thread, because the chip has no frame buffer: a late frame is a visible flicker.
5. Watches for stalls (the stream occasionally stops with no USB error) and restarts it in about half a second.

### The compressed format

The chip can decode a simple run-length stream (register `0x8004`: bit 31 selects RGB555, bit 24 enables
decompression). It is a series of little-endian 16-bit units:

- bit 15 **set**: one literal pixel (the low 15 bits)
- bit 15 **clear**: repeat the previous pixel this many more times (up to 32767)

As with the raw formats, the two 32-bit halves of every 8-byte word are swapped on the wire. A frame is never
larger than raw 16-bit. When frames get large the encoder ignores low colour bits while matching runs. The format
was worked out by examining the vendor's macOS driver for interoperability; the encoder here is our own and no
vendor code is included.

## Tested

- Adapter: FL2000 `1d5c:2000` with IT66121 HDMI bridge, USB 3.0 SuperSpeed (5 Gb/s).
- Mac: MacBook Pro 13" M1 (MacBookPro17,1), macOS 27.0.1.
- 1080p monitors over HDMI, both directly on the Mac and through USB-C docks.

## Known limitations

**Flicker and bandwidth**
- **Anything else busy on the same USB path can cause flicker**, because the stream uses bulk transfers with no
  reserved bandwidth. Worst seen: sharing a hub with a DisplayLink dock chip driving another screen, where heavy
  animation (moving the macOS Dock between screens) made frames late. Deeper queueing reduced it a lot but not to zero.
  Fixes, in order: use 16-bit instead of 24-bit, use Compressed, or give the adapter its own port.
- Compressed mode does not remove that sensitivity: on one dock path busy content still stalled.
- The frame is resent 60 times a second even when nothing changes.

**Picture**
- Compressed mode is 15-bit with visible banding in smooth gradients. Ordinary dithering would defeat run-length
  compression, and the experimental row dithering made stalls worse.
- Only fixed modes (480p, 720p, 1080p at 60 Hz). The monitor's EDID is not read. No HiDPI/Retina scaled modes.
- **No audio.** Output is DVI signalling (no HDMI infoframes).
- **No Night Shift / f.lux / colour management** on this display: it is captured before any colour adjustment.

**Hardware and software**
- Only FL2000 + IT66121 is supported; the program stops if the bridge ID is different. VGA dongles, other bridges,
  multiple adapters and Intel Macs are untested.
- Uses the **private `CGVirtualDisplay` API**, which Apple can change or remove at any time.
- Sleep/wake handling and Open at login are implemented but not properly tested.
- A monitor that mirrors from another monitor's DisplayPort-out will keep showing that input; select the HDMI input
  on the monitor or unplug the daisy-chain cable.
- The program writes adapter registers. It never writes the EEPROM or touches HDCP/DDC registers. Still: alpha, no warranty.

## Planned

- **Isochronous transfers.** The adapter exposes an isochronous video endpoint (interface 1, endpoint `0x02`, alternate
  settings 1–6 reserving about 131 to 393 MB/s). Reserved bandwidth should end flicker on shared USB paths. Untested
  territory: it is not clear how the chip expects frames on it.
- Better compressed picture quality, and an automatic format choice that falls back to compressed when stalls appear.
- Use the chip's interrupt endpoint to see dropped frames and monitor plug/unplug.
- **Night Shift** support (read its state through CoreBrightness and tint the frames) and **f.lux** (apply the gamma
  table set on the virtual display).
- EDID reading and native modes; idle optimisation; HDMI audio; other FL2000 variants and multiple adapters.

## Credits and licence

Register layouts and the bring-up sequence were learned by reading the documentation and source of
[klogg/fl2000_drm](https://github.com/klogg/fl2000_drm) (GPL-2.0) and its fork lineage. This is an independent
implementation, not a port, but because it follows that programming sequence it is released under
**GPL-2.0** (see `LICENSE`). No code or binaries from the vendor's drivers are included.

The app bundle you build includes a copy of [libusb](https://libusb.info) (LGPL-2.1).

Not affiliated with Fresco Logic, ITE or Apple. All trademarks belong to their owners.
