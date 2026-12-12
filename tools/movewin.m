// Test workload: a window with moving colour bars that hops between the displays every few seconds,
// so that every run of the driver sees the same screen activity. Usage: movewin [seconds=600] [hop_seconds=5|0 for still]
#import <Cocoa/Cocoa.h>
@interface V : NSView @end
@implementation V { int n; }
- (void)drawRect:(NSRect)r {
    n++;
    [[NSColor colorWithHue:fmodf(n * 0.01f, 1) saturation:0.7 brightness:0.9 alpha:1] setFill]; NSRectFill(self.bounds);
    for (int i = 0; i < 12; i++) { [[NSColor colorWithWhite:(i % 2) alpha:1] setFill]; NSRectFill(NSMakeRect(fmod(n * 7 + i * 90, self.bounds.size.width), 0, 40, self.bounds.size.height)); }
    [[NSString stringWithFormat:@"frame %d", n] drawAtPoint:NSMakePoint(20, 20) withAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:48], NSForegroundColorAttributeName: NSColor.blackColor }];
}
@end
int main(int argc, char **argv) {
    @autoreleasepool {
        double secs = argc > 1 ? atof(argv[1]) : 600, hop = argc > 2 ? atof(argv[2]) : 5;
        NSApplication *app = [NSApplication sharedApplication]; [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 900, 600) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        V *v = [[V alloc] initWithFrame:NSMakeRect(0, 0, 900, 600)]; w.contentView = v; w.title = @"movewin"; [w makeKeyAndOrderFront:nil]; [app activateIgnoringOtherApps:YES];
        [NSTimer scheduledTimerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *t) { if (hop > 0) [v setNeedsDisplay:YES]; }];
        __block int which = 0;
        if (hop > 0) [NSTimer scheduledTimerWithTimeInterval:hop repeats:YES block:^(NSTimer *t) {
            NSArray<NSScreen *> *s = NSScreen.screens; if (s.count < 2) return;
            which = (which + 1) % s.count; NSRect vf = s[which].visibleFrame;
            [w setFrame:NSMakeRect(NSMidX(vf) - 450, NSMidY(vf) - 300, 900, 600) display:YES animate:YES];
        }];
        [NSTimer scheduledTimerWithTimeInterval:secs repeats:NO block:^(NSTimer *t) { [NSApp terminate:nil]; }];
        [app run];
    }
    return 0;
}
