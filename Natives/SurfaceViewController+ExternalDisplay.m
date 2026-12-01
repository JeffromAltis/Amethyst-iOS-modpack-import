#import "LauncherPreferences.h"
#import "SceneExternalDelegate.h"
#import "SurfaceViewController.h"
#import "utils.h"
#import <objc/message.h>

// Tag of the "shown on the external display" note placed over the iPad's touch area
static const NSInteger AMExternalNoteTag = 0xA1E7;

// The external display's scene, only when it is a separate screen from both the iPad's own display
// and the screen the app window is on. With Stage Manager the app window itself can be on the monitor;
// iPadOS then hands the external-display scene the iPad's built-in screen, which must not be used.
static UIWindowScene *AMExternalScene(void) {
    UIScreen *appScreen = UIWindow.mainWindow.windowScene.screen;
    // Stage Manager window on a monitor: iPadOS may also hand us a second screen object for the same monitor
    // (the panel at 1x), whose window is never shown. The separate external window only works while the
    // app window itself is on the iPad.
    if (appScreen != nil && appScreen != UIScreen.mainScreen) return nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.session.role == UIWindowSceneSessionRoleApplication) continue;
        UIScreen *screen = ((UIWindowScene *)scene).screen;
        if (screen == nil || screen == UIScreen.mainScreen || screen == appScreen) continue;
        return (UIWindowScene *)scene;
    }
    return nil;
}

UIScreen *AMExternalScreen(void) {
    return AMExternalScene().screen;
}

static NSString *AMModeKey(UIScreenMode *mode) {
    return [NSString stringWithFormat:@"%dx%d", (int)mode.size.width, (int)mode.size.height];
}

NSString *AMExternalDisplayModeTitle(NSString *key) {
    if (key.length == 0 || [key isEqualToString:@"auto"]) {
        return localize(@"preference.title.external_mode-auto", nil);
    }
    return [key stringByReplacingOccurrencesOfString:@"x" withString:@" × "];
}

NSArray<NSArray<NSString *> *> *AMExternalDisplayModeChoices(void) {
    NSMutableArray<NSString *> *keys = [NSMutableArray arrayWithObject:@"auto"];
    NSMutableArray<NSString *> *titles = [NSMutableArray arrayWithObject:AMExternalDisplayModeTitle(@"auto")];
    UIScreen *screen = AMExternalScreen();
    // Largest first; iOS can list the same size more than once (different pixel aspect ratios)
    NSArray<UIScreenMode *> *modes = [screen.availableModes sortedArrayUsingComparator:^NSComparisonResult(UIScreenMode *a, UIScreenMode *b) {
        CGFloat areaA = a.size.width * a.size.height, areaB = b.size.width * b.size.height;
        return areaA > areaB ? NSOrderedAscending : (areaA < areaB ? NSOrderedDescending : NSOrderedSame);
    }];
    for (UIScreenMode *mode in modes) {
        NSString *key = AMModeKey(mode);
        if ([keys containsObject:key]) continue;
        [keys addObject:key];
        NSString *title = AMExternalDisplayModeTitle(key);
        if ([mode isEqual:screen.preferredMode]) {
            title = [NSString stringWithFormat:@"%@ (%@)", title, localize(@"preference.title.external_mode-native", nil)];
        }
        [titles addObject:title];
    }
    return @[keys, titles];
}

// Reads a private property after checking that it exists and has the expected type; nil otherwise
static id AMPrivateObject(id object, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:sel]) return nil;
    const char *type = [object methodSignatureForSelector:sel].methodReturnType;
    if (type == NULL || (type[0] != '@' && type[0] != '#')) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, sel);
}

// -1 when the object has no such number
static double AMPrivateDouble(id object, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:sel]) return -1;
    const char *type = [object methodSignatureForSelector:sel].methodReturnType;
    if (type == NULL) return -1;
    if (type[0] == 'f') return ((float (*)(id, SEL))objc_msgSend)(object, sel);
    if (type[0] == 'q' || type[0] == 'Q') return (double)((long long (*)(id, SEL))objc_msgSend)(object, sel);
    if (type[0] != 'd') return -1;
    return ((double (*)(id, SEL))objc_msgSend)(object, sel);
}

#pragma mark - Refresh rate

// UIScreenMode has no refresh rate and iPadOS ignores one in a scene request, but the display object of the
// external screen (private CADisplay) lists every mode and accepts them. Verified on an iPad Air M3, iPadOS
// 18.6.2: 2560x1440 at 120 Hz on a 144 Hz monitor. Every call is guarded; without the API only Automatic is left.
static id AMExternalCADisplay(void) {
    UIScreen *screen = AMExternalScreen();
    if (screen == nil) return nil;
    // "TVOut" is the wired external display (AirPlay ones are "Wireless")
    for (id display in (NSArray *)AMPrivateObject(NSClassFromString(@"CADisplay"), @"displays")) {
        if ([[display description] containsString:@"TVOut"] &&
            [display respondsToSelector:NSSelectorFromString(@"setCurrentMode:")]) return display;
    }
    return nil;
}

// The same size and pixel format at another rate. The description holds size and format, not the rate.
static NSArray *AMExternalRateModes(id display) {
    id current = AMPrivateObject(display, @"currentMode");
    NSMutableArray *result = [NSMutableArray array];
    if (current == nil) return result;
    for (id mode in (NSArray *)AMPrivateObject(display, @"availableModes")) {
        if ([[mode description] isEqualToString:[current description]]) [result addObject:mode];
    }
    return result;
}

// The mode that was active before the app changed it, to go back to
static id AMOriginalRateMode;

static void AMSetRateMode(id display, id mode) {
    ((void (*)(id, SEL, id))objc_msgSend)(display, NSSelectorFromString(@"setCurrentMode:"), mode);
}

// Refresh rate of the screen the game is on; UIScreen keeps saying 60 after the mode is changed
NSInteger AMScreenRefreshRate(UIScreen *screen) {
    NSInteger rate = screen.maximumFramesPerSecond > 0 ? screen.maximumFramesPerSecond : 60;
    if (AMOriginalRateMode != nil && screen != UIScreen.mainScreen && screen == AMExternalScreen()) {
        double actual = AMPrivateDouble(AMPrivateObject(AMExternalCADisplay(), @"currentMode"), @"refreshRate");
        if (actual >= 24) rate = (NSInteger)lround(actual);
    }
    return rate;
}

NSString *AMExternalRefreshTitle(NSString *key) {
    if (key.length == 0 || [key isEqualToString:@"auto"]) return localize(@"preference.title.external_mode-auto", nil);
    return [key stringByAppendingString:@" Hz"];
}

NSArray<NSArray<NSString *> *> *AMExternalRefreshChoices(void) {
    NSMutableArray<NSString *> *keys = [NSMutableArray arrayWithObject:@"auto"];
    @try {
        NSMutableSet<NSNumber *> *rates = [NSMutableSet set];
        for (id mode in AMExternalRateModes(AMExternalCADisplay())) {
            double rate = AMPrivateDouble(mode, @"refreshRate");
            if (rate >= 24) [rates addObject:@(lround(rate))];
        }
        for (NSNumber *rate in [[rates.allObjects sortedArrayUsingSelector:@selector(compare:)] reverseObjectEnumerator]) {
            [keys addObject:rate.stringValue];
        }
    } @catch (NSException *e) {
        NSLog(@"[Display] Could not list refresh rates: %@", e.reason);
    }
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    for (NSString *key in keys) [titles addObject:AMExternalRefreshTitle(key)];
    return @[keys, titles];
}

// Goes back to the mode iPadOS had chosen
void AMRestoreExternalRefreshRate(void) {
    if (AMOriginalRateMode == nil) return;
    @try {
        id display = AMExternalCADisplay();
        if (display != nil) {
            AMSetRateMode(display, AMOriginalRateMode);
            NSLog(@"[Display] External refresh rate back to %.0f Hz", AMPrivateDouble(AMOriginalRateMode, @"refreshRate"));
        }
    } @catch (NSException *e) {
        NSLog(@"[Display] Could not restore the refresh rate: %@", e.reason);
    }
    AMOriginalRateMode = nil;
}

// YES when the mode changed
static BOOL AMApplyExternalRefreshRate(void) {
    NSString *wanted = getPrefObject(@"video.external_refresh");
    if (wanted.length == 0 || [wanted isEqualToString:@"auto"]) {
        BOOL changed = AMOriginalRateMode != nil;
        AMRestoreExternalRefreshRate();
        return changed;
    }
    @try {
        id display = AMExternalCADisplay();
        id current = AMPrivateObject(display, @"currentMode");
        if (current == nil || lround(AMPrivateDouble(current, @"refreshRate")) == wanted.integerValue) return NO;
        for (id mode in AMExternalRateModes(display)) {
            if (lround(AMPrivateDouble(mode, @"refreshRate")) != wanted.integerValue) continue;
            if (AMOriginalRateMode == nil) AMOriginalRateMode = current;
            AMSetRateMode(display, mode);
            NSLog(@"[Display] External refresh rate requested %@ Hz, display now %.2f Hz (%@)", wanted,
                  AMPrivateDouble(AMPrivateObject(display, @"currentMode"), @"refreshRate"), mode);
            return YES;
        }
        NSLog(@"[Display] %@ Hz is not offered for %@", wanted, current);
    } @catch (NSException *e) {
        NSLog(@"[Display] Could not set the refresh rate: %@", e.reason);
    }
    return NO;
}

// Hides the iPad's own pointer while the game is on the external display, for when iPadOS does not lock it
@interface AMHiddenPointer : NSObject<UIPointerInteractionDelegate>
@end
@implementation AMHiddenPointer
- (UIPointerStyle *)pointerInteraction:(UIPointerInteraction *)interaction styleForRegion:(UIPointerRegion *)region {
    return [UIPointerStyle hiddenPointerStyle];
}
@end

static void AMSetPointerHidden(UIView *view, BOOL hidden) {
    static AMHiddenPointer *delegate;
    static UIPointerInteraction *interaction;
    if (delegate == nil) {
        delegate = [AMHiddenPointer new];
        interaction = [[UIPointerInteraction alloc] initWithDelegate:delegate];
    }
    if (hidden && interaction.view != view) [view addInteraction:interaction];
    else if (!hidden && interaction.view != nil) [interaction.view removeInteraction:interaction];
}

@implementation SurfaceViewController(ExternalDisplay)

- (void)applyExternalDisplaySettings {
    UIScreen *screen = AMExternalScreen();
    if (screen == nil) return;

    // Overscan: how iOS fits the picture on TVs that crop the edges
    NSString *overscan = getPrefObject(@"video.external_overscan_mode");
    if ([overscan isEqualToString:@"inset"]) {
        screen.overscanCompensation = UIScreenOverscanCompensationInsetBounds;
    } else if ([overscan isEqualToString:@"scale"]) {
        screen.overscanCompensation = UIScreenOverscanCompensationScale;
    } else {
        // Scale shrinks the picture (black bars) even on monitors that show all of it
        screen.overscanCompensation = UIScreenOverscanCompensationNone;
    }

    // Output resolution. iOS chooses the refresh rate itself; apps can only pick the size.
    NSString *wanted = getPrefObject(@"video.external_mode");
    UIScreenMode *target = screen.preferredMode;
    if (wanted.length > 0 && ![wanted isEqualToString:@"auto"]) {
        for (UIScreenMode *mode in screen.availableModes) {
            if ([AMModeKey(mode) isEqualToString:wanted]) {
                target = mode;
                break;
            }
        }
    }
    if (target != nil && ![screen.currentMode isEqual:target]) {
        screen.currentMode = target;
        // iOS may refuse the mode; log what the screen actually uses
        NSLog(@"[Display] External mode requested %@, now %@ at %d Hz", AMModeKey(target),
              screen.currentMode ? AMModeKey(screen.currentMode) : @"?", (int)screen.maximumFramesPerSecond);
    }
    [self scheduleExternalRefreshRate];
}

// None can get lost while iPadOS is still setting the display up (it then keeps scaling the picture).
// Going through Scale makes UIKit send it again.
- (void)reassertExternalOverscan {
    UIScreen *screen = AMExternalScreen();
    if (screen == nil || screen.overscanCompensation != UIScreenOverscanCompensationNone) return;
    NSString *config = [AMPrivateObject(screen, @"displayConfiguration") description];
    if (![config containsString:@"scaleContent"] && ![config containsString:@"insetBounds"]) return;
    NSLog(@"[Display] iPadOS still compensates overscan, asking for none again");
    screen.overscanCompensation = UIScreenOverscanCompensationScale;
    screen.overscanCompensation = UIScreenOverscanCompensationNone;
}

// The size and overscan requests above are handled by iPadOS a moment later and could set its own mode again,
// so the refresh rate is set after that and checked once more
- (void)scheduleExternalRefreshRate {
    __weak SurfaceViewController *weakSelf = self;
    for (NSNumber *delay in @[@2, @5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay.intValue * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            SurfaceViewController *vc = weakSelf;
            if (vc == nil || !vc.isOnExternalDisplay || AMExternalScene() == nil) return;
            if (UIWindow.mainWindow.windowScene.activationState == UISceneActivationStateBackground) return;
            [vc reassertExternalOverscan];
            if (AMApplyExternalRefreshRate()) [vc updateSavedResolution];
        });
    }
}

// Re-checks where the game should be: back into the app window when the external screen is gone or the
// app window moved to the monitor, onto the external screen when it (re)appeared and the setting is on
- (void)updateDisplayPlacement {
    if (self.isOnExternalDisplay) {
        if (AMExternalScene() == nil || UIWindow.externalWindow.windowScene != AMExternalScene()) {
            NSLog(@"[Display] External screen no longer usable; game back in the app window");
            [self switchToInternalDisplay];
        }
        else [self scheduleExternalRefreshRate]; // back from the background, where the rate was restored
    } else if (getPrefBool(@"video.fullscreen_airplay") && UIWindow.externalWindow != nil && AMExternalScene() != nil) {
        [self switchToExternalDisplay];
    }
}

// iPadOS draws its pointer only on the iPad, so on the external display the game uses the launcher's cursor
// (the virtual mouse), which follows the hidden iPad pointer in menus. The virtual mouse preference itself is not changed.
- (void)updateExternalCursor {
    virtualMouseEnabled = YES;
    UIView *root = UIWindow.externalWindow.rootViewController.view;
    if (root != nil && self.mousePointerView.superview != root) [root addSubview:self.mousePointerView];
    AMSetPointerHidden(self.touchView, YES);
    CGSize size = self.surfaceView.bounds.size;
    virtualMouseFrame.origin = CGPointMake(size.width / 2, size.height / 2);
    [self updateExternalCursorSize];
    self.mousePointerView.hidden = isGrabbing;
    [self.mousePointerView.superview bringSubviewToFront:self.mousePointerView];
    [self setNeedsUpdateOfPrefersPointerLocked];
}

// Desktop-like size: 12x18 pixels at 1080p, growing with the display's resolution (16x24 at 1440p, 24x36 at 4K),
// times the Virtual mouse size setting
- (void)updateExternalCursorSize {
    if (!self.isOnExternalDisplay) return;
    UIScreen *screen = self.gameScreen;
    CGFloat screenScale = screen.scale > 0 ? screen.scale : 1.0;
    CGFloat pixels = MIN(self.surfaceView.bounds.size.width, self.surfaceView.bounds.size.height) * screenScale;
    if (pixels <= 0) return;
    CGFloat factor = pixels / 1080.0 * getPrefFloat(@"control.mouse_scale") / 100.0 / screenScale;
    virtualMouseFrame.size = CGSizeMake(12.0 * factor, 18.0 * factor);
    self.mousePointerView.frame = virtualMouseFrame;
}

- (void)layoutExternalWindow {
    UIWindow *window = UIWindow.externalWindow;
    if (window == nil) return;
    window.frame = window.windowScene.coordinateSpace.bounds;
    [window layoutIfNeeded];
}

- (void)switchToExternalDisplay {
    UIWindow *secondWindow = UIWindow.externalWindow;
    if (secondWindow == nil || self.isOnExternalDisplay) return;
    if (AMExternalScene() == nil || secondWindow.windowScene != AMExternalScene()) {
        NSLog(@"[Display] Not moving the game: no separate external screen (Stage Manager window on the monitor?)");
        return;
    }
    // Moving the game resizes it and makes it render; from the background that loses the GPU device
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground ||
        UIWindow.mainWindow.windowScene.activationState == UISceneActivationStateBackground) {
        NSLog(@"[Display] Not moving the game while the app is in the background");
        return;
    }

    [self.surfaceView removeFromSuperview];
    [self.mousePointerView removeFromSuperview];

    UILabel *noteLabel = [[UILabel alloc] initWithFrame:self.touchView.bounds];
    noteLabel.tag = AMExternalNoteTag;
    noteLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    noteLabel.numberOfLines = 0;
    noteLabel.textAlignment = NSTextAlignmentCenter;
    noteLabel.textColor = UIColor.whiteColor;
    noteLabel.text = localize(@"game.note.airplay", nil);
    [self.touchView addSubview:noteLabel];

    if (secondWindow.rootViewController == nil) {
        secondWindow.rootViewController = [[UIViewController alloc] init];
        secondWindow.rootViewController.view.backgroundColor = UIColor.blackColor;
    }
    [secondWindow.rootViewController.view addSubview:self.surfaceView];
    [secondWindow.rootViewController.view addSubview:self.mousePointerView];

    secondWindow.hidden = NO;
    [self applyExternalDisplaySettings];
    [self layoutExternalWindow];
    [self updateSavedResolution];
    [self updateExternalCursor];
}

- (void)switchToInternalDisplay {
    if (!self.isOnExternalDisplay) return;

    [self.surfaceView removeFromSuperview];
    [self.mousePointerView removeFromSuperview];

    AMRestoreExternalRefreshRate();
    UIWindow *secondWindow = UIWindow.externalWindow;
    secondWindow.hidden = YES;
    // Hand the external screen back to iOS's default mode for mirroring
    UIScreen *screen = AMExternalScreen();
    if (screen.preferredMode != nil && ![screen.currentMode isEqual:screen.preferredMode]) {
        screen.currentMode = screen.preferredMode;
    }

    [[self.touchView viewWithTag:AMExternalNoteTag] removeFromSuperview];
    // Back underneath anything else in the touch area, as at launch
    [self.touchView insertSubview:self.surfaceView atIndex:0];
    [self.touchView addSubview:self.mousePointerView];
    [self updateSavedResolution];

    AMSetPointerHidden(self.touchView, NO);
    virtualMouseEnabled = getPrefBool(@"control.virtmouse_enable");
    CGFloat mouseScale = getPrefFloat(@"control.mouse_scale") / 100.0;
    virtualMouseFrame = CGRectMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2, 18.0 * mouseScale, 27.0 * mouseScale);
    self.mousePointerView.frame = virtualMouseFrame;
    self.mousePointerView.hidden = isGrabbing || !virtualMouseEnabled;
    [self setNeedsUpdateOfPrefersPointerLocked];
}

@end
