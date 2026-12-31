// macOS private API. Resolve classes only at runtime so missing symbols
// never break launch or physical display capture. No direct class references.
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

@interface MotifDescriptor : NSObject
@property(strong) id queue;
@property(copy) NSString *name;
@property unsigned int vendorID, productID, serialNum, serialNumber;
@property unsigned int maxPixelsWide, maxPixelsHigh;
@property CGSize sizeInMillimeters;
@property CGPoint whitePoint, redPrimary, greenPrimary, bluePrimary;
@end
@interface MotifMode : NSObject
- (instancetype)initWithWidth:(unsigned)width height:(unsigned)height refreshRate:(double)rate;
@end
@interface MotifSettings : NSObject
@property unsigned hiDPI;
@property(copy) NSArray *modes;
@end
@interface MotifDisplay : NSObject
- (instancetype)initWithDescriptor:(MotifDescriptor *)descriptor;
@property(readonly) CGDirectDisplayID displayID;
- (BOOL)applySettings:(MotifSettings *)settings;
@end

bool motif_virtual_supported(void) {
    @autoreleasepool {
        if (@available(macOS 12.3, *)) {
            return [NSClassFromString(@"CGVirtualDisplay")
                       instancesRespondToSelector:@selector(initWithDescriptor:)] &&
                   [NSClassFromString(@"CGVirtualDisplay")
                       instancesRespondToSelector:@selector(applySettings:)] &&
                   [NSClassFromString(@"CGVirtualDisplayMode")
                       instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)] &&
                   NSClassFromString(@"CGVirtualDisplaySettings") &&
                   NSClassFromString(@"CGVirtualDisplayDescriptor");
        }
        return false;
    }
}
static BOOL matchesMode(CGDisplayModeRef mode, unsigned w, unsigned h, unsigned divisor) {
    return mode && CGDisplayModeGetPixelWidth(mode) == w && CGDisplayModeGetPixelHeight(mode) == h &&
           CGDisplayModeGetWidth(mode) == w / divisor && CGDisplayModeGetHeight(mode) == h / divisor;
}
// WindowServer may choose a 1x fallback even when a 2x mode was requested.
// Select only a mode belonging to the temporary display we own.
static BOOL selectVirtualMode(MotifDisplay *display, unsigned w, unsigned h, unsigned divisor) {
    CGDirectDisplayID screen = display.displayID;
    if (!screen || !CGDisplayIsOnline(screen))
        return NO;
    CGDisplayModeRef current = CGDisplayCopyDisplayMode(screen);
    BOOL ready = matchesMode(current, w, h, divisor);
    if (current)
        CGDisplayModeRelease(current);
    if (ready)
        return YES;
    NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes : @YES};
    NSArray *all =
        CFBridgingRelease(CGDisplayCopyAllDisplayModes(screen, (__bridge CFDictionaryRef)options));
    for (id item in all) {
        CGDisplayModeRef m = (__bridge CGDisplayModeRef)item;
        if (matchesMode(m, w, h, divisor))
            return CGDisplaySetDisplayMode(screen, m, NULL) == kCGErrorSuccess;
    }
    return NO;
}
static BOOL setVirtualMode(MotifDisplay *display, unsigned width, unsigned height, BOOL retina, unsigned fps) {
    @try {
        MotifSettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
        settings.hiDPI = retina;
        unsigned divisor = retina ? 2 : 1;
        MotifMode *mode = [(MotifMode *)[NSClassFromString(@"CGVirtualDisplayMode") alloc]
            initWithWidth:width / divisor
                   height:height / divisor
              refreshRate:fps == 120 ? 120.0 : 60.0];
        if (!mode)
            return NO;
        settings.modes = @[ mode ];
        if (![display applySettings:settings])
            return NO;
        for (int i = 0; i < 30; i++) {
            if (selectVirtualMode(display, width, height, divisor))
                return YES;
            [NSThread sleepForTimeInterval:.05];
        }
        return NO;
    } @catch (NSException *exception) {
        return NO;
    }
}
enum { MotifVendor = 0x4d46, MotifProduct = 1 };

// ColorSync persists an ICC profile per display identity. Reuse the lowest
// free serial, including after a process restart. During mode fallback the
// previous display can still be online, as can another Motif host's display.
static uint32_t availableVirtualSerial(void) {
    CGDirectDisplayID ids[64];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(64, ids, &count) != kCGErrorSuccess || count == 64)
        return 0;
    bool used[65] = {false};
    for (uint32_t i = 0; i < count; i++) {
        if (CGDisplayVendorNumber(ids[i]) != MotifVendor || CGDisplayModelNumber(ids[i]) != MotifProduct)
            continue;
        uint32_t serial = CGDisplaySerialNumber(ids[i]);
        if (serial <= count + 1)
            used[serial] = true;
    }
    for (uint32_t serial = 1; serial <= count + 1; serial++)
        if (!used[serial])
            return serial;
    return 0;
}

static MotifDisplay *makeVirtual(unsigned width, unsigned height, BOOL retina, unsigned fps) {
    if (!motif_virtual_supported())
        return nil;
    @try {
        MotifDescriptor *desc = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
        desc.name = @"Motif Mobile";
        desc.queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
        desc.vendorID = MotifVendor;
        desc.productID = MotifProduct;
        uint32_t serial = availableVirtualSerial();
        if (!serial)
            return nil;
        desc.serialNum = serial;
        if ([desc respondsToSelector:@selector(setSerialNumber:)])
            desc.serialNumber = desc.serialNum;
        desc.maxPixelsWide = desc.maxPixelsHigh = MAX(width, height);
        double mm = 25.4 / (retina ? 220. : 110.);
        desc.sizeInMillimeters = CGSizeMake(width * mm, height * mm);
        desc.whitePoint = CGPointMake(.3127, .329);
        desc.redPrimary = CGPointMake(.64, .33);
        desc.greenPrimary = CGPointMake(.30, .60);
        desc.bluePrimary = CGPointMake(.15, .06);
        MotifDisplay *display =
            [(MotifDisplay *)[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:desc];
        if (!display.displayID || !setVirtualMode(display, width, height, retina, fps))
            return nil;
        return display;
    } @catch (NSException *exception) {
        return nil;
    }
}

#import <dlfcn.h>

// Enumerate before creating Motif Mobile. Active-only enumeration misses
// secondary displays that are already in a hardware mirror set.
static NSArray<NSNumber *> *mirrorDisplays(void) {
    CGDirectDisplayID ids[64];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(64, ids, &count) || count == 64) return nil;
    CFDictionaryRef (*infoForDisplay)(CGDirectDisplayID) =
        dlsym(RTLD_DEFAULT, "CoreDisplay_DisplayCreateInfoDictionary");
    CFStringRef *virtualKey = dlsym(RTLD_DEFAULT, "kCGDisplayIsVirtualDevice");
    NSMutableArray *targets = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID screen = ids[i];
        NSDictionary *info = infoForDisplay && virtualKey ? CFBridgingRelease(infoForDisplay(screen)) : nil;
        if ((info && [info[(__bridge NSString *)*virtualKey] boolValue]) ||
            (CGDisplayVendorNumber(screen) == MotifVendor && CGDisplayModelNumber(screen) == MotifProduct))
            continue;
        if (CGDisplayIsActive(screen) || CGDisplayIsInMirrorSet(screen))
            [targets addObject:@(screen)];
    }
    return targets;
}

@interface MotifMirrorTarget : NSObject {
@public
    CGDirectDisplayID screen, originalSource;
    CGPoint origin;
    CGDisplayModeRef mode;
}
@end
@implementation MotifMirrorTarget
- (void)dealloc {
    if (mode) CGDisplayModeRelease(mode);
}
@end

@interface MotifMirror : NSObject {
    NSArray<MotifMirrorTarget *> *_targets;
    CGDirectDisplayID _source;
    CGPoint _origin, _sourceOrigin;
    BOOL _wasMain;
}
- (instancetype)initWithSinks:(NSArray<NSNumber *> *)sinks;
- (BOOL)attach:(CGDirectDisplayID)source width:(unsigned)w height:(unsigned)h retina:(BOOL)retina;
- (void)restore;
@end

@implementation MotifMirror
- (instancetype)initWithSinks:(NSArray<NSNumber *> *)sinks {
    if (!(self = [super init]) || !sinks.count) return nil;
    NSMutableArray *targets = [NSMutableArray array];
    for (NSNumber *number in sinks) {
        CGDirectDisplayID screen = number.unsignedIntValue;
        if (!screen || !CGDisplayIsOnline(screen) || CGDisplayIsAlwaysInMirrorSet(screen)) return nil;
        MotifMirrorTarget *target = [MotifMirrorTarget new];
        target->screen = screen;
        target->originalSource = CGDisplayMirrorsDisplay(screen);
        // Never break a group controlled by another virtual display.
        if (target->originalSource && ![sinks containsObject:@(target->originalSource)]) return nil;
        target->origin = CGDisplayBounds(screen).origin;
        target->mode = CGDisplayCopyDisplayMode(screen);
        if (!target->mode && !target->originalSource) return nil;
        if (!targets.count || CGDisplayIsMain(screen)) _origin = target->origin;
        if (CGDisplayIsMain(screen)) _wasMain = YES;
        [targets addObject:target];
    }
    _targets = [targets copy];
    return self;
}
- (BOOL)attach:(CGDirectDisplayID)source width:(unsigned)w height:(unsigned)h retina:(BOOL)retina {
    if (!source || CGDisplayIsInMirrorSet(source)) return NO;
    // Creating a virtual display can insert it between two existing displays
    // and shift both before mirroring. Reserve the outer edge instead.
    MotifMirrorTarget *left = nil;
    for (MotifMirrorTarget *t in _targets) {
        if (!t->originalSource && (!left || t->origin.x < left->origin.x)) left = t;
    }
    if (!left) return NO;
    _sourceOrigin = CGPointMake(left->origin.x - CGRectGetWidth(CGDisplayBounds(source)), left->origin.y);
    CGDisplayConfigRef config;
    if (CGBeginDisplayConfiguration(&config)) return NO;
    for (MotifMirrorTarget *t in _targets) {
        if (source == t->screen || !CGDisplayIsOnline(t->screen) ||
            CGDisplayMirrorsDisplay(t->screen) != t->originalSource ||
            (t->originalSource && CGConfigureDisplayMirrorOfDisplay(config, t->screen, 0))) {
            CGCancelDisplayConfiguration(config);
            return NO;
        }
    }
    for (MotifMirrorTarget *t in _targets) {
        if (CGConfigureDisplayMirrorOfDisplay(config, t->screen, source)) {
            CGCancelDisplayConfiguration(config);
            return NO;
        }
    }
    if (CGConfigureDisplayOrigin(config, source, _origin.x, _origin.y)) {
        CGCancelDisplayConfiguration(config);
        return NO;
    }
    if (CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly)) return NO;
    _source = source;
    for (int i = 0; i < 20; i++) {
        BOOL ready = CGDisplayIsActive(source) && (!_wasMain || CGDisplayIsMain(source));
        for (MotifMirrorTarget *t in _targets)
            ready = ready && CGDisplayMirrorsDisplay(t->screen) == source;
        if (ready) {
            CGDisplayModeRef mode = CGDisplayCopyDisplayMode(source);
            BOOL exact = matchesMode(mode, w, h, retina ? 2 : 1);
            if (mode) CGDisplayModeRelease(mode);
            if (exact) return YES;
        }
        [NSThread sleepForTimeInterval:.05];
    }
    [self restore];
    return NO;
}
- (BOOL)restoreTargets:(NSArray<MotifMirrorTarget *> *)targets modes:(BOOL)modes {
    CGDisplayConfigRef config;
    if (CGBeginDisplayConfiguration(&config)) return NO;
    for (MotifMirrorTarget *t in targets) {
        if (CGDisplayMirrorsDisplay(t->screen) != _source ||
            CGConfigureDisplayMirrorOfDisplay(config, t->screen, kCGNullDirectDisplay)) {
            CGCancelDisplayConfiguration(config);
            return NO;
        }
    }
    // Vacate the original main display's position in the same transaction.
    // Otherwise WindowServer may shift a restored screen to avoid overlap
    // with the virtual source, which remains online until capture is released.
    if (modes && CGDisplayIsOnline(_source) &&
        CGConfigureDisplayOrigin(config, _source, _sourceOrigin.x, _sourceOrigin.y)) {
        CGCancelDisplayConfiguration(config);
        return NO;
    }
    for (MotifMirrorTarget *t in targets) {
        CGError error = kCGErrorSuccess;
        if (t->originalSource && targets.count > 1 && CGDisplayIsOnline(t->originalSource) &&
            CGDisplayMirrorsDisplay(t->originalSource) == _source) {
            error = CGConfigureDisplayMirrorOfDisplay(config, t->screen, t->originalSource);
        } else if (modes || targets.count > 1) {
            if (modes && t->mode)
                error = CGConfigureDisplayWithDisplayMode(config, t->screen, t->mode, NULL);
            if (!error)
                error = CGConfigureDisplayOrigin(config, t->screen, t->origin.x, t->origin.y);
        }
        if (error) {
            CGCancelDisplayConfiguration(config);
            return NO;
        }
    }
    return CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly) == kCGErrorSuccess;
}
- (void)restore {
    if (!_source) return;
    NSMutableArray *owned = [NSMutableArray array];
    for (MotifMirrorTarget *t in _targets)
        if (CGDisplayIsOnline(t->screen) && CGDisplayMirrorsDisplay(t->screen) == _source)
            [owned addObject:t];
    // A cable change can invalidate a saved mode. Retry without stale modes.
    if (owned.count && ![self restoreTargets:owned modes:YES] && ![self restoreTargets:owned modes:NO]) {
        for (MotifMirrorTarget *t in owned)
            [self restoreTargets:@[t] modes:NO];
    }
    _source = 0;
}
@end
