#import <AppKit/AppKit.h>
// Opt-in WindowServer smoke test. Capture only our temporary display, never post input.
#import "../../src/desktop.m"
#include <unistd.h>

static BOOL waitForMode(CGDirectDisplayID screen, unsigned width, unsigned height, unsigned scale) {
    for (int i = 0; i < 60; i++) {
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(screen);
        if (mode) {
            BOOL good = CGDisplayModeGetPixelWidth(mode) == width &&
                        CGDisplayModeGetPixelHeight(mode) == height &&
                        CGDisplayModeGetWidth(mode) == width / scale &&
                        CGDisplayModeGetHeight(mode) == height / scale;
            if (i == 59 || good)
                printf("id %u: %zu x %zu pixels, %zu x %zu points, %.1f Hz\n", screen,
                       CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode),
                       CGDisplayModeGetWidth(mode), CGDisplayModeGetHeight(mode), CGDisplayModeGetRefreshRate(mode));
            CGDisplayModeRelease(mode);
            if (good)
                return YES;
        }
        usleep(50000);
    }
    return NO;
}
static BOOL online(CGDirectDisplayID screen) {
    CGDirectDisplayID ids[64];
    uint32_t count;
    assert(CGGetOnlineDisplayList(64, ids, &count) == kCGErrorSuccess);
    for (int i = 0; i < count; i++)
        if (ids[i] == screen)
            return YES;
    return NO;
}
static BOOL verifyFrame(void *ctx, unsigned w, unsigned h) {
    static uint8_t packet[4194304];
    for (int i = 0; i < 500; i++) {
        int n = motif_desktop_poll(ctx, packet, sizeof(packet), 3000000);
        if (n < 0) {
            printf("Capture failed %d\n", n);
            return NO;
        }
        if (n > 5) {
            motif_desktop_sent(ctx, n + 4);
            printf("HEVC sync %d, bytes %d\n", packet[4], n);
            return packet[4] == 1 && packet[0] * 256 + packet[1] == w &&
                   packet[2] * 256 + packet[3] == h;
        }
        usleep(10000);
    }
    return NO;
}
// Reconnecting at a different size must reuse the ColorSync identity.
static BOOL checkVirtualIdentity(void) {
    uint32_t first = availableVirtualSerial();
    if (!first) return NO;
    for (unsigned width = 832; width <= 960; width += 128) {
        CGDirectDisplayID screen;
        @autoreleasepool {
            MotifDisplay *display = makeVirtual(width, 480, NO, 60);
            screen = display.displayID;
            if (!screen || CGDisplaySerialNumber(screen) != first) return NO;
        }
        for (int i = 0; i < 60 && online(screen); i++) usleep(50000);
        if (online(screen) || availableVirtualSerial() != first) return NO;
    }
    return YES;
}

// Simulate the receiving Mac screen with two temporary displays.
// Never reconfigure the developer's actual main display during smoke tests.
static BOOL checkMirror(void) {
    MotifDisplay *sink = makeVirtual(1920, 1080, NO, 60);
    CGDirectDisplayID target = sink.displayID;
    if (!target || CGDisplayIsMain(target) || !waitForMode(target, 1920, 1080, 1)) return NO;
    MotifDisplay *other = makeVirtual(1280, 720, NO, 60);
    CGDirectDisplayID second = other.displayID;
    if (!second || CGDisplayIsMain(second) || !waitForMode(second, 1280, 720, 1)) return NO;
    if (CGDisplaySerialNumber(target) == CGDisplaySerialNumber(second)) return NO;
    NSArray *sinks = @[@(target), @(second)];
    CGPoint origin = CGDisplayBounds(target).origin;
    CGPoint secondOrigin = CGDisplayBounds(second).origin;
    void *capture = openDesktop(0, 440, 860, false, 60, MotifEncoderBitrate, sinks, NULL);
    if (!capture) return NO;
    CGDirectDisplayID source = [(__bridge MotifDesktop *)capture displayID];
    BOOL mirrored = CGDisplayMirrorsDisplay(target) == source &&
        CGDisplayMirrorsDisplay(second) == source &&
        waitForMode(source, 440, 860, 1) && verifyFrame(capture, 440, 860);
    motif_desktop_close(capture);
    BOOL restored = waitForMode(second, 1280, 720, 1) &&
        !CGDisplayIsInMirrorSet(second) && CGPointEqualToPoint(secondOrigin, CGDisplayBounds(second).origin) &&
        waitForMode(target, 1920, 1080, 1) &&
        !CGDisplayIsInMirrorSet(target) && CGPointEqualToPoint(origin, CGDisplayBounds(target).origin);
    printf("virtual mirror %u -> %u, captured %d restored %d\n", source, sink.displayID, mirrored, restored);
    if (!mirrored || !restored) {
        CGPoint a = CGDisplayBounds(target).origin, b = CGDisplayBounds(second).origin;
        printf("target (%g,%g) -> (%g,%g), second (%g,%g) -> (%g,%g)\n",
               origin.x, origin.y, a.x, a.y, secondOrigin.x, secondOrigin.y, b.x, b.y);
        return NO;
    }

    // Simulate a mode mismatch after the transaction has already committed.
    // Rollback must finish while both displays are still present.
    MotifDisplay *wrong = makeVirtual(832, 480, NO, 60);
    MotifMirror *attempt = [[MotifMirror alloc] initWithSinks:sinks];
    if (!wrong || !attempt || [attempt attach:wrong.displayID width:440 height:860 retina:NO])
        return NO;
    return waitForMode(other.displayID, 1280, 720, 1) && !CGDisplayIsInMirrorSet(second) &&
        CGPointEqualToPoint(secondOrigin, CGDisplayBounds(second).origin) &&
        waitForMode(sink.displayID, 1920, 1080, 1) &&
        CGDisplayIsActive(wrong.displayID) && !CGDisplayIsInMirrorSet(target) &&
        CGPointEqualToPoint(origin, CGDisplayBounds(target).origin);
}

int check(BOOL standalone) {
    if (!CGPreflightScreenCaptureAccess())
        return 6;
    if (!checkVirtualIdentity()) return 10;
    @autoreleasepool { if (!checkMirror()) return 8; }
    CGDirectDisplayID screen = 0, rotated = 0, low = 0, fixed = 0;
    @autoreleasepool {
        void *first = motif_desktop_open(0, 1320, 2868, true, 120, MotifEncoderBitrate, false, NULL);
        if (!first)
            return 1;
        screen = [(__bridge MotifDesktop *)first displayID];
        if (!waitForMode(screen, 1320, 2868, 2) || !verifyFrame(first, 1320, 2868))
            return 2;
        void *second = motif_desktop_open(0, 2868, 1320, true, 120, MotifEncoderBitrate, false, first);
        motif_desktop_close(first);
        rotated = [(__bridge MotifDesktop *)second displayID];
        if (!second || (!standalone && rotated != screen) || !waitForMode(rotated, 2868, 1320, 2) ||
            !verifyFrame(second, 2868, 1320))
            return 3;
        motif_desktop_close(second);
        void *custom = motif_desktop_open(0, 1600, 900, false, 60, MotifEncoderBitrate, false, NULL);
        fixed = [(__bridge MotifDesktop *)custom displayID];
        if (!custom || !waitForMode(fixed, 1600, 900, 1) || !verifyFrame(custom, 1600, 900))
            return 4;
        motif_desktop_close(custom);
        void *economy = motif_desktop_open(0, 880, 1912, false, 60, MotifEncoderBitrate, false, NULL);
        low = [(__bridge MotifDesktop *)economy displayID];
        if (!economy || !waitForMode(low, 880, 1912, 1) || !verifyFrame(economy, 880, 1912))
            return 7;
        motif_desktop_close(economy);
    }
    for (int i = 0; i < 60 && (online(screen) || online(rotated) || online(low) || online(fixed)); i++)
        usleep(50000);
    if (online(screen) || online(rotated) || online(low) || online(fixed))
        return 5;
    puts("Virtual display removed");
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 1) {
        dispatch_async(dispatch_get_global_queue(0, 0), ^{
          exit(check(YES));
        });
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:30];
        while (limit.timeIntervalSinceNow > 0)
            motif_desktop_pump();
        return 9;
    }
    [NSApplication sharedApplication];
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
      exit(check(NO));
    });
    [NSApp run];
}
