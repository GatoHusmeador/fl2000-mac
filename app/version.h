// Version comparison used by the update check (kept apart so the tests can use it).
#import <Foundation/Foundation.h>
// "0.4.2-beta" -> 0.4.2 (suffix ignored); > 0 when a is newer than b
static inline int fl_compare_versions(NSString *a, NSString *b) {
    NSArray *x = [[[a stringByReplacingOccurrencesOfString:@"v" withString:@""] componentsSeparatedByString:@"-"].firstObject componentsSeparatedByString:@"."];
    NSArray *y = [[[b stringByReplacingOccurrencesOfString:@"v" withString:@""] componentsSeparatedByString:@"-"].firstObject componentsSeparatedByString:@"."];
    for (NSUInteger i = 0; i < MAX(x.count, y.count); i++) {
        int p = i < x.count ? [x[i] intValue] : 0, q = i < y.count ? [y[i] intValue] : 0;
        if (p != q) return p > q ? 1 : -1;
    }
    return 0;
}
