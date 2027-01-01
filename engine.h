// FL2000 engine: adapter bring-up, virtual display, capture and USB streaming.
// All calls must be made from one serial context (the CLI and the app each use a single
// serial queue), except fl_present(), which is safe to call at any time.
#ifndef ENGINE_H
#define ENGINE_H
#include <stddef.h>

// Is a 1d5c:2000 adapter on the USB bus right now? Does not open or claim it.
int fl_present(void);

// Wire formats. Compressed uses the chip's run-length decoder (15-bit color) and needs far
// less USB bandwidth than the raw formats.
enum fl_format { FL_COMPRESSED = 0, FL_RGB565_DITHER, FL_RGB565, FL_RGB888, FL_COMPRESSED24,
                FL_AUTO };   // FL_AUTO: plain 24-bit on a USB 3 link, compressed on USB 2

// 0 = short queue, 1 = deep queue (fewer flickers, about 30 ms more lag), 2 = adaptive: starts at 5 frames, deepens the
// moment a frame is late and relaxes after 90 quiet seconds. Takes effect at the next fl_start().
void fl_set_buffering(int deep);

// Mode names are "480p"-style strings; pass "auto" to start at the default (1080p).
// fl_tick() returns -3 when the user picked another resolution in macOS Displays settings;
// restart with fl_requested_mode().
// Experiments: fixed number of frames in flight (2-6, 0 = normal), chip status register logging, and a deliberate
// 150 ms starvation of the chip every 20 s to see whether it reports it. Take effect at the next fl_start().
void fl_set_depth(int n);
void fl_jitter_stats(unsigned long *over20);                        // completion gaps over 20 ms since the last call
void fl_set_audio(int on);                                         // experimental: HDMI signalling + audio setup (needs sound playing to the adapter's USB audio device)
// 0 if the adapter has no IT66121 HDMI bridge (the VGA output is used, with no HDMI audio set-up). Known after the first start; 1 before.
int fl_has_bridge(void);
void fl_set_libusb_rt(int on);                                   // give libusb's own thread real-time scheduling
void fl_latency_stats(double *avg_ms, double *max_ms, unsigned long *n);   // capture -> transfer done, since the last call

// 1 = convert the raw formats (24-bit, 16-bit dithered) on the GPU. Takes effect at the next fl_start().

// Optional experiment: send each frame as n back-to-back bulk transfers (1 = one transfer). Takes effect at the next fl_start().
void fl_set_chunks(int n);

const char *fl_current_mode(void);
const char *fl_requested_mode(void);

// Bring the adapter up in the given mode ("480p", "720p", "1080p"), create the virtual
// display and start streaming. Blocks for about 3 seconds.
// Returns 0 on success; otherwise -1 with a message in err, and everything is cleaned up.
#define FL_NO_MONITOR (-2)                 // fl_start(): nothing is plugged into the adapter's HDMI port
#define FL_DEAD_START (-3)                 // fl_start(): not one frame got through; start again at once (at most twice in a row)
int fl_start(const char *mode, enum fl_format format, char *err, size_t errlen);
// 1 if the last start failed because the adapter stopped answering or left USB: worth a quick retry.
int fl_usb_failed(void);
// Ejects the adapter's installer drive before a start, so that the start does not run into macOS mounting it (#90).
// Never blocks. Returns 1 when fl_start() may go ahead, 0 = call again shortly. Only for use while stopped.
int fl_drive_clear(void);
// Refuses to let macOS mount the adapter's installer drive for as long as the program runs. Call once, at launch.
void fl_drive_watch(void);
// 1 if the adapter reports a monitor on its HDMI port. Only for use while stopped.
int fl_monitor_present(void);

// What to give up when a USB 3 link cannot carry 1080p60: speed (1080p at 30 Hz, or 40/50 Hz if allowed because the
// monitor takes them; the default), sharpness (send 720p) or color (1080p in 16-bit). 720p is the safety net for all
// three. macOS keeps its 1080p display. Takes effect at the next fl_start().
// FL_USE_COMPRESSION (experimental) keeps 1080p and 24-bit color by compressing, then lowers the refresh rate as for
// speed. Compressed frames can stall the chip; the stream is restarted when that happens.
enum fl_weak { FL_GIVE_UP_SPEED = 0, FL_GIVE_UP_SHARPNESS, FL_GIVE_UP_COLOR, FL_USE_COMPRESSION };
// 1 if the running stream is on a USB 2 link, where none of this applies.
int fl_usb2(void);
// 1 if the monitor's EDID was read at the last start: the fallback refresh rates then come from the monitor, not from a setting.
int fl_monitor_lists_rates(void);
void fl_set_weak(int give_up, int allow_40, int allow_50);
// 1 = act as if the monitor gave no EDID (built-in modes, the saved refresh-rate setting). For monitors with a wrong EDID. Takes effect at the next fl_start().
void fl_set_ignore_edid(int on);
// NULL while sending what was asked for; otherwise what is being sent because the link is too slow. The engine only
// steps down; the next fl_start() checks the link again.
const char *fl_weak_link(void);

// Size in bytes of the most recently prepared frame.
unsigned fl_frame_size(void);

// Stop streaming, remove the virtual display and release the adapter. Safe to call any time.
void fl_stop(void);
// As fl_stop(), but the virtual display stays, for a restart at another resolution: macOS keeps its windows and its place
// in the arrangement. The next fl_start() reuses it if it still fits, else replaces it; a failed start removes it. If no
// start follows, the caller removes it with fl_drop_display() (or fl_stop()).
void fl_stop_keep_display(void);
// Removes a kept virtual display. Only for use while stopped.
void fl_drop_display(void);

// Call every ~250 ms while running. Restarts a stalled stream itself.
// Returns 0 = healthy, -1 = adapter gone or USB failure, -2 = stuck/capture died (restart needed),
// -3 = another resolution was picked in macOS, -4 = the monitor's cable was pulled out of the adapter.
int fl_tick(void);

// Average and worst time (ms) spent converting or encoding one frame since the last call.
void fl_encode_stats(double *avg_ms, double *max_ms, unsigned long *frames);
void fl_stats(unsigned long *sent, unsigned long *captured, unsigned long *usb_errors, int *stalls);
void fl_set_verbose(int v);

#endif
