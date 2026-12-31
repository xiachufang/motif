#import <ApplicationServices/ApplicationServices.h>

// Record CoreGraphics events in memory. Never post test input to the desktop.
static CGEventType types[32];
static int posted;
static int clickCount;
static int keyCode;
static CGEventFlags keyFlags;
static void recordEvent(CGEventTapLocation location, CGEventRef event) {
    assert(posted < 32);
    CGEventType type = CGEventGetType(event);
    types[posted++] = type;
    if (type == kCGEventLeftMouseDown)
        clickCount = CGEventGetIntegerValueField(event, kCGMouseEventClickState);
    if (type == kCGEventKeyDown) {
        keyCode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        keyFlags = CGEventGetFlags(event);
    }
}
#define CGEventPost recordEvent
#define AXIsProcessTrusted() true
#define CGDisplayIsActive(id) true
#define CGDisplayBounds(id) CGRectMake(-1920, 0, 1920, 1080)
#import "../../src/desktop.m"
#undef CGEventPost
#undef AXIsProcessTrusted
#undef CGDisplayIsActive
#undef CGDisplayBounds
#include <unistd.h>

// Synthetic input only. Exercise the same one-slot mailbox and VT callback
// as ScreenCaptureKit without requiring Screen Recording permission.
static void offer(MotifDesktop *host, int index, int luma) {
    CVPixelBufferRef image;
    NSDictionary *attrs = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{}};
    assert(CVPixelBufferCreate(NULL, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                               (__bridge CFDictionaryRef)attrs, &image) == 0);
    CVPixelBufferLockBaseAddress(image, 0);
    for (int i = 0; i < 2; i++)
        memset(CVPixelBufferGetBaseAddressOfPlane(image, i), i ? 128 : luma,
               CVPixelBufferGetBytesPerRowOfPlane(image, i) * CVPixelBufferGetHeightOfPlane(image, i));
    CVPixelBufferUnlockBaseAddress(image, 0);
    [host offer:image pts:CMTimeMake(index, 30)];
    CVPixelBufferRelease(image);
}

// Inspect the actual VT control path without adding production diagnostics.
@interface VisionTestDesktop : MotifDesktop {
    int _outputs;
}
- (void)exercise:(BOOL)forceRate;
@end

@implementation VisionTestDesktop
- (void)encoded:(CMSampleBufferRef)sample status:(OSStatus)status flags:(VTEncodeInfoFlags)flags {
    // Lose a real reference, then report an explicit VT drop on the retry.
    // No new capture arrives until the decoder has a usable sync frame.
    ++_outputs;
    if (_outputs == 4 || _outputs == 5) {
        [super encoded:NULL status:0 flags:_outputs == 4 ? 0 : kVTEncodeInfo_FrameDropped];
        return;
    }
    [super encoded:sample status:status flags:flags];
}
- (void)exercise:(BOOL)forceRate {
    self.fps = 60;
    self.encoderMode = forceRate ? MotifEncoderBitrate : MotifEncoderQuality;
    [self configureWidth:1920 height:1080];
    assert(!self.failure);
    static uint8_t packet[4194304];
    int frames = 0;
    NSMutableData *recording = [NSMutableData data];
    void (^record)(int, int) = ^(int n, int seq) {
        uint32_t header[] = {htonl(n + 4), htonl(seq)};
        [recording appendBytes:header length:sizeof(header)];
        [recording appendBytes:packet length:n];
    };
    for (int i = 0; i < 12; ++i) {
        @autoreleasepool {
            CVPixelBufferRef image;
            NSDictionary *attrs = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{}};
            assert(!CVPixelBufferCreate(NULL, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                        (__bridge CFDictionaryRef)attrs, &image));
            assert(!CVPixelBufferLockBaseAddress(image, 0));
            uint8_t *plane = CVPixelBufferGetBaseAddressOfPlane(image, 0);
            size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(image, 0);
            // Repeating lines of high-contrast synthetic glyphs scroll 12 px/frame.
            for (int y = 0; y < 1080; ++y) {
                int row = y + i * 12;
                for (int x = 0; x < 1920; ++x) {
                    bool glyph = row % 32 < 21 && x % 16 < 12 &&
                                 ((x / 3 + row / 3) * (x / 16 + row / 32)) % 7 < 3;
                    plane[y * pitch + x] = glyph ? 30 : 220;
                }
            }
            memset(CVPixelBufferGetBaseAddressOfPlane(image, 1), 128,
                   CVPixelBufferGetBytesPerRowOfPlane(image, 1) * 540);
            CVPixelBufferUnlockBaseAddress(image, 0);
            [self offer:image pts:CMTimeMake(i + 1, 60)];
            CVPixelBufferRelease(image);
            int rate = i < 6 ? 12000000 : 3000000;
            int n = 0;
            for (int j = 0; j < 1000 && !n; ++j) {
                n = [self poll:packet capacity:sizeof(packet) rate:rate];
                usleep(1000);
            }
            assert(n > 5 && _vision.session && _vision.analyzer);
            ++frames;
            record(n, frames);
            if (i == 3) assert(packet[4] && _outputs >= 6);
            assert(_vision.ticket.sequence == _outputs);
            assert(![self poll:packet capacity:sizeof(packet) rate:rate]);
            [self sent:n + 4];
            assert(!_vision.ticket.sequence);
            usleep(9000);
        }
    }
    // Even a due refinement must not submit without decoder credit.
    usleep(80000);
    assert(![self poll:packet capacity:sizeof(packet) rate:0]);
    assert(!_busy && !_vision.ticket.sequence);
    uint64_t deadline = visionNow() + 1500000000;
    while (visionNow() < deadline) {
        @synchronized(self) {
            if (!_latest && !_busy && !self.packet) break;
        }
        int n = [self poll:packet capacity:sizeof(packet) rate:3000000];
        assert(n >= 0);
        if (n) {
            ++frames;
            record(n, frames);
            assert(_vision.ticket.sequence == _outputs);
            [self sent:n + 4];
        }
        usleep(2000);
    }
    assert(!_latest && !_busy && !self.packet && !_vision.ticket.sequence);
    if (forceRate) assert(_vision.mode == TAILVISION_BITRATE);
    assert([recording writeToFile:(forceRate ? @"rate" : @"quality") atomically:YES]);
    printf("TailVision mode %d, MSE %.2f, scrolling 12, refinements %d\n", _vision.mode, _mse, frames - 12);
    [self stop];
}
@end

int main(void) {
    double top = 0, bottom = 0;
    CGRect screen = CGRectMake(-1920, -300, 1920, 1000);
    assert(normalizeCaret(CGRectMake(-800, 500, 0, 20), screen, &top, &bottom));
    assert(top == 0.8 && bottom == 0.82);
    assert(!normalizeCaret(CGRectMake(200, 100, 0, 20), screen, &top, &bottom));
    assert(!normalizeCaret(CGRectMake(-800, 0, 1600, 500), screen, &top, &bottom));
    assert(!normalizeCaret(CGRectNull, screen, &top, &bottom));
    @autoreleasepool {
        MotifDesktop *host = [MotifDesktop new];
        host.fps = 120;
        host.encoderMode = MotifEncoderOriginal;
        [host configureWidth:1920 height:1080];
        assert(!host.failure);
        static uint8_t bytes[4194304];
        for (int seq = 1; seq <= 3; seq++) {
            offer(host, 2 * seq - 1, 210);
            offer(host, 2 * seq, 40 * seq);
            for (int i = 0; i < 10; i++) {
                assert([host poll:bytes capacity:sizeof(bytes) rate:0] == 0);
                usleep(1000);
            }
            // No further capture event, only credit returning.
            int length = 0;
            for (int i = 0; !length && i < 2000; i++) {
                length = [host poll:bytes + 4 capacity:sizeof(bytes) - 4 rate:3000000];
                usleep(1000);
            }
            assert(length > 5);
            [host sent:length + 4];
            bytes[3] = seq;
            assert([[NSData dataWithBytes:bytes length:length + 4] writeToFile:[@(seq) stringValue]
                                                                    atomically:YES]);
        }
        // The original HEVC path only sends new captures, never idle refinements.
        usleep(90000);
        assert([host poll:bytes capacity:sizeof(bytes) rate:3000000] == 0);
        usleep(50000);
        assert([host poll:bytes capacity:sizeof(bytes) rate:3000000] == 0);
        void *ctx = (__bridge void *)host;
        assert(motif_desktop_input(ctx, 1, .5, .5, 0, 0, NULL, 0));
        assert(clickCount == 1);
        assert(motif_desktop_input(ctx, 1, .5, .5, 0, 0, NULL, 0));
        assert(clickCount == 2);
        assert(motif_desktop_input(ctx, 7, .5, .5, 0, 0, NULL, 0));
        assert(types[posted - 1] == kCGEventRightMouseUp);
        assert(motif_desktop_input(ctx, 11, 0, 0, 256 + 8, 0, NULL, 0));
        assert(keyCode == 8 && (keyFlags & kCGEventFlagMaskCommand));
        assert(motif_desktop_input(ctx, 11, 0, 0, (14 << 8) | 123, 0, NULL, 0));
        assert(keyCode == 123 && keyFlags == (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift));
        assert(motif_desktop_input(ctx, 11, 0, 0, 0, 0, NULL, 0));
        assert(keyCode == 0 && keyFlags == 0);
        assert(types[posted - 1] == kCGEventKeyUp);
        assert(motif_desktop_input(ctx, 8, .5, .5, 0, 0, NULL, 0));
        assert(motif_desktop_input(ctx, 9, .3, .4, 0, 0, NULL, 0));
        assert(types[posted - 1] == kCGEventLeftMouseDragged);
        [host stop];
        assert(types[posted - 1] == kCGEventLeftMouseUp);
        puts("Synthetic mouse and shortcut events passed");
        // Explicit drops release the controller ticket even without credit.
        // A permanently failing encoder must eventually stop retrying.
        MotifDesktop *stalled = [MotifDesktop new];
        stalled.fps = 60;
        for (int i = 0; i < 7; ++i) {
            [stalled encoded:NULL status:0 flags:kVTEncodeInfo_FrameDropped];
            assert([stalled poll:bytes capacity:sizeof(bytes) rate:0] == (i == 6 ? -3 : 0));
        }
        [stalled stop];
        [[VisionTestDesktop new] exercise:NO];
        [[VisionTestDesktop new] exercise:YES];
    }
}
