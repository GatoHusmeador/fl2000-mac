// FL2000 Display: menu-bar app around the FL2000 engine.
// Starts the extra display when the adapter is plugged in, stops it when it is removed,
// follows sleep/wake, and keeps its settings in user defaults.
#import <AppKit/AppKit.h>
#import <ServiceManagement/ServiceManagement.h>
#include "../engine.h"

typedef NS_ENUM(int, AppState) { StWaiting, StStarting, StRunning, StError, StDisabled, StSleeping };

@interface Delegate : NSObject <NSApplicationDelegate>
@property(strong) NSStatusItem *item;
@property(strong) NSMenuItem *statusLine, *enableItem, *loginItem;
@property(strong) NSArray<NSMenuItem *> *modeItems, *colourItems;
@property(strong) dispatch_queue_t q;             // serial queue for every engine call
@property(strong) dispatch_source_t timer;
@property(strong) id activity;                    // keeps App Nap off while streaming
// state below is only touched on q
@property AppState state;
@property(copy) NSString *message;
@property int ticks, holdoff;                      // holdoff counts 250 ms ticks
@property BOOL sleeping, askedForAccess;
@end

static NSArray *kModes, *kColourTitles;

@implementation Delegate

- (NSUserDefaults *)d { return NSUserDefaults.standardUserDefaults; }
- (BOOL)enabled { return ![self.d boolForKey:@"disabled"]; }
- (NSString *)mode { return [self.d stringForKey:@"mode"] ?: @"1080p"; }
- (NSInteger)colour { return [self.d integerForKey:@"format"]; }          // enum fl_format; 0 = compressed

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    // log to a file in ~/Library/Logs (trim when large)
    NSString *log = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/FL2000Display.log"];
    NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:log error:nil];
    if ([attr fileSize] > 1000000) [NSFileManager.defaultManager removeItemAtPath:log error:nil];
    freopen(log.fileSystemRepresentation, "a", stdout); freopen(log.fileSystemRepresentation, "a", stderr);
    setvbuf(stdout, NULL, _IOLBF, 0); setvbuf(stderr, NULL, _IOLBF, 0);
    printf("---- FL2000 Display started %s\n", NSDate.date.description.UTF8String);

    kModes = @[ @"720p", @"1080p", @"480p" ];
    kColourTitles = @[ @"Compressed (recommended)", @"16-bit raw, dithered", @"16-bit raw", @"24-bit raw (720p or lower)" ];

    // A menu-bar app is a background app: without this macOS throttles its timers and threads
    // (App Nap) and the USB stream stalls every few seconds.
    self.activity = [NSProcessInfo.processInfo beginActivityWithOptions:(NSActivityUserInitiated | NSActivityLatencyCritical)
                                                                  reason:@"Streaming frames to a USB display"];
    dispatch_queue_attr_t qa = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    self.q = dispatch_queue_create("fl2000.engine", qa);
    self.state = StWaiting; self.message = @"";
    [self buildMenu];
    [self refreshUI];

    NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
    [nc addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [nc addObserver:self selector:@selector(didWake:) name:NSWorkspaceDidWakeNotification object:nil];

    self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.q);
    dispatch_source_set_timer(self.timer, DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC, 20 * NSEC_PER_MSEC);
    __weak Delegate *ws = self;
    dispatch_source_set_event_handler(self.timer, ^{ [ws tick]; });
    dispatch_resume(self.timer);
}

- (void)applicationWillTerminate:(NSNotification *)n {
    dispatch_sync(self.q, ^{ fl_stop(); });
}

// ---------------- menu ----------------
- (void)buildMenu {
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *m = [[NSMenu alloc] init];
    self.statusLine = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    self.statusLine.enabled = NO;
    [m addItem:self.statusLine];
    [m addItem:NSMenuItem.separatorItem];
    self.enableItem = [[NSMenuItem alloc] initWithTitle:@"Enable extra display" action:@selector(toggleEnabled:) keyEquivalent:@""];
    self.enableItem.target = self;
    [m addItem:self.enableItem];

    NSMenuItem *rm = [[NSMenuItem alloc] initWithTitle:@"Resolution" action:nil keyEquivalent:@""];
    NSMenu *rs = [[NSMenu alloc] init]; NSMutableArray *mi = [NSMutableArray array];
    for (NSString *s in kModes) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[s stringByAppendingString:@" (60 Hz)"] action:@selector(pickMode:) keyEquivalent:@""];
        it.target = self; it.representedObject = s; [rs addItem:it]; [mi addObject:it];
    }
    rm.submenu = rs; self.modeItems = mi; [m addItem:rm];

    NSMenuItem *cm = [[NSMenuItem alloc] initWithTitle:@"Picture format" action:nil keyEquivalent:@""];
    NSMenu *cs = [[NSMenu alloc] init]; NSMutableArray *ci = [NSMutableArray array];
    for (NSUInteger i = 0; i < kColourTitles.count; i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:kColourTitles[i] action:@selector(pickColour:) keyEquivalent:@""];
        it.target = self; it.tag = i; [cs addItem:it]; [ci addObject:it];
    }
    cm.submenu = cs; self.colourItems = ci; [m addItem:cm];

    [m addItem:NSMenuItem.separatorItem];
    self.loginItem = [[NSMenuItem alloc] initWithTitle:@"Open at login" action:@selector(toggleLogin:) keyEquivalent:@""];
    self.loginItem.target = self; [m addItem:self.loginItem];
    NSMenuItem *lg = [[NSMenuItem alloc] initWithTitle:@"Show log" action:@selector(showLog:) keyEquivalent:@""];
    lg.target = self; [m addItem:lg];
    [m addItem:NSMenuItem.separatorItem];
    [m addItem:[[NSMenuItem alloc] initWithTitle:@"Quit FL2000 Display" action:@selector(terminate:) keyEquivalent:@"q"]];
    self.item.menu = m;
}

// call from any thread
- (void)refreshUI {
    dispatch_async(dispatch_get_main_queue(), ^{
        AppState st = self.state; NSString *msg = self.message;
        NSString *line, *sym = @"display";
        switch (st) {
            case StRunning:  line = [NSString stringWithFormat:@"Streaming %@", [self mode]]; break;
            case StStarting: line = @"Starting…"; break;
            case StWaiting:  line = @"Waiting for the adapter (plug it in)"; sym = @"display.trianglebadge.exclamationmark"; break;
            case StDisabled: line = @"Off"; sym = @"display.slash"; break;
            case StSleeping: line = @"Paused while the Mac sleeps"; break;
            case StError:    line = [@"Problem: " stringByAppendingString:msg ?: @""]; sym = @"exclamationmark.triangle"; break;
        }
        self.statusLine.title = line;
        NSImage *img = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"FL2000 Display"];
        self.item.button.image = img;
        self.enableItem.state = [self enabled] ? NSControlStateValueOn : NSControlStateValueOff;
        for (NSMenuItem *it in self.modeItems) it.state = [it.representedObject isEqual:[self mode]] ? NSControlStateValueOn : NSControlStateValueOff;
        for (NSMenuItem *it in self.colourItems) it.state = it.tag == [self colour] ? NSControlStateValueOn : NSControlStateValueOff;
        self.loginItem.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    });
}

- (void)toggleEnabled:(id)s {
    [self.d setBool:[self enabled] forKey:@"disabled"];   // flips
    dispatch_async(self.q, ^{ [self applySettings]; });
}
- (void)pickMode:(NSMenuItem *)it {
    [self.d setObject:it.representedObject forKey:@"mode"];
    dispatch_async(self.q, ^{ [self applySettings]; });
}
- (void)pickColour:(NSMenuItem *)it {
    [self.d setInteger:it.tag forKey:@"format"];
    dispatch_async(self.q, ^{ [self applySettings]; });
}
- (void)toggleLogin:(id)s {
    NSError *e = nil;
    SMAppService *svc = SMAppService.mainAppService;
    if (svc.status == SMAppServiceStatusEnabled) [svc unregisterAndReturnError:&e]; else [svc registerAndReturnError:&e];
    if (e) { NSAlert *a = [[NSAlert alloc] init]; a.messageText = @"Could not change Open at login"; a.informativeText = e.localizedDescription; [a runModal]; }
    [self refreshUI];
}
- (void)showLog:(id)s {
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/FL2000Display.log"]]];
}

// ---------------- engine control (all on self.q) ----------------
- (void)applySettings {          // settings changed: restart with the new ones
    if (self.state == StRunning || self.state == StStarting) fl_stop();
    self.state = [self enabled] ? StWaiting : StDisabled;
    self.holdoff = 0;
    [self refreshUI];
}

- (void)willSleep:(NSNotification *)n {
    dispatch_sync(self.q, ^{
        self.sleeping = YES;
        if (self.state == StRunning) fl_stop();
        self.state = StSleeping; [self refreshUI];
    });
}
- (void)didWake:(NSNotification *)n {
    dispatch_async(self.q, ^{
        self.sleeping = NO;
        self.state = [self enabled] ? StWaiting : StDisabled;
        self.holdoff = 12;       // 3 s for USB to come back
        [self refreshUI];
    });
}

- (void)tick {
    self.ticks++;
    if (self.state == StRunning) {
        int r = fl_tick();
        // No fl_present() poll here: enumerating USB while streaming disturbs the adapter. Unplugging is
        // detected from the transfer errors (fl_tick returns -1).
        if (r) {
            printf("stream ended (%d); stopping\n", r);
            fl_stop();
            self.state = [self enabled] ? StWaiting : StDisabled;
            self.holdoff = r == -1 ? 8 : 4;
            [self refreshUI];
        }
        return;
    }
    if (self.holdoff > 0) { self.holdoff--; return; }
    if (self.sleeping || ![self enabled]) return;
    if (self.state == StDisabled || self.state == StSleeping) self.state = StWaiting;
    if (self.ticks % 8 != 0) return;                       // look for the adapter every 2 s
    if (!fl_present()) {
        if (self.state == StError) { self.state = StWaiting; [self refreshUI]; }
        return;
    }
    // Never touch the adapter until Screen Recording is allowed: a failed start blanks the monitor.
    if (!CGPreflightScreenCaptureAccess()) {
        if (!self.askedForAccess) { self.askedForAccess = YES; CGRequestScreenCaptureAccess(); }
        if (self.state != StError) printf("waiting for Screen Recording permission\n");
        self.state = StError;
        self.message = @"allow Screen Recording for FL2000 Display (System Settings > Privacy & Security)";
        [self refreshUI];
        return;
    }
    self.state = StStarting; [self refreshUI];
    char err[256] = "";
    NSInteger c = [self colour];
    int rc = fl_start([[self mode] UTF8String], (enum fl_format)c, err, sizeof err);
    if (rc) {
        printf("start failed: %s\n", err);
        self.state = StError; self.message = [NSString stringWithUTF8String:err];
        self.holdoff = 120;                                 // retry in 30 s (a retry blanks the monitor)
    } else {
        self.state = StRunning; self.message = @"";
    }
    [self refreshUI];
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;   // menu bar only, no Dock icon
        Delegate *d = [[Delegate alloc] init];
        app.delegate = d;
        [app run];
    }
    return 0;
}
