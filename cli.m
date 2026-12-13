// usbdisplay: command-line front end for the FL2000 engine.
// Usage: usbdisplay [seconds] [480p|720p|1080p]      (defaults: 3600, 1080p)
// Default is the compressed format.
// Env:   FL_RGB565=1  raw 16-bit, dithered
//        FL_RGB888=1  raw 24-bit (flickers at 1080p; fine at 720p)
//        FL_VERBOSE=1   print every register write
#import <Foundation/Foundation.h>
#include <sys/resource.h>
#include <signal.h>
#include "engine.h"

static volatile int quit = 0;
static void on_sigint(int s) { (void)s; quit = 1; }

int main(int argc, char **argv) {
    @autoreleasepool {
        int secs = argc > 1 ? atoi(argv[1]) : 3600;
        const char *mode = argc > 2 ? argv[2] : "1080p";
        fl_set_verbose(getenv("FL_VERBOSE") != NULL);
        signal(SIGINT, on_sigint);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            char err[256] = "";
            fl_set_buffering(getenv("FL_ADAPT") ? 2 : getenv("FL_DEEP") != NULL);
            if (getenv("FL_CHUNKS")) fl_set_chunks(atoi(getenv("FL_CHUNKS")));
            fl_set_gpu(getenv("FL_GPU") != NULL);
            fl_set_depth(getenv("FL_DEPTH") ? atoi(getenv("FL_DEPTH")) : 0);
            fl_set_libusb_rt(getenv("FL_LIBUSB_RT") != NULL);
            fl_set_audio(getenv("FL_AUDIO") != NULL);
            fl_set_chipdiag(getenv("FL_CHIPDIAG") != NULL);
            fl_set_starve(getenv("FL_STARVE") != NULL);
            enum fl_format fmt = getenv("FL_C24") ? FL_COMPRESSED24 : getenv("FL_RGB888") ? FL_RGB888 : getenv("FL_RGB565") ? FL_RGB565_DITHER : FL_COMPRESSED;
            if (fl_start(mode, fmt, err, sizeof err)) {
                fprintf(stderr, "failed: %s\n", err);
                exit(2);
            }
            printf("Running %d s; Ctrl-C to stop.\n", secs); fflush(stdout);
            unsigned long lastsent = 0;
            for (int tick = 0; tick < secs * 4 && !quit; tick++) {
                usleep(250000);
                int r = fl_tick();
                if (r) { fprintf(stderr, "stopping: %s\n", r == -1 ? "adapter gone or USB failure" : "stream stuck or capture stopped"); break; }
                if (tick % 20 == 19) {
                    unsigned long sent, cap, errs; int stalls;
                    fl_stats(&sent, &cap, &errs, &stalls);
                    double eavg, emax; unsigned long ef; fl_encode_stats(&eavg, &emax, &ef);
                    static double lastcpu; struct rusage ru; getrusage(RUSAGE_SELF, &ru);
                    double cpu = ru.ru_utime.tv_sec * 1e3 + ru.ru_utime.tv_usec / 1e3 + ru.ru_stime.tv_sec * 1e3 + ru.ru_stime.tv_usec / 1e3;
                    double cpu_ms = cpu - lastcpu; lastcpu = cpu;
                    printf("  process CPU %.0f ms in 5 s (%.1f%% of one core), %.2f ms per converted frame\n", cpu_ms, cpu_ms / 50.0, ef ? cpu_ms / ef : 0.0);
                    printf("  t=%3ds  sent %lu/s  frame %u KB  | USB errors %lu, stalls %d | convert/encode: %lu frames, avg %.2f ms, worst %.2f ms\n", (tick + 1) / 4, (sent - lastsent) / 5, fl_frame_size() / 1024, errs, stalls, ef, eavg, emax);
                    double lavg, lmax; unsigned long ln; fl_latency_stats(&lavg, &lmax, &ln);
                    unsigned long j20; fl_jitter_stats(&j20);
                    printf("  latency capture->sent: avg %.1f ms, worst %.1f ms over %lu new frames (add ~17 ms scan-out); completion gaps over 20 ms: %lu\n", lavg, lmax, ln, j20);
                    fflush(stdout);
                    lastsent = sent;
                }
            }
            puts("stopping...");
            fl_stop();
            exit(0);
        });
        CFRunLoopRun();
    }
    return 0;
}
