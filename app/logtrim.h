// The app's log is removed at start-up once it is over 1 MB. In its own header so that the unit test can run it.
#import <Foundation/Foundation.h>

static inline void fl_trim_log(NSString *path) {
    NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if ([attr fileSize] > 1000000) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
}
