// FL2000 Display: menu-bar app around the FL2000 engine.
// Starts the extra display when the adapter is plugged in, stops it when it is removed,
// follows sleep/wake, and keeps its settings in user defaults.
#import <AppKit/AppKit.h>
#import "version.h"
#import "logtrim.h"
#import <ServiceManagement/ServiceManagement.h>
#include "../engine.h"

typedef NS_ENUM(int, AppState) { StWaiting, StStarting, StRunning, StError, StDisabled, StSleeping };

@interface Delegate : NSObject <NSApplicationDelegate>
@property(strong) NSStatusItem *item;
@property(strong) NSMenuItem *statusLine, *enableItem, *loginItem, *deepItem, *audioItem, *updateItem;
@property(strong) NSArray<NSMenuItem *> *modeItems, *colorItems;
@property(strong) dispatch_queue_t q;             // serial queue for every engine call
@property(strong) dispatch_source_t timer;
@property(strong) id activity;                    // keeps App Nap off while streaming
// state below is only touched on q
@property AppState state;
@property(copy) NSString *message;
@property int ticks, holdoff;                      // holdoff counts 250 ms ticks
@property BOOL driveWaiting;                       // look every tick while the installer drive is being cleared
@property int quickRetries;                        // failed starts in a row that were retried after 2 s
@property BOOL updatePopupOpen;
@property BOOL sleeping, askedForAccess, noMonitor;
@property int unlockCheck;                         // tick at which to look for frames after an unlock, 0 = none
@property unsigned long unlockCaptured;            // captured frames when the screen was unlocked
@property BOOL screensAsleep;                      // every display is asleep: macOS refuses a new virtual display until one wakes
@property(copy) NSString *weakLink;
@property(strong) NSMenu *weakMenu;
@property(strong) NSMenuItem *weakItem;
@property BOOL usb2, quitting;
@end

static NSArray *kModes, *kColorTitles;

@implementation Delegate

- (NSUserDefaults *)d { return NSUserDefaults.standardUserDefaults; }
- (BOOL)enabled { return ![self.d boolForKey:@"disabled"]; }
- (NSString *)mode { return [self.d stringForKey:@"mode"] ?: @"auto"; }
- (NSInteger)color { return [self.d objectForKey:@"format"] ? [self.d integerForKey:@"format"] : FL_AUTO; }   // enum fl_format

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    // log to a file in ~/Library/Logs (trim when large)
    NSString *log = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/FL2000Display.log"];
    fl_trim_log(log);
    {   // everything the engine prints goes through a pipe so each line gets a time of day
        FILE *lf = fopen(log.fileSystemRepresentation, "a"); int fds[2];
        if (lf && !pipe(fds)) {
            dup2(fds[1], 1); dup2(fds[1], 2); int rd = fds[0];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                FILE *in = fdopen(rd, "r"); char line[1024];
                while (fgets(line, sizeof line, in)) {
                    time_t t = time(NULL); struct tm tm; char ts[16]; localtime_r(&t, &tm); strftime(ts, sizeof ts, "%H:%M:%S ", &tm);
                    fputs(ts, lf); fputs(line, lf); fflush(lf);
                }
            });
        }
    }
    setvbuf(stdout, NULL, _IOLBF, 0); setvbuf(stderr, NULL, _IOLBF, 0);
    printf("---- FL2000 Display %s (build %s) started %s\n", [self version].UTF8String, [self build].UTF8String, NSDate.date.description.UTF8String);

    kModes = @[ @"720p", @"1080p", @"480p" ];
    kColorTitles = @[ @"Compressed 16-bit", @"16-bit raw, dithered", @"16-bit raw", @"24-bit raw", @"Compressed 24-bit (experimental)", @"Auto (recommended): 24-bit on USB 3, compressed on USB 2" ];

    // A menu-bar app is a background app: without this macOS throttles its timers and threads
    // (App Nap) and the USB stream stalls every few seconds.
    // Idle system sleep stays allowed, so an idle Mac can still sleep (and the displays can turn off) overnight.
    self.activity = [NSProcessInfo.processInfo beginActivityWithOptions:(NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical)
                                                                  reason:@"Streaming frames to a USB display"];
    dispatch_queue_attr_t qa = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    self.q = dispatch_queue_create("fl2000.engine", qa);
    fl_drive_watch();                                       // before the adapter can be plugged in (#96)
    self.state = StWaiting; self.message = @"";
    [self buildMenu];
    [self refreshUI];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self quietUpdateCheck]; });
    [NSTimer scheduledTimerWithTimeInterval:3600 target:self selector:@selector(quietUpdateCheck) userInfo:nil repeats:YES];   // the app runs for days

    NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
    [nc addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [nc addObserver:self selector:@selector(didWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [nc addObserver:self selector:@selector(screensDidSleep:) name:NSWorkspaceScreensDidSleepNotification object:nil];
    [nc addObserver:self selector:@selector(screensDidWake:) name:NSWorkspaceScreensDidWakeNotification object:nil];
    self.screensAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0;
    // The stream can start at the lock screen and then get no frames until the user unlocks, so restart it on unlock.
    [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(screenUnlocked:) name:@"com.apple.screenIsUnlocked" object:nil];

    self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.q);
    dispatch_source_set_timer(self.timer, DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC, 20 * NSEC_PER_MSEC);
    __weak Delegate *ws = self;
    dispatch_source_set_event_handler(self.timer, ^{ [ws tick]; });
    dispatch_resume(self.timer);
}

// The main thread must not block here: a start-up on the engine queue needs it, and waiting for that queue froze the
// app. So quitting is answered later, once the engine has stopped. Call terminate: from a run loop source, not from a
// block on the main queue, or the blocks a start-up is waiting for cannot run while the answer is pending.
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    if (self.quitting) return NSTerminateCancel;           // already on the way out
    self.quitting = YES;
    if (self.timer) dispatch_source_cancel(self.timer);     // no new start-up
    printf("quitting\n"); fflush(stdout);
    dispatch_async(self.q, ^{                               // runs after a start-up that is under way
        fl_stop();
        printf("stopped\n"); fflush(stdout);
        dispatch_async(dispatch_get_main_queue(), ^{ [app replyToApplicationShouldTerminate:YES]; });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        printf("the engine did not stop in time; quitting anyway\n"); fflush(stdout);
        [app replyToApplicationShouldTerminate:YES];
    });
    return NSTerminateLater;
}

// ---------------- menu ----------------
- (void)buildMenu {
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *m = [[NSMenu alloc] init];
    if ([self isTestBuild]) {
        NSMenuItem *t = [[NSMenuItem alloc] initWithTitle:@"TEST BUILD: not the released app" action:nil keyEquivalent:@""];
        t.enabled = NO; [m addItem:t]; [m addItem:NSMenuItem.separatorItem];
    }
    self.statusLine = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    self.statusLine.enabled = NO;
    [m addItem:self.statusLine];
    [m addItem:NSMenuItem.separatorItem];
    self.enableItem = [[NSMenuItem alloc] initWithTitle:@"Enable extra display" action:@selector(toggleEnabled:) keyEquivalent:@""];
    self.enableItem.target = self;
    [m addItem:self.enableItem];
    self.audioItem = [[NSMenuItem alloc] initWithTitle:@"HDMI audio (choose \"HZD100\" in Sound settings)" action:@selector(toggleAudio:) keyEquivalent:@""];
    self.audioItem.target = self;
    [m addItem:self.audioItem];
    NSMenuItem *weak = [[NSMenuItem alloc] initWithTitle:@"When the connection is weak" action:nil keyEquivalent:@""];
    self.weakMenu = [[NSMenu alloc] init];
    NSArray *give = @[@"Sharp picture (1080p, full color, lower refresh rate)", @"Smooth picture (720p, full color)",
                      @"Sharp and smooth (1080p60, 16-bit color)",
                      @"Compressed (experimental): 1080p, full color"];         // in the order of enum fl_weak
    for (NSUInteger i = 0; i < give.count; i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:give[i] action:@selector(pickWeak:) keyEquivalent:@""];
        it.target = self; it.tag = (NSInteger)i; [self.weakMenu addItem:it];
    }
    [self.weakMenu addItem:NSMenuItem.separatorItem];       // shown for "Sharp picture" only
    [self.weakMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Lower refresh rate to use" action:nil keyEquivalent:@""]];
    for (NSNumber *hz in @[@30, @40, @50]) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:hz.intValue == 30 ? @"%@ Hz (works on most screens)" : @"Up to %@ Hz (if your screen shows it)", hz]
                                                    action:@selector(pickRate:) keyEquivalent:@""];
        it.target = self; it.tag = hz.integerValue; [self.weakMenu addItem:it];
    }
    weak.submenu = self.weakMenu; [m addItem:weak];
    self.weakItem = weak;

    [m addItem:NSMenuItem.separatorItem];
    self.loginItem = [[NSMenuItem alloc] initWithTitle:@"Open at login" action:@selector(toggleLogin:) keyEquivalent:@""];
    self.loginItem.target = self; [m addItem:self.loginItem];
    NSMenuItem *lg = [[NSMenuItem alloc] initWithTitle:@"Show log" action:@selector(showLog:) keyEquivalent:@""];
    lg.target = self; [m addItem:lg];
    self.updateItem = [[NSMenuItem alloc] initWithTitle:@"Check for Updates…" action:@selector(checkUpdates:) keyEquivalent:@""];
    self.updateItem.target = self; [m addItem:self.updateItem];
    NSMenuItem *ab = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"About FL2000 Display %@", [self version]] action:@selector(showAbout:) keyEquivalent:@""];
    ab.target = self; [m addItem:ab];
    [m addItem:NSMenuItem.separatorItem];
    [m addItem:[[NSMenuItem alloc] initWithTitle:@"Quit FL2000 Display" action:@selector(terminate:) keyEquivalent:@"q"]];
    self.item.menu = m;
}

// call from any thread
- (void)refreshUI {
    dispatch_async(dispatch_get_main_queue(), ^{
        AppState st = self.state; NSString *msg = self.message;
        NSString *line, *sym = @"running";
        switch (st) {
            case StRunning:  line = self.weakLink ? [@"Weak connection: sending " stringByAppendingString:self.weakLink] : [NSString stringWithFormat:@"Streaming %s", fl_current_mode()]; break;
            case StStarting: line = @"Starting…"; break;
            case StWaiting:  line = self.noMonitor ? @"Waiting for a monitor (connect the HDMI cable)" : @"Waiting for the adapter (plug it in)"; sym = @"waiting"; break;
            case StDisabled: line = @"Off"; sym = @"off"; break;
            case StSleeping: line = @"Paused while the Mac sleeps"; break;
            case StError:    line = [@"Problem: " stringByAppendingString:msg ?: @""]; sym = @"error"; break;
        }
        self.statusLine.title = line;
        // our own artwork (app/icons, drawn for this project); black-on-clear template so it follows light/dark mode
        NSImage *img = [NSBundle.mainBundle imageForResource:[@"menu-" stringByAppendingString:sym]];
        if (img) { img.template = YES; img.size = NSMakeSize(18, 18); img.accessibilityDescription = @"FL2000 Display"; }
        else img = [NSImage imageWithSystemSymbolName:@"display" accessibilityDescription:@"FL2000 Display"];
        self.item.button.image = img;
        if ([self isTestBuild]) self.item.button.title = @" TEST";
        self.weakItem.hidden = self.usb2;                   // USB 2 has only the one compressed mode
        self.enableItem.state = [self enabled] ? NSControlStateValueOn : NSControlStateValueOff;
        self.audioItem.state = [self audioOn] ? NSControlStateValueOn : NSControlStateValueOff;
        // no IT66121: the engine sets up no HDMI audio (the item is greyed out in validateMenuItem:)
        self.audioItem.title = fl_has_bridge() ? @"HDMI audio (choose \"HZD100\" in Sound settings)" : @"HDMI audio (not available on this adapter)";
        NSInteger give = [self.d integerForKey:@"weakGiveUp"];
        NSInteger hz = MAX((NSInteger)30, [self.d integerForKey:@"weakHz"]);
        BOOL below = NO;                                    // the refresh rate part, under the separator
        for (NSMenuItem *it in self.weakMenu.itemArray) {
            below = below || it.isSeparatorItem;
            it.hidden = below && ((give != FL_GIVE_UP_SPEED && give != FL_USE_COMPRESSION) || fl_monitor_lists_rates());   // the monitor's EDID decides the rates
            if (it.action == @selector(pickWeak:)) it.state = it.tag == give ? NSControlStateValueOn : NSControlStateValueOff;
            if (it.action == @selector(pickRate:)) it.state = it.tag == hz ? NSControlStateValueOn : NSControlStateValueOff;
        }
        self.loginItem.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    });
}

- (BOOL)validateMenuItem:(NSMenuItem *)item { return item == self.audioItem ? fl_has_bridge() != 0 : YES; }
- (BOOL)audioOn { return [self.d objectForKey:@"audio"] ? [self.d boolForKey:@"audio"] : YES; }   // HDMI mode + audio is on unless switched off
- (void)toggleAudio:(id)s {
    [self.d setBool:![self audioOn] forKey:@"audio"];
    dispatch_async(self.q, ^{ [self applySettings]; });
}
// ---------------- version, About, update check (asks GitHub's public release list; installs nothing) ----------------
static NSString *const kReleasesAPI = @"https://api.github.com/repos/GatoHusmeador/fl2000-mac/releases?per_page=10";
static NSString *const kProjectURL = @"https://github.com/GatoHusmeador/fl2000-mac";
- (NSString *)version { return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?"; }
// The build is the commit it was made from (set when the app is built), so a report says exactly which code ran.
// A test build (make test-app) has its own bundle id ending in ".test"; it says so in the menu bar, the menu and About.
- (BOOL)isTestBuild { return [NSBundle.mainBundle.bundleIdentifier hasSuffix:@".test"]; }
- (NSString *)build { return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?"; }
- (void)lookForUpdate:(void (^)(NSString *latest, NSString *url, NSString *zip, NSString *error))done {
    NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kReleasesAPI]];
    [rq setValue:[NSString stringWithFormat:@"FL2000Display/%@", [self version]] forHTTPHeaderField:@"User-Agent"];   // nothing about the user or machine
    [rq setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    rq.timeoutInterval = 15;
    [[NSURLSession.sharedSession dataTaskWithRequest:rq completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSString *best = nil, *bestURL = nil, *bestZip = nil;
        NSArray *rel = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if (![rel isKindOfClass:NSArray.class]) { done(nil, nil, nil, e ? e.localizedDescription : @"GitHub did not answer with a release list"); return; }
        for (NSDictionary *r1 in rel) {
            if ([r1[@"draft"] boolValue]) continue;
            NSString *tag = r1[@"tag_name"]; if (![tag isKindOfClass:NSString.class]) continue;
            if (!best || fl_compare_versions(tag, best) > 0) {
                best = tag; bestURL = r1[@"html_url"]; bestZip = nil;
                for (NSDictionary *as in r1[@"assets"]) {
                    NSString *u = as[@"browser_download_url"];
                    if ([u isKindOfClass:NSString.class] && [u hasSuffix:@"-macos-arm64.zip"] && [u hasPrefix:@"https://github.com/GatoHusmeador/fl2000-mac/releases/download/"]) bestZip = u;
                }
            }
        }
        done(best, bestURL ?: kProjectURL, bestZip, best ? nil : @"no releases found");
    }] resume];
}
// Alerts are shown from a run loop source, never from a block on the main queue: while such a block sits in a modal
// alert the main queue is not served, and a start-up on the engine queue would wait for the alert to be closed.
- (void)checkUpdates:(id)s {
    [self lookForUpdate:^(NSString *latest, NSString *url, NSString *zip, NSString *err) {
        NSDictionary *u = err ? @{@"error": err} : @{@"latest": latest, @"url": url, @"zip": zip ?: @"", @"asked": @YES};
        [self performSelectorOnMainThread:@selector(showUpdate:) withObject:u waitUntilDone:NO];
    }];
}
// Asked for from the menu, or found by the daily check (then only if newer and not skipped).
- (void)showUpdate:(NSDictionary *)u {
    if (self.updatePopupOpen) return;
    NSAlert *a = [[NSAlert alloc] init];
    NSString *latest = u[@"latest"], *zip = u[@"zip"];
    BOOL asked = [u[@"asked"] boolValue] || u[@"error"], newer = latest && fl_compare_versions(latest, [self version]) > 0;
    BOOL canInstall = newer && zip.length && [[NSFileManager defaultManager] isWritableFileAtPath:NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent];
    NSMutableArray<NSString *> *buttons = [NSMutableArray array];
    if (u[@"error"]) { a.messageText = @"Could not check for updates"; a.informativeText = u[@"error"]; }
    else {
        a.messageText = newer ? [NSString stringWithFormat:@"%@ is available", latest] : @"You're up to date";
        a.informativeText = [NSString stringWithFormat:@"You have %@. The newest release is %@.%@", [self version], latest,
            canInstall ? @"\n\nInstall Update downloads it, replaces this app, clears the old Screen Recording entry and restarts. You will need to allow Screen Recording once more (System Settings > Privacy & Security)." : (newer ? @" Download it from the release page." : @"")];
    }
    if (canInstall) [buttons addObject:@"Install Update"];
    if (newer && (asked || !canInstall)) [buttons addObject:@"Open Release Page"];
    [buttons addObject:newer ? @"Later" : @"OK"];
    if (newer && !asked) [buttons addObject:@"Skip This Version"];
    for (NSString *b in buttons) [a addButtonWithTitle:b];
    [NSApp activateIgnoringOtherApps:YES];
    self.updatePopupOpen = YES;
    NSInteger r = [a runModal] - NSAlertFirstButtonReturn;
    self.updatePopupOpen = NO;
    NSString *picked = r >= 0 && r < (NSInteger)buttons.count ? buttons[r] : nil;
    if ([picked isEqualToString:@"Install Update"]) [self installUpdate:zip version:latest];
    else if ([picked isEqualToString:@"Open Release Page"]) [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:u[@"url"]]];
    else if ([picked isEqualToString:@"Skip This Version"]) [self.d setObject:latest forKey:@"skippedUpdate"];
}
static void failAlert(NSString *what, NSString *why) {
    dispatch_async(dispatch_get_main_queue(), ^{ NSAlert *a = [[NSAlert alloc] init]; a.messageText = what; a.informativeText = why; [a addButtonWithTitle:@"OK"]; [NSApp activateIgnoringOtherApps:YES]; [a runModal]; });
}
// Download the release zip, check it is this app and newer, then hand over to a small script that waits for us to quit,
// swaps the bundle, clears the stale Screen Recording grant (the entry belongs to the old signature) and opens the new copy.
- (void)installUpdate:(NSString *)zipURL version:(NSString *)latest {
    NSURLRequest *rq = [NSURLRequest requestWithURL:[NSURL URLWithString:zipURL]];
    [[NSURLSession.sharedSession downloadTaskWithRequest:rq completionHandler:^(NSURL *tmp, NSURLResponse *resp, NSError *e) {
        if (!tmp || e || ((NSHTTPURLResponse *)resp).statusCode != 200) { failAlert(@"Download failed", e ? e.localizedDescription : @"GitHub did not return the file."); return; }
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *work = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"fl2000-update-%d", getpid()]];
        [fm removeItemAtPath:work error:nil]; [fm createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *zip = [work stringByAppendingPathComponent:@"update.zip"]; [fm moveItemAtURL:tmp toURL:[NSURL fileURLWithPath:zip] error:nil];
        NSString *out = [work stringByAppendingPathComponent:@"new"];
        NSTask *un = [[NSTask alloc] init]; un.launchPath = @"/usr/bin/ditto"; un.arguments = @[@"-x", @"-k", zip, out];
        [un launch]; [un waitUntilExit];
        NSString *app = [out stringByAppendingPathComponent:@"FL2000 Display.app"];
        NSBundle *nb = [NSBundle bundleWithPath:app];
        NSString *nv = [nb objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (un.terminationStatus || !nb || ![nb.bundleIdentifier isEqualToString:NSBundle.mainBundle.bundleIdentifier] || !nv || fl_compare_versions(nv, [self version]) <= 0) {
            failAlert(@"The downloaded update is not valid", @"It is not a newer copy of this app, so nothing was changed."); return; }
        NSTask *cs = [[NSTask alloc] init]; cs.launchPath = @"/usr/bin/codesign"; cs.arguments = @[@"--verify", @"--deep", app];
        [cs launch]; [cs waitUntilExit];
        if (cs.terminationStatus) { failAlert(@"The downloaded update is damaged", @"Its signature did not verify, so nothing was changed."); return; }
        NSString *dest = NSBundle.mainBundle.bundlePath;
        NSString *script = [work stringByAppendingPathComponent:@"swap.sh"];
        NSString *body = @"#!/bin/sh\n"
            "# args: pid new-app dest bundle-id\n"
            "while kill -0 \"$1\" 2>/dev/null; do sleep 0.5; done\n"
            "mv \"$3\" \"$3.old\" || exit 1\n"
            "if /usr/bin/ditto \"$2\" \"$3\"; then rm -rf \"$3.old\"; else rm -rf \"$3\"; mv \"$3.old\" \"$3\"; open \"$3\"; exit 1; fi\n"
            "/usr/bin/tccutil reset ScreenCapture \"$4\" >/dev/null 2>&1\n"
            "open \"$3\"\n";
        [body writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSTask *sw = [[NSTask alloc] init]; sw.launchPath = @"/bin/sh";
        sw.arguments = @[script, [NSString stringWithFormat:@"%d", getpid()], app, dest, NSBundle.mainBundle.bundleIdentifier];
        [sw launch];
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp performSelector:@selector(terminate:) withObject:nil afterDelay:0]; });
    }] resume];
}
- (void)quietUpdateCheck {          // once a day at most. Hidden default `updatecheck` = false turns it off.
    if ([self.d objectForKey:@"updatecheck"] && ![self.d boolForKey:@"updatecheck"]) return;
    NSDate *last = [self.d objectForKey:@"lastupdatecheck"];
    if (last && -[last timeIntervalSinceNow] < 86400) return;
    [self lookForUpdate:^(NSString *latest, NSString *url, NSString *zip, NSString *err) {
        if (err) return;
        [self.d setObject:NSDate.date forKey:@"lastupdatecheck"];
        if (fl_compare_versions(latest, [self version]) <= 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{ self.updateItem.title = [NSString stringWithFormat:@"Update available: %@…", latest]; });
        if (![latest isEqualToString:[self.d stringForKey:@"skippedUpdate"]])
            [self performSelectorOnMainThread:@selector(showUpdate:) withObject:@{@"latest": latest, @"url": url, @"zip": zip ?: @""} waitUntilDone:NO];
    }];
}
- (void)showAbout:(id)s {
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = [NSString stringWithFormat:@"FL2000 Display %@ (build %@)%@", [self version], [self build], [self isTestBuild] ? @" - TEST BUILD" : @""];
    a.informativeText = @"A user-space driver for Fresco Logic FL2000 USB 3.0 to HDMI adapters on Apple Silicon.\nGPL-2.0. Not affiliated with Fresco Logic.\n\n" "https://github.com/GatoHusmeador/fl2000-mac";
    [a addButtonWithTitle:@"OK"]; [a addButtonWithTitle:@"Open Project Page"];
    [NSApp activateIgnoringOtherApps:YES];
    if ([a runModal] == NSAlertSecondButtonReturn) [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:kProjectURL]];
}
- (void)toggleEnabled:(id)s {
    [self.d setBool:[self enabled] forKey:@"disabled"];   // flips
    dispatch_async(self.q, ^{ [self applySettings]; });
}
- (void)pickMode:(NSMenuItem *)it {
    [self.d setObject:it.representedObject forKey:@"mode"];
    dispatch_async(self.q, ^{ [self applySettings]; });
}
- (void)pickColor:(NSMenuItem *)it {
    [self.d setInteger:it.tag forKey:@"format"];
    dispatch_async(self.q, ^{ [self applySettings]; });
}
- (void)pickWeak:(NSMenuItem *)it {
    [self.d setInteger:it.tag forKey:@"weakGiveUp"];
    dispatch_async(self.q, ^{ [self applySettings]; });
}
- (void)pickRate:(NSMenuItem *)it {
    [self.d setInteger:it.tag forKey:@"weakHz"];
    dispatch_async(self.q, ^{ [self applySettings]; });
}
- (void)toggleDeep:(id)s {
    [self.d setBool:![self.d boolForKey:@"deepbuf"] forKey:@"deepbuf"];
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
    else fl_drop_display();                                 // kept over a resolution change, not restarted yet
    self.state = [self enabled] ? StWaiting : StDisabled;
    self.holdoff = 0;
    [self refreshUI];
}

- (void)willSleep:(NSNotification *)n {
    // Async, not sync: the main thread must never wait on the engine queue. The engine can be inside fl_start,
    // which waits on the main thread, so a sync wait here deadlocks both.
    dispatch_async(self.q, ^{
        printf("%s sleep: stopping the stream\n", NSDate.date.description.UTF8String);
        self.sleeping = YES;
        if (self.state == StRunning) fl_stop(); else fl_drop_display();
        self.state = StSleeping; [self refreshUI];
    });
}
// After a long sleep macOS can report the wake a minute after the user has unlocked, so either one ends the pause.
// Only the first counts: a late wake report must not disturb a stream that is already up. (All on self.q.)
- (void)endSleep:(const char *)why delay:(int)ticks {
    if (!self.sleeping) return;
    printf("%s %s: looking for the adapter\n", NSDate.date.description.UTF8String, why);
    self.sleeping = NO;
    self.state = [self enabled] ? StWaiting : StDisabled;
    self.holdoff = ticks;
    [self refreshUI];
}
- (void)didWake:(NSNotification *)n {
    dispatch_async(self.q, ^{ [self endSleep:"wake" delay:12]; });        // 3 s for USB to come back
}

// With every display asleep macOS cannot create the virtual display, so a start would fail and be retried all night. Wait for a display to wake instead.
- (void)screensDidSleep:(NSNotification *)n {
    dispatch_async(self.q, ^{ if (!self.screensAsleep) printf("%s displays asleep: not starting until one wakes\n", NSDate.date.description.UTF8String); self.screensAsleep = YES;
        if (self.state != StRunning) fl_drop_display();      // no restart until a display wakes
    });
}
- (void)screensDidWake:(NSNotification *)n {
    dispatch_async(self.q, ^{
        if (!self.screensAsleep) return;
        printf("%s displays awake\n", NSDate.date.description.UTF8String);
        self.screensAsleep = NO;
        if (self.state == StError) { self.state = StWaiting; self.message = @""; }
        if (self.holdoff > 4) self.holdoff = 4;                  // a display is back: try soon, not in half a minute
        [self refreshUI];
    });
}

- (void)screenUnlocked:(NSNotification *)n {
    dispatch_async(self.q, ^{
        printf("%s unlock\n", NSDate.date.description.UTF8String);
        if (self.sleeping) { [self endSleep:"unlocked before macOS reported the wake" delay:4]; return; }
        if (self.state != StRunning) return;
        // A stream that started at the lock screen gets no frames until login, but a healthy one must not be disturbed:
        // restarting it takes the extra display away for about 15 s. Look again in 2 s.
        unsigned long sent, cap, errs; int stalls;
        fl_stats(&sent, &cap, &errs, &stalls);
        self.unlockCaptured = cap; self.unlockCheck = self.ticks + 8;
    });
}

- (void)tick {
    self.ticks++;
    if (self.state == StRunning) {
        int r = fl_tick();
        if (self.unlockCheck && self.ticks >= self.unlockCheck) {
            self.unlockCheck = 0;
            unsigned long sent, cap, errs; int stalls;
            fl_stats(&sent, &cap, &errs, &stalls);
            if (!r && cap == self.unlockCaptured && cap < 30) {         // no frame since the unlock, and hardly any before it
                printf("no frames since the unlock: restarting the stream\n");
                fl_stop();
                self.state = StWaiting; self.holdoff = 1;
                [self refreshUI];
                return;
            }
        }
        NSString *w = fl_weak_link() ? [NSString stringWithUTF8String:fl_weak_link()] : nil;
        if (w != self.weakLink && ![w isEqualToString:self.weakLink]) { self.weakLink = w; [self refreshUI]; }
        // No fl_present() poll here: enumerating USB while streaming disturbs the adapter. Unplugging is
        // detected from the transfer errors (fl_tick returns -1).
        if (r) {
            self.noMonitor = r == -4;
            if (r == -3) [self.d setObject:[NSString stringWithUTF8String:fl_requested_mode()] forKey:@"mode"];
            printf("stream ended (%d); stopping\n", r);
            // another resolution: the virtual display stays for the restart, so it keeps its place and windows
            if (r == -3 && [self enabled] && !self.screensAsleep) fl_stop_keep_display(); else fl_stop();
            self.state = [self enabled] ? StWaiting : StDisabled;
            self.holdoff = r == -1 ? 8 : 4;
            [self refreshUI];
        }
        return;
    }
    self.unlockCheck = 0;
    if (self.holdoff > 0) { self.holdoff--; return; }
    if (self.sleeping || self.screensAsleep || ![self enabled]) return;
    if (self.state == StDisabled || self.state == StSleeping) self.state = StWaiting;
    if (self.ticks % 8 != 0 && !self.driveWaiting) return;  // look for the adapter every 2 s
    // With no monitor, only ask the adapter whether one has appeared; try a full start now and then in case it cannot tell.
    if (self.noMonitor && self.ticks % 120 != 0 && fl_present() && !fl_monitor_present()) return;
    if (!fl_present()) {
        fl_drop_display();                                  // unplugged between a resolution change and the restart
        self.noMonitor = NO;
        self.driveWaiting = NO;
        self.quickRetries = 0;                             // unplugged: the next plug-in starts from nothing
        if (self.state == StError) { self.state = StWaiting; [self refreshUI]; }
        return;
    }
    // Never touch the adapter until Screen Recording is allowed: a failed start blanks the monitor.
    if (!CGPreflightScreenCaptureAccess()) {
        if (!self.askedForAccess) { self.askedForAccess = YES; CGRequestScreenCaptureAccess(); }
        if (self.state != StError) printf("waiting for Screen Recording permission\n");
        fl_drop_display();
        self.state = StError;
        self.message = @"allow Screen Recording for FL2000 Display (System Settings > Privacy & Security)";
        [self refreshUI];
        return;
    }
    self.driveWaiting = !fl_drive_clear();                  // the installer drive first (#90)
    if (self.driveWaiting) return;
    self.weakLink = nil;
    self.state = StStarting; [self refreshUI];
    char err[256] = "";
    NSInteger c = [self color];
    fl_set_buffering([self.d objectForKey:@"deepbuf"] ? (int)[self.d boolForKey:@"deepbuf"] : 2);   // default: adaptive
    fl_set_chunks((int)[self.d integerForKey:@"chunks"]);
    fl_set_libusb_rt([self.d objectForKey:@"libusbrt"] ? [self.d boolForKey:@"libusbrt"] : YES);   // libusb's own thread runs real-time unless `libusbrt` is false
    fl_set_audio([self audioOn]);                    // hidden, experimental: HDMI mode + audio setup
    fl_set_depth((int)[self.d integerForKey:@"depth"]);           // hidden: fixed frames in flight (2-6), 0 = adaptive
    fl_set_ignore_edid([self.d boolForKey:@"ignoreEDID"]);        // hidden: defaults write <bundle id> ignoreEDID -bool YES
    fl_set_weak((int)[self.d integerForKey:@"weakGiveUp"], [self.d integerForKey:@"weakHz"] >= 40, [self.d integerForKey:@"weakHz"] >= 50);
    int rc = fl_start([[self mode] UTF8String], (enum fl_format)c, err, sizeof err);
    BOOL was = self.noMonitor;
    self.noMonitor = rc == FL_NO_MONITOR;
    if (rc == FL_NO_MONITOR) {
        if (!was) printf("%s\n", err);
        self.state = StWaiting; self.message = @""; self.holdoff = 8;
    } else if (rc == FL_DEAD_START) {
        self.state = StWaiting; self.message = @""; self.holdoff = 8;
    } else if (rc && fl_usb_failed() && self.quickRetries < 2) {
        // The adapter can reset itself just after being plugged in: the next try normally works (#90).
        self.quickRetries++;
        printf("start failed: %s; trying again in 2 s\n", err);
        self.state = StWaiting; self.message = @""; self.holdoff = 8;
    } else if (rc) {
        printf("start failed: %s\n", err);
        self.state = StError; self.message = [NSString stringWithUTF8String:err];
        self.holdoff = 120;                                 // retry in 30 s (a retry blanks the monitor)
    } else {
        self.state = StRunning; self.message = @""; self.quickRetries = 0;
        self.usb2 = fl_usb2() != 0;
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
        // `kill`, logout scripts and Ctrl-C end the app the same way Quit does, so the stream is shut down cleanly.
        static dispatch_source_t quitSignals[3];
        const int sigs[3] = { SIGTERM, SIGINT, SIGHUP };
        for (int i = 0; i < 3; i++) {
            signal(sigs[i], SIG_IGN);
            quitSignals[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sigs[i], 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(quitSignals[i], ^{ [NSApp performSelector:@selector(terminate:) withObject:nil afterDelay:0]; });
            dispatch_resume(quitSignals[i]);
        }
        [app run];
    }
    return 0;
}
