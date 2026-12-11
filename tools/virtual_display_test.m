// Create a 1920x1080@60 virtual display with the private CGVirtualDisplay API, list displays, wait, exit.
// The display disappears when this process ends.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)w height:(NSUInteger)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic) unsigned int hiDPI;
@property(nonatomic, retain) NSArray *modes;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic, retain) NSString *name;
@property(nonatomic) unsigned int maxPixelsWide, maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int productID, vendorID, serialNum;
@property(nonatomic, retain) dispatch_queue_t queue;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property(readonly) unsigned int displayID;
@end

static void list(const char *title) {
    CGDirectDisplayID ids[16]; uint32_t n = 0;
    CGGetOnlineDisplayList(16, ids, &n);
    printf("%s (%u online):\n", title, n);
    for (uint32_t i = 0; i < n; i++) {
        CGRect b = CGDisplayBounds(ids[i]);
        printf("  id %u  %.0fx%.0f at (%.0f,%.0f)%s%s\n", ids[i], b.size.width, b.size.height, b.origin.x, b.origin.y,
               CGDisplayIsMain(ids[i]) ? " main" : "", CGDisplayIsBuiltin(ids[i]) ? " built-in" : "");
    }
}

int main(void) {
    @autoreleasepool {
        list("before");
        CGVirtualDisplayDescriptor *d = [[CGVirtualDisplayDescriptor alloc] init];
        d.name = @"FL2000 virtual";
        d.maxPixelsWide = 1920; d.maxPixelsHigh = 1080;
        d.sizeInMillimeters = CGSizeMake(509, 286);
        d.vendorID = 0x1d5c; d.productID = 0x2000; d.serialNum = 1;
        d.queue = dispatch_get_main_queue();
        CGVirtualDisplay *v = [[CGVirtualDisplay alloc] initWithDescriptor:d];
        if (!v) { puts("CGVirtualDisplay init failed"); return 1; }
        CGVirtualDisplaySettings *s = [[CGVirtualDisplaySettings alloc] init];
        s.hiDPI = 0;
        s.modes = @[ [[CGVirtualDisplayMode alloc] initWithWidth:1920 height:1080 refreshRate:60] ];
        BOOL ok = [v applySettings:s];
        printf("applySettings: %s, displayID %u\n", ok ? "ok" : "FAILED", v.displayID);
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:3]];
        list("after");
        printf("waiting 9 s; the virtual display exists now (check System Settings > Displays)\n");
        fflush(stdout);
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:9]];
    }
    puts("exiting; display goes away");
    return 0;
}
