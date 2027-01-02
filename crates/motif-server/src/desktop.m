#import "virtual_display.h"
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import "desktop_vision.h"

bool motif_desktop_can_control(void) { return AXIsProcessTrusted(); }
bool motif_desktop_can_record(void) { return CGPreflightScreenCaptureAccess(); }

// The embedded Mac app already drives AppKit. Only standalone motifd needs
// this pump for WindowServer to invalidate display-mode caches after rotation.
void motif_desktop_pump(void) {
    @autoreleasepool {
        if (!NSApp) {
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
            [NSApp finishLaunching];
        }
        NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                            untilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]
                                               inMode:NSDefaultRunLoopMode
                                              dequeue:YES];
        if (event)
            [NSApp sendEvent:event];
    }
}

// SCStream owns three surfaces. Keep only the newest pending surface. Never
// replace an encoded sample: Rust grants one encode at a time, in decode order.
// AX and CGDisplayBounds both use global points with a top-left origin.
// A zero-width caret is valid. Ignore other displays and implausible ranges.
static bool normalizeCaret(CGRect rect, CGRect screen, double *top, double *bottom) {
    if (!isfinite(rect.origin.x) || !isfinite(rect.origin.y) ||
        !isfinite(rect.size.width) || !isfinite(rect.size.height) ||
        rect.size.width < 0 || rect.size.height <= 0 || rect.size.height > 160 ||
        screen.size.height <= 1 || !CGRectContainsPoint(screen,
            CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect)))) return false;
    *top = MAX(0., (CGRectGetMinY(rect) - screen.origin.y) / screen.size.height);
    *bottom = MIN(1., (CGRectGetMaxY(rect) - screen.origin.y) / screen.size.height);
    return true;
}

static bool axGeometry(AXUIElementRef element, CFStringRef key, CFTypeRef parameter,
                       AXValueType type, void *out) {
    CFTypeRef value = NULL;
    AXError status = parameter ?
        AXUIElementCopyParameterizedAttributeValue(element, key, parameter, &value) :
        AXUIElementCopyAttributeValue(element, key, &value);
    bool ok = status == kAXErrorSuccess && value && CFGetTypeID(value) == AXValueGetTypeID()
        && AXValueGetType(value) == type && AXValueGetValue(value, type, out);
    if (value) CFRelease(value);
    return ok;
}

// Zero means inconclusive. Never infer editability from a selection alone:
// read-only web content also exposes selected text and caret geometry.
static int8_t keyboardFocus(AXUIElementRef field, CGPoint tap) {
    CFTypeRef role = NULL;
    if (AXUIElementCopyAttributeValue(field, kAXRoleAttribute, &role) != kAXErrorSuccess || !role)
        return 0;
    bool text = CFEqual(role, kAXTextFieldRole) || CFEqual(role, kAXTextAreaRole)
        || CFEqual(role, kAXComboBoxRole);
    bool control = CFEqual(role, kAXButtonRole) || CFEqual(role, kAXCheckBoxRole)
        || CFEqual(role, kAXRadioButtonRole) || CFEqual(role, CFSTR("AXLink"))
        || CFEqual(role, kAXPopUpButtonRole) || CFEqual(role, kAXStaticTextRole)
        || CFEqual(role, kAXWindowRole);
    CFRelease(role);
    if (control) return -1;
    CFTypeRef editable = NULL;
    AXUIElementCopyAttributeValue(field, CFSTR("AXEditable"), &editable);
    if (editable) {
        bool yes = CFEqual(editable, kCFBooleanTrue);
        bool no = CFEqual(editable, kCFBooleanFalse);
        CFRelease(editable);
        if (no) return -1;
        if (!yes) return 0;
    } else {
        Boolean writable = false;
        if (!text || AXUIElementIsAttributeSettable(field, kAXValueAttribute, &writable)
            != kAXErrorSuccess || !writable) return 0;
    }
    CGPoint origin;
    CGSize size;
    if (!axGeometry(field, kAXPositionAttribute, NULL, kAXValueCGPointType, &origin)
        || !axGeometry(field, kAXSizeAttribute, NULL, kAXValueCGSizeType, &size)
        || size.width <= 0 || size.height <= 0) return 0;
    return CGRectContainsPoint((CGRect){origin, size}, tap) ? 1 : -1;
}

static CGRect focusedCaret(CGPoint tap, int8_t *keyboard) {
    if (!AXIsProcessTrusted()) return CGRectNull;
    // A standalone server may get kAXErrorCannotComplete for system-wide
    // focus. Query the foreground app directly and bound its response time.
    pid_t pid = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    if (pid <= 0) return CGRectNull;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.08);
    CFTypeRef focus = NULL;
    AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute, &focus);
    CFRelease(app);
    CGRect rect = CGRectNull;
    if (focus && CFGetTypeID(focus) == AXUIElementGetTypeID()) {
        AXUIElementRef field = (AXUIElementRef)focus;
        AXUIElementSetMessagingTimeout(field, 0.08);
        if (keyboard) *keyboard = keyboardFocus(field, tap);
        CFRange range;
        if (axGeometry(field, kAXSelectedTextRangeAttribute, NULL, kAXValueCFRangeType, &range)
            && range.location >= 0 && range.length == 0) {
            AXValueRef param = AXValueCreate(kAXValueCFRangeType, &range);
            if (param) {
                axGeometry(field, kAXBoundsForRangeParameterizedAttribute, param,
                           kAXValueCGRectType, &rect);
                CFRelease(param);
            }
        }
        // Only use small, known text fields as a fallback, never an editor pane.
        if (CGRectIsNull(rect) || rect.size.height <= 0) {
            CFTypeRef role = NULL;
            AXUIElementCopyAttributeValue(field, kAXRoleAttribute, &role);
            if (role && CFEqual(role, kAXTextFieldRole)) {
                CGPoint origin;
                CGSize size;
                if (axGeometry(field, kAXPositionAttribute, NULL, kAXValueCGPointType, &origin)
                    && axGeometry(field, kAXSizeAttribute, NULL, kAXValueCGSizeType, &size)
                    && size.height <= 80) rect = (CGRect){origin, size};
            }
            if (role) CFRelease(role);
        }
    }
    if (focus) CFRelease(focus);
    return rect;
}

typedef struct {
    double x, y, width, height, hotX, hotY, caretTop, caretBottom;
    uint32_t input, shape;
    bool visible;
    int8_t keyboard;
} MotifPointer;

typedef NS_ENUM(uint32_t, MotifEncoder) {
    MotifEncoderBitrate = 0,
    MotifEncoderQuality = 1,
    MotifEncoderOriginal = 2,
};

API_AVAILABLE(macos(12.3))
@interface MotifDesktop : NSObject <SCStreamOutput, SCStreamDelegate> {
    VTCompressionSessionRef _encoder;
    CVPixelBufferRef _latest;
    BOOL _busy, _stopped;
    BOOL _dropped, _needsSync;
    unsigned _dropCount;
    uint64_t _retryAt;
    MotifVision _vision;
    BOOL _dirty;
    double _mse;
    bool _sampling, _sampled;
    MotifPointer _pointer;
    BOOL _caretBusy, _caretEnabled;
    uint32_t _caretInput, _caretEpoch;
    double _caretTop, _caretBottom;
    CFTimeInterval _nextCaret;
    int8_t _keyboard;
    NSData *_cursorPNG, *_cursorPixels;

    uint64_t _source;
}
@property SCStream *stream;
@property(strong) MotifDisplay *virtualScreen;
@property(strong) MotifMirror *mirror;
@property CGSize requested;
@property int attempts;
@property int fps;
@property MotifEncoder encoderMode;
@property CGDirectDisplayID displayID;
@property BOOL dragging;
@property CGPoint lastPoint;
@property CFTimeInterval lastTap;
@property CFTimeInterval keyboardTap;
- (void)releaseDrag;
@property NSData *packet;
@property int failure;
@property CGSize size;
@end

@implementation MotifDesktop
- (void)configureWidth:(int)width height:(int)height {
    self.size = CGSizeMake(width, height);
    NSDictionary *spec = @{
        (__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES
    };
    switch (self.encoderMode) {
    case MotifEncoderOriginal:
        _vision.mode = TAILVISION_NONE;
        break;
    case MotifEncoderBitrate:
        _vision.mode = TAILVISION_BITRATE;
        break;
    case MotifEncoderQuality:
        _vision.mode = visionControl(spec);
        break;
    }
    if (VTCompressionSessionCreate(NULL, width, height, kCMVideoCodecType_HEVC,
                                   (__bridge CFDictionaryRef)spec, NULL, NULL, NULL, NULL,
                                   &self->_encoder)) {
        self.failure = -2;
        return;
    }
    VTCompressionSessionRef enc = self->_encoder;
    if (_vision.mode != TAILVISION_NONE) {
        if (@available(macOS 14.4, *))
            VTSessionSetProperty(enc, kVTCompressionPropertyKey_CalculateMeanSquaredError, kCFBooleanTrue);
    }
    VTSessionSetProperty(enc, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(enc, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFNumberRef) @(self.fps));
    if (VTSessionSetProperty(enc, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)) {
        self.failure = -2;
        return;
    }
}
- (void)start:(CGDirectDisplayID)displayID {
    self.displayID = displayID;
    [SCShareableContent
        getShareableContentExcludingDesktopWindows:NO
                               onScreenWindowsOnly:YES
                                 completionHandler:^(SCShareableContent *content, NSError *error) {
                                   [self startDisplay:displayID content:content];
                                 }];
}
- (void)startDisplay:(CGDirectDisplayID)displayID content:(SCShareableContent *)content {
    @synchronized(self) {
        if (self->_stopped)
            return;
        SCDisplay *display = nil;
        for (SCDisplay *item in content.displays)
            if (item.displayID == displayID) {
                display = item;
                break;
            }
        if (!display && self.virtualScreen && ++self.attempts < 12) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                             @synchronized(self) {
                                 if (!self->_stopped)
                                     [self start:displayID];
                             }
                           });
            return;
        }
        if (!display) {
            self.failure = -1;
            return;
        }
        size_t w = CGDisplayPixelsWide(displayID), h = CGDisplayPixelsHigh(displayID);
        if (self.virtualScreen) {
            w = self.requested.width;
            h = self.requested.height;
        }
        if (!w || !h) {
            self.failure = -1;
            return;
        }
        double scale = MIN(1., MIN(2880. / MAX(w, h), sqrt(4000000. / (w * h))));
        int width = (int)(w * scale) & ~1, height = (int)(h * scale) & ~1;
        [self configureWidth:width height:height];
        if (self.failure)
            return;
        SCStreamConfiguration *config = [SCStreamConfiguration new];
        config.width = width;
        config.height = height;
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        config.minimumFrameInterval = CMTimeMake(1, self.fps);
        config.queueDepth = 3;
        config.showsCursor = NO;
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
        self.stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
        NSError *problem = nil;
        if (![self.stream addStreamOutput:self
                                     type:SCStreamOutputTypeScreen
                       sampleHandlerQueue:dispatch_queue_create("motif.capture", DISPATCH_QUEUE_SERIAL)
                                    error:&problem]) {
            self.failure = -1;
            return;
        }
        [self.stream startCaptureWithCompletionHandler:^(NSError *e) {
          if (e)
              self.failure = -1;
        }];
    }
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    self.failure = -1;
}
- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sample
                   ofType:(SCStreamOutputType)type {
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
    NSNumber *status = attachments.firstObject[SCStreamFrameInfoStatus];
    CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
    if (!buffer || !status || status.integerValue != SCFrameStatusComplete)
        return;
    [self offer:buffer pts:CMSampleBufferGetPresentationTimeStamp(sample)];
}
- (void)offer:(CVPixelBufferRef)buffer pts:(CMTime)pts {
    @synchronized(self) {
        if (_stopped)
            return;
        CVPixelBufferRelease(_latest);
        _latest = CVPixelBufferRetain(buffer);
        _source = CMTIME_IS_NUMERIC(pts) && pts.value > 0
                      ? CMTimeConvertScale(pts, NSEC_PER_SEC, kCMTimeRoundingMethod_Default).value
                      : visionNow();
        _dirty = YES;
    }
}
- (void)encoded:(CMSampleBufferRef)sample status:(OSStatus)status flags:(VTEncodeInfoFlags)flags {
    CMBlockBufferRef block = sample ? CMSampleBufferGetDataBuffer(sample) : NULL;
    size_t length = block ? CMBlockBufferGetDataLength(block) : 0;
    if (status || !length || (flags & kVTEncodeInfo_FrameDropped)) {
        // VT can report a rate-control drop as an empty sample without the
        // drop flag. Only an explicit drop guarantees no missing reference.
        @synchronized(self) {
            if (_stopped) return;
            _dropped = YES;
            _busy = NO;
            if (!(flags & kVTEncodeInfo_FrameDropped)) _needsSync = YES;
            if (!_dropCount)
                NSLog(@"Motif HEVC retry: status %d flags %u bytes %zu", (int)status, (unsigned)flags, length);
        }
        return;
    }
    if (length > 4 * 1024 * 1024) {
        self.failure = -3;
        return;
    }
    NSArray *atts = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, true);
    BOOL sync = ![atts.firstObject[(__bridge NSString *)kCMSampleAttachmentKey_NotSync] boolValue];
    if (_needsSync && !sync) {
        @synchronized(self) {
            _dropped = YES;
            _busy = NO;
        }
        return;
    }
    uint16_t dims[] = {htons(self.size.width), htons(self.size.height)};
    NSMutableData *data = [NSMutableData dataWithBytes:dims length:4];
    uint8_t key = sync;
    [data appendBytes:&key length:1];
    if (sync) {
        for (int i = 0; i < 3; i++) {
            const uint8_t *bytes;
            size_t size;
            int nalSize;
            if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    CMSampleBufferGetFormatDescription(sample), i, &bytes, &size, NULL, &nalSize) ||
                nalSize != 4 || size > 65535) {
                self.failure = -3;
                return;
            }
            uint16_t n = htons(size);
            [data appendBytes:&n length:2];
            [data appendBytes:bytes length:size];
        }
    }
    size_t offset = data.length;
    data.length += length;
    if (CMBlockBufferCopyDataBytes(block, 0, length, (uint8_t *)data.mutableBytes + offset)) {
        self.failure = -3;
        return;
    }
    double mse = -1;
    if (@available(macOS 14.4, *)) {
        NSDictionary *metrics = atts.firstObject[(__bridge NSString *)kVTSampleAttachmentKey_QualityMetrics];
        NSNumber *value = metrics[(__bridge NSString *)kVTSampleAttachmentQualityMetricsKey_LumaMeanSquaredError];
        if ([value isKindOfClass:NSNumber.class]) mse = value.doubleValue;
    }
    @synchronized(self) {
        _mse = mse;
        if (!_stopped)
            self.packet = data;
        _busy = NO;
    }
}
- (int)poll:(uint8_t *)dst capacity:(size_t)cap rate:(int)rate {
    CVPixelBufferRef pixel;
    uint64_t source, now;
    bool refresh;
    @synchronized(self) {
        if (self.failure)
            return self.failure;
        if (_dropped) {
            // The writer owns TailVision. Never issue a wire sequence or
            // consume ACK credit for a submission without an output packet.
            visionComplete(&_vision, 0, -1);
            _dropped = NO;
            _dirty = YES;
            if (++_dropCount > 6) return -3;
            _retryAt = visionNow() + (NSEC_PER_SEC / self.fps) * MIN(_dropCount, 4u);
        }
        if (self.packet) {
            _dropCount = 0;
            _needsSync = NO;
            _retryAt = 0;
            NSData *data = self.packet;
            self.packet = nil;
            if (data.length > cap)
                return -3;
            memcpy(dst, data.bytes, data.length);
            return (int)data.length;
        }
        // During rotation drain the submitted unit before retiring this encoder.
        if (rate < 0)
            return _busy ? 0 : -5;
        if (_busy || !_latest || _vision.ticket.sequence)
            return 0;
        now = visionNow();
        if (now < _retryAt) return 0;
        refresh = !_dirty;
        if (refresh) {
            double wait;
            if (!tailvision_next_refresh(_vision.session, now, &wait)) {
                CVPixelBufferRelease(_latest);
                _latest = NULL;
                return 0;
            }
            if (wait > 0) return 0;
        }
        if (!rate) return 0;
        // Reuse the same mailbox for refinement. A new capture immediately
        // supersedes the old picture, even while this submission is encoding.
        pixel = CVPixelBufferRetain(_latest);
        source = _source;
        _dirty = NO;
        _busy = YES;
    }
    int ready = visionPrepare(&_vision, _encoder, pixel, rate, self.fps, source, now, refresh);
    if (ready <= 0) {
        @synchronized(self) {
            _busy = NO;
            if (!_dirty) {
                CVPixelBufferRelease(_latest);
                _latest = NULL;
            }
        }
        CVPixelBufferRelease(pixel);
        return ready;
    }
    // Refinements and fresh pictures share one strictly increasing timeline.
    CMTime pts = CMTimeMake(now, NSEC_PER_SEC);
    NSDictionary *options = _needsSync ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
    VTEncodeInfoFlags info = 0;
    OSStatus status = VTCompressionSessionEncodeFrameWithOutputHandler(
        _encoder, pixel, pts, kCMTimeInvalid, (__bridge CFDictionaryRef)options, &info,
        ^(OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
          [self encoded:sample status:status flags:flags];
        });
    CVPixelBufferRelease(pixel);
    // A synchronous rejection may have no output callback. Some encoders
    // already called it inline, in which case the submission is settled.
    if (status || (info & kVTEncodeInfo_FrameDropped)) {
        @synchronized(self) {
            if (_busy) [self encoded:NULL status:status flags:info];
        }
    }
    return 0;
}
// AppKit cursor images must be read on the main thread. Never wait on that
// thread from the capture loop, and never queue more than one pending sample.
- (void)samplePointer:(uint32_t)input {
    MotifPointer next = { .input = input };
    CGRect bounds = CGDisplayBounds(self.displayID);
    CGEventRef event = CGEventCreate(NULL);
    CGPoint point = event ? CGEventGetLocation(event) : CGPointZero;
    BOOL inside = event && CGRectContainsPoint(bounds, point) &&
                  bounds.size.width > 1 && bounds.size.height > 1;
    if (event) CFRelease(event);
    NSData *pixels = nil, *png = nil;
    if (inside) {
        next.x = MIN(1., (point.x - bounds.origin.x) / (bounds.size.width - 1));
        next.y = MIN(1., (point.y - bounds.origin.y) / (bounds.size.height - 1));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        // CGCursorIsVisible is unsupported and returns false even for a
        // visible arrow on modern macOS. Transparent sprites hide themselves.
        next.visible = true;
        NSCursor *cursor = NSCursor.currentSystemCursor;
#pragma clang diagnostic pop
        if (cursor) {
            NSImage *image = cursor.image;
            NSSize size = image.size;
            CGImageRef cg = [image CGImageForProposedRect:NULL context:nil hints:nil];
            if (cg && CGImageGetWidth(cg) <= 256 && CGImageGetHeight(cg) <= 256 &&
                size.width > 0 && size.width <= 128 && size.height > 0 && size.height <= 128) {
                pixels = CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(cg)));
                next.width = size.width;
                next.height = size.height;
                next.hotX = cursor.hotSpot.x;
                next.hotY = cursor.hotSpot.y;
                if (pixels && ![pixels isEqualToData:_cursorPixels]) {
                    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:cg];
                    png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                }
            }
        }
    }
    @synchronized(self) {
        if (next.visible && ![pixels isEqualToData:_cursorPixels] && (pixels || _cursorPixels)) {
            _cursorPixels = pixels;
            _cursorPNG = png.length <= 32768 ? png : nil;
            _pointer.shape++;
        }
        next.shape = _pointer.shape;
        _pointer = next;
        _sampled = YES;
        _sampling = NO;
    }
}

// Called under the pointer lock. AX can block on a remote application, so
// allow just one outstanding query, off the main and capture threads.
- (void)updateCaret:(BOOL)enabled input:(uint32_t)input {
    if (enabled != _caretEnabled || _caretInput != input) {
        _caretEnabled = enabled;
        _caretInput = input;
        _caretEpoch++;
        _caretTop = _caretBottom = 0;
        _keyboard = 0;
        // Give the target time to process the posted mouse-up before querying AX.
        _nextCaret = NSProcessInfo.processInfo.systemUptime + 0.045;
    }
    if (!enabled || _caretBusy || _stopped) return;
    CFTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now < _nextCaret) return;
    _nextCaret = now + 0.10;
    _caretBusy = YES;
    uint32_t epoch = _caretEpoch;
    CGPoint tap = self.lastPoint;
    BOOL probe = now - self.keyboardTap < 0.75;
    CGDirectDisplayID display = self.displayID;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            double top = 0, bottom = 0;
            int8_t keyboard = 0;
            CGRect rect = focusedCaret(tap, probe ? &keyboard : NULL);
            normalizeCaret(rect, CGDisplayBounds(display), &top, &bottom);
            @synchronized(self) {
                self->_caretBusy = NO;
                if (epoch == self->_caretEpoch && !self->_stopped) {
                    self->_keyboard = keyboard;
                    self->_caretTop = top;
                    self->_caretBottom = bottom;
                }
            }
        }
    });
}

- (int)pointer:(MotifPointer *)out input:(uint32_t)input known:(uint32_t)known caret:(bool)caret
         bytes:(uint8_t *)bytes capacity:(size_t)cap {
    @synchronized(self) {
        [self updateCaret:caret input:input];
        if (!_sampling && !_stopped) {
            _sampling = YES;
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool { [self samplePointer:input]; }
            });
        }
        if (!_sampled) return -1;
        *out = _pointer;
        if (out->input == input) {
            out->keyboard = _keyboard;
            out->caretTop = _caretTop;
            out->caretBottom = _caretBottom;
        }
        if (!_pointer.visible || known == _pointer.shape || !_cursorPNG || _cursorPNG.length > cap)
            return 0;
        memcpy(bytes, _cursorPNG.bytes, _cursorPNG.length);
        return (int)_cursorPNG.length;
    }
}

- (void)releaseDrag {
    if (_dragging) {
        _dragging = NO;
        CGEventRef up =
            CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, _lastPoint, kCGMouseButtonLeft);
        if (up) {
            CGEventPost(kCGHIDEventTap, up);
            CFRelease(up);
        }
    }
}
- (void)sent:(uint32_t)bytes {
    visionComplete(&_vision, bytes, _mse);
}
- (void)stop {
    @synchronized(self) {
        _stopped = YES;
        CVPixelBufferRelease(_latest);
        _latest = NULL;
    }
    visionClose(&_vision);
    [self releaseDrag];
    [_stream stopCaptureWithCompletionHandler:nil];
    _stream = nil;
    [self.mirror restore];
    self.mirror = nil;
    self.virtualScreen = nil;
    if (_encoder) {
        VTCompressionSessionInvalidate(_encoder);
        CFRelease(_encoder);
        _encoder = NULL;
    }
}
@end

int motif_desktop_pointer(void *ctx, MotifPointer *out, uint32_t input, uint32_t known, bool caret,
                          uint8_t *bytes, size_t cap) {
    return [(__bridge MotifDesktop *)ctx pointer:out input:input known:known caret:caret bytes:bytes capacity:cap];
}

static void *openDesktop(uint32_t display, unsigned width, unsigned height, bool retina,
                         unsigned fps, MotifEncoder encoder, NSArray<NSNumber *> *sinks, void *previous) {
    @autoreleasepool {
        if (@available(macOS 12.3, *)) {
            if (!CGPreflightScreenCaptureAccess() || (display && !CGDisplayIsActive(display)))
                return NULL;
            MotifDesktop *d = [MotifDesktop new];
            d.fps = (int)fps;
            d.encoderMode = encoder;
            if (!display) {
                if (sinks) {
                    d.mirror = [[MotifMirror alloc] initWithSinks:sinks];
                    if (!d.mirror) return NULL;
                }
                MotifDesktop *old = (__bridge MotifDesktop *)previous;
                MotifDisplay *screen = old.virtualScreen;
                if (old) {
                    [old stop];
                    // A command-line host without AppKit's display notifications
                    // may not see the changed mode. Recreate only as a fallback.
                    if (!screen || !setVirtualMode(screen, width, height, retina, fps))
                        screen = makeVirtual(width, height, retina, fps);
                } else {
                    screen = makeVirtual(width, height, retina, fps);
                }
                if (!screen || !screen.displayID || CGDisplayIsInMirrorSet(screen.displayID))
                    return NULL;
                if (d.mirror && ![d.mirror attach:screen.displayID width:width height:height retina:retina])
                    return NULL;
                d.virtualScreen = screen;
                d.requested = CGSizeMake(width, height);
                display = screen.displayID;
            }
            [d start:display];
            return (__bridge_retained void *)d;
        }
        return NULL;
    }
}
void *motif_desktop_open(uint32_t display, unsigned width, unsigned height, bool retina,
                         unsigned fps, MotifEncoder encoder, bool mirror, void *previous) {
    if (mirror && (display || previous)) return NULL;
    NSArray *sinks = mirror ? mirrorDisplays() : nil;
    if (mirror && !sinks.count) return NULL;
    return openDesktop(display, width, height, retina, fps, encoder, sinks, previous);
}
int motif_desktop_poll(void *ctx, uint8_t *dst, size_t cap, int rate) {
    @autoreleasepool {
        return [(__bridge MotifDesktop *)ctx poll:dst capacity:cap rate:rate];
    }
}
void motif_desktop_sent(void *ctx, uint32_t bytes) {
    [(__bridge MotifDesktop *)ctx sent:bytes];
}
void motif_desktop_release_drag(void *ctx) {
    [(__bridge MotifDesktop *)ctx releaseDrag];
}
void motif_desktop_close(void *ctx) {
    @autoreleasepool {
        [(__bridge_transfer MotifDesktop *)ctx stop];
    }
}

static void post(CGEventRef event) {
    if (event) {
        CGEventPost(kCGHIDEventTap, event);
        CFRelease(event);
    }
}

static void mouse(CGEventType type, CGPoint p, CGMouseButton button, int clicks) {
    CGEventRef event = CGEventCreateMouseEvent(NULL, type, p, button);
    if (!event)
        return;
    CGEventSetIntegerValueField(event, kCGMouseEventClickState, clicks);
    post(event);
}

bool motif_desktop_input(void *context, int action, double x, double y, int delta, int horizontal,
                         const uint16_t *text, size_t count) {
    MotifDesktop *host = (__bridge MotifDesktop *)context;
    if (!AXIsProcessTrusted() || !CGDisplayIsActive(host.displayID))
        return false;
    CGRect b = CGDisplayBounds(host.displayID);
    CGPoint p = CGPointMake(b.origin.x + x * (b.size.width - 1), b.origin.y + y * (b.size.height - 1));
    if (action == 9 || action == 10) {
        if (host.dragging) {
            host.lastPoint = p;
            if (action == 10)
                [host releaseDrag];
            else
                mouse(kCGEventLeftMouseDragged, p, kCGMouseButtonLeft, 1);
        }
        return true;
    }
    if (action == 1 || action == 2 || (action >= 6 && action <= 8)) {
        [host releaseDrag];
        mouse(kCGEventMouseMoved, p, kCGMouseButtonLeft, 0);
        CFTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        BOOL twice = action == 1 && now - host.lastTap < 0.4 &&
                     hypot(p.x - host.lastPoint.x, p.y - host.lastPoint.y) < 8;
        host.keyboardTap = action == 1 ? now : 0;
        host.lastTap = (action == 1 && !twice) ? now : 0;
        host.lastPoint = p;
        switch (action) {
        case 1:
            mouse(kCGEventLeftMouseDown, p, kCGMouseButtonLeft, twice ? 2 : 1);
            mouse(kCGEventLeftMouseUp, p, kCGMouseButtonLeft, twice ? 2 : 1);
            break;
        case 2:
            post(CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, delta, horizontal));
            break;
        case 7:
            mouse(kCGEventRightMouseDown, p, kCGMouseButtonRight, 1);
            mouse(kCGEventRightMouseUp, p, kCGMouseButtonRight, 1);
            break;
        case 8:
            host.dragging = YES;
            mouse(kCGEventLeftMouseDown, p, kCGMouseButtonLeft, 1);
            break;
        }
        return true;
    }
    CGKeyCode key = action == 4 ? 36 : action == 5 ? 51 : action == 11 ? (delta & 255) : 0;
    CGEventFlags flags = 0;
    if (action == 11) {
        if (delta & 256) flags |= kCGEventFlagMaskCommand;
        if (delta & 512) flags |= kCGEventFlagMaskShift;
        if (delta & 1024) flags |= kCGEventFlagMaskAlternate;
        if (delta & 2048) flags |= kCGEventFlagMaskControl;
    }
    for (int down = 1; down >= 0; down--) {
        CGEventRef event = CGEventCreateKeyboardEvent(NULL, key, down);
        if (!event)
            return false;
        CGEventSetFlags(event, flags);
        if (action == 3)
            CGEventKeyboardSetUnicodeString(event, count, text);
        post(event);
    }
    return true;
}
