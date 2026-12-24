// The Mac's side of nl_native.h.
#include "blob.h"
#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <ServiceManagement/ServiceManagement.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

static NSString *str(const uint8_t *bytes, size_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

static uint64_t blob_of(int64_t code, NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    return blob(code, d.bytes, d.length);
}

static void happened_text(int64_t kind, NSString *s) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    happened(kind, d.bytes, d.length);
}

// ----- values kept -----

uint64_t nl_pref_get(const uint8_t *key, size_t key_len) {
    @autoreleasepool {
        NSString *v = [NSUserDefaults.standardUserDefaults stringForKey:str(key, key_len)];
        return v ? blob_of(0, v) : 0;
    }
}

uint32_t nl_pref_set(const uint8_t *key, size_t key_len, const uint8_t *value, size_t value_len) {
    @autoreleasepool {
        [NSUserDefaults.standardUserDefaults setObject:str(value, value_len) forKey:str(key, key_len)];
        return 1;
    }
}

void nl_pref_remove(const uint8_t *key, size_t key_len) {
    @autoreleasepool { [NSUserDefaults.standardUserDefaults removeObjectForKey:str(key, key_len)]; }
}

// ----- the web -----

uint64_t nl_fetch(const uint8_t *url, size_t url_len, uint32_t put, const uint8_t *headers, size_t headers_len,
                  const uint8_t *body, size_t body_len, uint64_t timeout_s) {
    Fetch *f = calloc(1, sizeof(Fetch));
    @autoreleasepool {
        NSURL *u = [NSURL URLWithString:str(url, url_len)];
        if (!u) {
            fetch_done(f, blob_of(0, @"not an address"));
            return (uint64_t)(uintptr_t)f;
        }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
        req.HTTPMethod = put ? @"PUT" : @"GET";
        req.timeoutInterval = (NSTimeInterval)timeout_s;
        for (NSString *line in [str(headers, headers_len) componentsSeparatedByString:@"\n"]) {
            NSRange at = [line rangeOfString:@": "];
            if (at.location == NSNotFound) continue;
            [req setValue:[line substringFromIndex:NSMaxRange(at)]
                forHTTPHeaderField:[line substringToIndex:at.location]];
        }
        if (body_len > 0) req.HTTPBody = [NSData dataWithBytes:body length:body_len];
        [[NSURLSession.sharedSession dataTaskWithRequest:req
                                       completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
            if (err || ![res isKindOfClass:NSHTTPURLResponse.class]) {
                fetch_done(f, blob_of(0, err.localizedDescription ?: @"no answer"));
            } else {
                fetch_done(f, blob(((NSHTTPURLResponse *)res).statusCode, data.bytes, data.length));
            }
        }] resume];
    }
    return (uint64_t)(uintptr_t)f;
}

// ----- the panel's window -----

static NSWindow *panel(void) {
    for (NSWindow *w in NSApp.windows) {
        if ([w isKindOfClass:NSPanel.class] && [w.title isEqualToString:@"Nanolight"]) return w;
    }
    return nil;
}

static NSInteger window_level(NSView *view, SEL cmd) { return view.window.level; }

void nl_prepare(void) {
    @autoreleasepool {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        // An input method's candidates (Pinyin's row of characters) are at level
        // 20, behind the panel, unless its view says how high it is.
        class_addMethod(NSClassFromString(@"UiMetalView"), @selector(windowLevel), (IMP)window_level, "q@:");
    }
}

void nl_screen(float *into, size_t n) {
    @autoreleasepool {
        NSRect f = NSScreen.mainScreen.frame;
        float v[4] = { (float)f.origin.x, (float)f.origin.y, (float)f.size.width, (float)f.size.height };
        memcpy(into, v, sizeof(float) * (n < 4 ? n : 4));
    }
}

uint32_t nl_idle_s(void) {
    return (uint32_t)CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGAnyInputEventType);
}

uint32_t nl_dark(void) {
    @autoreleasepool {
        NSAppearanceName name = [NSApp.effectiveAppearance
            bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
        return [name isEqualToString:NSAppearanceNameDarkAqua];
    }
}

void nl_showing(void) { panel().alphaValue = 0; }

uint32_t nl_scale(void) { return 1000; }
void nl_opening(const uint8_t *font, size_t font_len) {}
uint64_t nl_cjk_font(void) { return 0; }

static const NSTimeInterval fade_s = 0.12;

void nl_shown(void) {
    @autoreleasepool {
        NSWindow *w = panel();
        [NSAnimationContext beginGrouping];
        NSAnimationContext.currentContext.duration = fade_s;
        w.animator.alphaValue = 1;
        [NSAnimationContext endGrouping];
        // Whole once the fade is over, whatever became of it: AppKit's
        // animation may not finish, and a launcher left see-through would be
        // worse than one that didn't fade.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((fade_s + 0.08) * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ if (w.visible) w.alphaValue = 1; });
    }
}

// ----- a search's page -----

// A link that asks for a new window opens in the page.
@interface NLPageUI : NSObject <WKUIDelegate>
@end
@implementation NLPageUI
- (WKWebView *)webView:(WKWebView *)web
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)action
                    windowFeatures:(WKWindowFeatures *)features {
    [web loadRequest:action.request];
    return nil;
}
@end

static WKWebView *page;
static NLPageUI *page_ui;

// "Version/26.1 Safari/605.1.15", with the installed Safari's version: sites
// serve the page they have for it.
static NSString *safari_name(void) {
    for (NSString *path in @[ @"/System/Cryptexes/App/System/Applications/Safari.app", @"/Applications/Safari.app" ]) {
        NSString *v = [[NSBundle bundleWithPath:path] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (v.length > 0) return [NSString stringWithFormat:@"Version/%@ Safari/605.1.15", v];
    }
    return @"Version/26.0 Safari/605.1.15";
}

// Escape, ⌘↩ and ⌘[ while a page shows, before whoever has the keys.
static NSEvent *page_key(NSEvent *e) {
    if (!page || page.hidden) return e;
    BOOL cmd = (e.modifierFlags & NSEventModifierFlagCommand) != 0;
    if (e.keyCode == kVK_Escape) {
        happened(NL_ESCAPE, NULL, 0);
    } else if (cmd && (e.keyCode == kVK_Return || e.keyCode == kVK_ANSI_KeypadEnter)) {
        NSString *now = page.URL.absoluteString;
        happened_text(NL_OPEN_OUT, [now hasPrefix:@"http"] ? now : @"");
    } else if (cmd && e.keyCode == kVK_ANSI_LeftBracket) {
        [page goBack];
    } else {
        return e;
    }
    return nil;
}

static void make_page(NSView *host) {
    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    config.applicationNameForUserAgent = safari_name();
    page = [[WKWebView alloc] initWithFrame:NSZeroRect configuration:config];
    // Clear until the page draws: the panel's "Searching" shows through.
    [page setValue:@NO forKey:@"drawsBackground"];
    page.allowsBackForwardNavigationGestures = YES;
    page.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    page_ui = [[NLPageUI alloc] init];
    page.UIDelegate = page_ui;
    page.hidden = YES;
    [host addSubview:page];
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^(NSEvent *e) { return page_key(e); }];
}

static float page_top, page_bottom;

void nl_page_load(const uint8_t *url, size_t url_len, float top, float bottom) {
    @autoreleasepool {
        NSURL *u = [NSURL URLWithString:str(url, url_len)];
        NSView *host = panel().contentView;
        if (!u || !host) return;
        if (!page) make_page(host);
        page_top = top;
        page_bottom = bottom;
        [page loadRequest:[NSURLRequest requestWithURL:u]];
    }
}

void nl_page_show(void) {
    @autoreleasepool {
        if (!page) return;
        NSRect r = page.superview.bounds;
        CGFloat y = page.superview.flipped ? page_top : page_bottom;
        page.frame = NSMakeRect(0, y, r.size.width, r.size.height - page_top - page_bottom);
        page.hidden = NO;
    }
}

// Empties it too: no sound left playing, and no old page under the next one
// while it loads.
void nl_page_hide(void) {
    @autoreleasepool {
        if (!page || page.hidden) return;
        page.hidden = YES;
        [page stopLoading];
        [page loadHTMLString:@"" baseURL:nil];
    }
}

// ----- its key -----

static EventHotKeyRef hotkey;

static OSStatus hotkey_pressed(EventHandlerCallRef next, EventRef e, void *user) {
    EventHotKeyID id;
    if (GetEventParameter(e, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof id, NULL, &id) != noErr
        || id.signature != 'nsPL') return eventNotHandledErr;
    happened(NL_HOTKEY, NULL, 0);
    return noErr;
}

void nl_hotkey_off(void) {
    if (hotkey) UnregisterEventHotKey(hotkey);
    hotkey = NULL;
}

uint32_t nl_hotkey(uint32_t code, uint32_t mods) {
    static BOOL installed;
    if (!installed) {
        EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
        installed = InstallEventHandler(GetApplicationEventTarget(), hotkey_pressed, 1, &spec, NULL, NULL) == noErr;
    }
    nl_hotkey_off();
    EventHotKeyID id = { .signature = 'nsPL', .id = 1 };
    return installed && RegisterEventHotKey(code, mods, id, GetApplicationEventTarget(), 0, &hotkey) == noErr;
}

// Carbon grants a key another app holds: the system's table says instead.
uint32_t nl_hotkey_taken(uint32_t code, uint32_t mods) { return 0; }

// Has the keys while one is recorded: ui hands AppKit, and so its event
// monitors, only the keys a view beside its own has.
@interface NLKeys : NSView
@end
@implementation NLKeys
- (BOOL)acceptsFirstResponder { return YES; }
@end

uint32_t nl_record(uint32_t on) {
    static id monitor;
    static NLKeys *keys;
    static NSResponder *before;
    if (!on) {
        if (monitor) [NSEvent removeMonitor:monitor];
        monitor = nil;
        if (keys) [keys.window makeFirstResponder:before];
        [keys removeFromSuperview];
        keys = nil;
        before = nil;
        return 0;
    }
    NSWindow *w = panel();
    if (!w) return 0;
    if (!keys) {
        keys = [[NLKeys alloc] initWithFrame:NSZeroRect];
        before = w.firstResponder;
        [w.contentView addSubview:keys];
        [w makeFirstResponder:keys];
    }
    if (!monitor) monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        // What the key types without modifiers: "x" for ⌥X, not "≈".
        NSString *plain = [e charactersByApplyingModifiers:0];
        UTF32Char c = plain.length > 0 ? [plain characterAtIndex:0] : 0;
        if (plain.length > 1 && CFStringIsSurrogateHighCharacter((UniChar)c))
            c = CFStringGetLongCharacterForSurrogatePair((UniChar)c, [plain characterAtIndex:1]);
        happened_text(NL_RECORDED, [NSString stringWithFormat:@"%u %lu %u", e.keyCode, (unsigned long)e.modifierFlags, c]);
        return nil;
    }];
    return monitor != nil;
}

static id as(id value, Class cls) { return [value isKindOfClass:cls] ? value : nil; }

// macOS keeps its shortcuts in its defaults: id → { enabled, value: {
// parameters: [character, key code, modifiers] } }. A value can be any
// property list type, and whatever isn't shaped so is passed over.
uint64_t nl_system_keys(void) {
    @autoreleasepool {
        NSDictionary *domain = as([NSUserDefaults.standardUserDefaults
            persistentDomainForName:@"com.apple.symbolichotkeys"], NSDictionary.class);
        NSDictionary *table = as(domain[@"AppleSymbolicHotKeys"], NSDictionary.class);
        NSMutableString *out = [NSMutableString string];
        for (id key in table) {
            if (!as(key, NSString.class) && !as(key, NSNumber.class)) continue;
            NSDictionary *entry = as(table[key], NSDictionary.class);
            NSNumber *enabled = as(entry[@"enabled"], NSNumber.class);
            if (!enabled || [key integerValue] < 0) continue;
            // Turned off, it holds no key, and the entry may say no more.
            if (!enabled.boolValue) {
                [out appendFormat:@"%ld 0 0 0\n", (long)[key integerValue]];
                continue;
            }
            NSArray *params = as(as(entry[@"value"], NSDictionary.class)[@"parameters"], NSArray.class);
            if (params.count < 3) continue;
            NSNumber *code = as(params[1], NSNumber.class), *mods = as(params[2], NSNumber.class);
            if (!code || !mods || code.integerValue < 0 || code.integerValue > 127) continue;
            [out appendFormat:@"%ld 1 %ld %lu\n", (long)[key integerValue], (long)code.integerValue,
                              (unsigned long)mods.unsignedIntegerValue];
        }
        return blob_of(0, out);
    }
}

void nl_system_key_off(uint32_t id) {
    // Private, so looked up rather than linked.
    int32_t (*set)(uint32_t, bool) = CFBundleGetFunctionPointerForName(
        CFBundleGetBundleWithIdentifier(CFSTR("com.apple.CoreGraphics")), CFSTR("CGSSetSymbolicHotKeyEnabled"));
    if (set) set(id, false);
}

// ----- the menu bar icon -----

@interface NLMenu : NSObject
@end
@implementation NLMenu
- (void)chosen:(NSMenuItem *)item { happened_text(NL_MENU, item.representedObject); }
@end

void nl_tray(uint32_t shown, const uint8_t *symbol, size_t symbol_len, const uint8_t *menu, size_t menu_len) {
    static NSStatusItem *tray;
    static NLMenu *target;
    @autoreleasepool {
        if (!tray) {
            if (!shown) return;
            tray = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
            tray.button.toolTip = @"Nanolight";
            target = [[NLMenu alloc] init];
        }
        tray.visible = shown != 0;
        NSImage *image = [NSImage imageWithSystemSymbolName:str(symbol, symbol_len) accessibilityDescription:@"Nanolight"];
        image.template = YES;
        tray.button.image = image;
        NSMenu *m = [[NSMenu alloc] initWithTitle:@"Nanolight"];
        m.autoenablesItems = NO;
        for (NSString *line in [str(menu, menu_len) componentsSeparatedByString:@"\n"]) {
            if ([line isEqualToString:@"-"]) {
                [m addItem:NSMenuItem.separatorItem];
                continue;
            }
            NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
            if (parts.count < 4) continue;
            NSMenuItem *item = [m addItemWithTitle:parts[3] action:@selector(chosen:) keyEquivalent:parts[2]];
            item.target = target;
            item.representedObject = parts[0];
            item.enabled = ![parts[1] containsString:@"d"];
            item.state = [parts[1] containsString:@"c"] ? NSControlStateValueOn : NSControlStateValueOff;
        }
        tray.menu = m;
    }
}

// ----- this and other programs -----

// Every other running copy is asked to quit: the newest launch is the newest
// code (an update, a reinstall).
uint32_t nl_claim(void) {
    @autoreleasepool {
        NSString *ours = NSBundle.mainBundle.bundleIdentifier;
        if (!ours) return 0;
        uint32_t asked = 0;
        for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:ours]) {
            if (app.processIdentifier == getpid()) continue;
            [app terminate];
            asked = 1;
        }
        return asked;
    }
}

// The Mac's key works everywhere: a second copy has nothing to ask.
uint32_t nl_send_toggle(void) { return 0; }

uint32_t nl_is_self(const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        NSString *ours = NSBundle.mainBundle.bundleIdentifier;
        return ours && [[NSBundle bundleWithPath:str(path, path_len)].bundleIdentifier isEqualToString:ours];
    }
}

// The app must run from its bundle.
uint32_t nl_login(uint32_t set) {
    @autoreleasepool {
        SMAppService *s = SMAppService.mainAppService;
        if (set == 1) [s registerAndReturnError:nil];
        if (set == 0) [s unregisterAndReturnError:nil];
        return s.status == SMAppServiceStatusEnabled;
    }
}

void nl_open_url(const uint8_t *url, size_t url_len) {
    @autoreleasepool {
        NSURL *u = [NSURL URLWithString:str(url, url_len)];
        if (u) [NSWorkspace.sharedWorkspace openURL:u];
    }
}

// Without waiting for an app: LaunchServices answers when it has started,
// which can take seconds.
void nl_open_path(const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        NSURL *u = [NSURL fileURLWithPath:str(path, path_len)];
        if (![u.pathExtension isEqualToString:@"app"]) {
            [NSWorkspace.sharedWorkspace openURL:u];
            return;
        }
        [NSWorkspace.sharedWorkspace openApplicationAtURL:u
                                            configuration:NSWorkspaceOpenConfiguration.configuration
                                        completionHandler:nil];
    }
}

static BOOL has_cjk(NSString *s) {
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if ((c >= 0x3400 && c <= 0x9fff) || (c >= 0xf900 && c <= 0xfaff)) return YES;
    }
    return NO;
}

uint64_t nl_app_names(const uint8_t *paths, size_t paths_len) {
    @autoreleasepool {
        NSMutableString *out = [NSMutableString string];
        for (NSString *path in [str(paths, paths_len) componentsSeparatedByString:@"\n"]) {
            NSString *name = [NSFileManager.defaultManager displayNameAtPath:path];
            // The Finder can include the extension in it.
            if ([name.pathExtension.lowercaseString isEqualToString:@"app"]) name = name.stringByDeletingPathExtension;
            NSString *reading = @"";
            if (has_cjk(name)) {
                NSString *latin = [[name stringByApplyingTransform:NSStringTransformMandarinToLatin reverse:NO]
                    stringByApplyingTransform:@"Latin-ASCII" reverse:NO];
                reading = [[[latin stringByReplacingOccurrencesOfString:@" " withString:@""]
                    stringByReplacingOccurrencesOfString:@"'" withString:@""] lowercaseString];
            }
            [out appendFormat:@"%@\t%@\n", [name stringByReplacingOccurrencesOfString:@"\t" withString:@" "], reading ?: @""];
        }
        return blob_of(0, out);
    }
}

uint64_t nl_picture(const uint8_t *path, size_t path_len, uint32_t px) { return 0; }

uint64_t nl_running(void) {
    @autoreleasepool {
        NSMutableString *out = [NSMutableString string];
        for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
            if (app.bundleIdentifier) [out appendFormat:@"%@\n", app.bundleIdentifier];
        }
        return blob_of(0, out);
    }
}

void nl_quit_app(const uint8_t *bundle, size_t bundle_len) {
    @autoreleasepool {
        for (NSRunningApplication *app in
             [NSRunningApplication runningApplicationsWithBundleIdentifier:str(bundle, bundle_len)]) [app terminate];
    }
}

// ----- the clipboard -----

// The change count as last seen or last written here, so what Nanolight writes
// itself is not recorded.
static NSInteger clip_seen;
static NSTimer *clip_timer;

uint32_t nl_clip_watch(uint32_t on) {
    [clip_timer invalidate];
    clip_timer = nil;
    if (!on) return 0;
    clip_seen = NSPasteboard.generalPasteboard.changeCount;
    clip_timer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        NSInteger now = NSPasteboard.generalPasteboard.changeCount;
        if (now == clip_seen) return;
        clip_seen = now;
        happened(NL_COPIED, NULL, 0);
    }];
    clip_timer.tolerance = 0.1;
    [NSRunLoop.mainRunLoop addTimer:clip_timer forMode:NSRunLoopCommonModes];
    return 1;
}

uint64_t nl_clip_source(void) {
    @autoreleasepool {
        NSString *from = NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier ?: @"";
        // Put by password managers and the system on what must not be kept
        // (nspasteboard.org).
        NSArray *private_types = @[
            @"org.nspasteboard.ConcealedType", @"org.nspasteboard.TransientType", @"org.nspasteboard.AutoGeneratedType",
        ];
        BOOL concealed = [NSPasteboard.generalPasteboard.types firstObjectCommonWithArray:private_types] != nil;
        return blob_of(concealed, from);
    }
}

uint64_t nl_clip_read(uint64_t max_text, uint64_t max_files, uint64_t max_image) {
    @autoreleasepool {
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[ NSURL.class ]
                                                   options:@{ NSPasteboardURLReadingFileURLsOnlyKey : @YES }];
        if (urls.count > 0) {
            NSData *paths = [[[urls valueForKey:@"path"] componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
            if (paths.length > max_files) return blob(NL_TOO_LARGE, NULL, 0);
            return blob(NL_FILES, paths.bytes, paths.length);
        }
        NSString *text = [pb stringForType:NSPasteboardTypeString];
        if (text) {
            if ([text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > max_text) return blob(NL_TOO_LARGE, NULL, 0);
            return blob_of(NL_TEXT, text);
        }
        NSData *png = [pb dataForType:NSPasteboardTypePNG];
        if (!png) {
            NSData *tiff = [pb dataForType:NSPasteboardTypeTIFF];
            if (tiff) png = [[NSBitmapImageRep imageRepWithData:tiff] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        }
        if (!png) return blob(NL_NOTHING, NULL, 0);
        if (png.length > max_image) return blob(NL_TOO_LARGE, NULL, 0);
        return blob(NL_IMAGE, png.bytes, png.length);
    }
}

uint32_t nl_clip_write(uint32_t kind, const uint8_t *bytes, size_t len) {
    @autoreleasepool {
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        BOOL ok = NO;
        if (kind == NL_TEXT) {
            ok = [pb setString:str(bytes, len) forType:NSPasteboardTypeString];
        } else if (kind == NL_IMAGE) {
            ok = [pb setData:[NSData dataWithBytes:bytes length:len] forType:NSPasteboardTypePNG];
        } else if (kind == NL_FILES) {
            NSMutableArray *urls = [NSMutableArray array];
            for (NSString *path in [str(bytes, len) componentsSeparatedByString:@"\n"]) {
                if (path.length > 0) [urls addObject:[NSURL fileURLWithPath:path]];
            }
            ok = [pb writeObjects:urls];
        }
        clip_seen = pb.changeCount;
        return ok;
    }
}

static NSRunningApplication *front;

void nl_note_front(void) {
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (app && app.processIdentifier != getpid()) front = app;
}

// The first time it is not granted, the system's own prompt, which opens the
// Accessibility list.
uint32_t nl_keys_allowed(void) {
    static BOOL prompted;
    if (AXIsProcessTrusted()) return 1;
    if (!prompted) {
        prompted = YES;
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{ (__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES });
    }
    return 0;
}

void nl_paste(void) {
    @autoreleasepool {
        [front activateWithOptions:NSApplicationActivateAllWindows];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (!AXIsProcessTrusted()) return;
            for (int down = 1; down >= 0; down--) {
                CGEventRef e = CGEventCreateKeyboardEvent(NULL, kVK_ANSI_V, down != 0);
                if (!e) return;
                CGEventSetFlags(e, kCGEventFlagMaskCommand);
                CGEventPost(kCGHIDEventTap, e);
                CFRelease(e);
            }
        });
    }
}
