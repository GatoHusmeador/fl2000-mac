// Read-only: query Night Shift state via the private CoreBrightness CBBlueLightClient.
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <dlfcn.h>
typedef struct { int hour; int minute; } Time;
typedef struct { Time from; Time to; } Sched;
typedef struct {
    char active; char enabled; char sunSchedulePermitted; int mode;
    Sched schedule; unsigned long long disableFlags; char available;
} Status;
int main(void) {
    @autoreleasepool {
        void *h = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW);
        printf("CoreBrightness loaded: %s\n", h ? "yes" : "NO");
        Class c = NSClassFromString(@"CBBlueLightClient");
        printf("CBBlueLightClient class: %s\n", c ? "found" : "NOT FOUND");
        if (!c) return 1;
        id cl = [[c alloc] init];
        Status st; memset(&st, 0, sizeof st);
        BOOL ok = ((BOOL (*)(id, SEL, Status *))objc_msgSend)(cl, NSSelectorFromString(@"getBlueLightStatus:"), &st);
        printf("getBlueLightStatus: %s\n", ok ? "ok" : "failed");
        printf("  active (tinting right now): %d\n  enabled: %d\n  mode (0 off, 1 sunset-sunrise, 2 custom): %d\n  schedule %02d:%02d -> %02d:%02d\n  available: %d\n",
               st.active, st.enabled, st.mode, st.schedule.from.hour, st.schedule.from.minute, st.schedule.to.hour, st.schedule.to.minute, st.available);
        float strength = -1;
        BOOL ok2 = ((BOOL (*)(id, SEL, float *))objc_msgSend)(cl, NSSelectorFromString(@"getStrength:"), &strength);
        printf("getStrength: %s, strength %.3f\n", ok2 ? "ok" : "failed", strength);
        float cct = -1;
        if ([cl respondsToSelector:NSSelectorFromString(@"getCCT:")])
            printf("getCCT: %s, %.0f K\n", ((BOOL (*)(id, SEL, float *))objc_msgSend)(cl, NSSelectorFromString(@"getCCT:"), &cct) ? "ok" : "failed", cct);
    }
    return 0;
}
