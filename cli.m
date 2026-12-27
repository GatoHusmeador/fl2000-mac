// usbdisplay: command-line front end for the FL2000 engine.
// Usage: usbdisplay [seconds] [mode] [c24] [smooth|color|comp] [40] [50]      (defaults: 3600, 1080p; c24 = compressed 24-bit)
// Default is the compressed format.
// Same defaults as the menu-bar app: compressed format, adaptive buffering, GPU conversion.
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
        fl_set_verbose(0);
        signal(SIGINT, on_sigint); signal(SIGTERM, on_sigint); signal(SIGHUP, on_sigint);   // shut the stream down cleanly
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            char err[256] = "";
            fl_set_buffering(2);      // adaptive, as the app
            fl_set_depth(0);          // adaptive
            fl_set_libusb_rt(1);
            fl_set_audio(0);
            enum fl_format fmt = FL_AUTO;                     // default as the app; "c24" = compressed 24-bit
            int give = FL_GIVE_UP_SPEED, r40 = 0, r50 = 0;   // what to give up on a weak link, as in the app's menu
            for (int i = 3; i < argc; i++) {
                if (!strcmp(argv[i], "c24")) fmt = FL_COMPRESSED24;
                else if (!strcmp(argv[i], "smooth")) give = FL_GIVE_UP_SHARPNESS;
                else if (!strcmp(argv[i], "color")) give = FL_GIVE_UP_COLOR;
                else if (!strcmp(argv[i], "comp")) give = FL_USE_COMPRESSION;
                else if (!strcmp(argv[i], "40")) r40 = 1;
                else if (!strcmp(argv[i], "50")) r50 = 1;
            }
            fl_set_weak(give, r40, r50);
            int rc;
            while ((rc = fl_start(mode, fmt, err, sizeof err)) == FL_DEAD_START) usleep(2000000);   // gives up by itself after two
            if (rc) {
                fprintf(stderr, "failed: %s\n", err);
                exit(2);
            }
            printf("Running %d s; Ctrl-C to stop.\n", secs); fflush(stdout);
            unsigned long lastsent = 0;
            for (int tick = 0; tick < secs * 4 && !quit; tick++) {
                usleep(250000);
                int r = fl_tick();
                if (r) { fprintf(stderr, "stopping: %s\n", r == -4 ? "monitor unplugged" : r == -1 ? "adapter gone or USB failure" : "stream stuck or capture stopped"); break; }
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
