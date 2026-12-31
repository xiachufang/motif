// VideoToolbox adapter for the vendored TailVision controller. Only the Rust
// video writer touches this state. Capture and VT callbacks publish data only.
#import <VideoToolbox/VideoToolbox.h>
#include "desktop/tailvision/include/tailvision.h"
#include <time.h>

static uint64_t visionNow(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }

// A successful property write alone does not mean the encoder honors quality.
// Test identical forced sync pictures once in a disposable hardware session.
static uint32_t probePicture(VTCompressionSessionRef enc, CVPixelBufferRef pixel, int index) {
    if (VTSessionSetProperty(enc, kVTCompressionPropertyKey_Quality,
                             (__bridge CFNumberRef)(index ? @0.85 : @0.15)))
        return 0;
    NSDictionary *options = @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES};
    __block uint32_t bytes = 0;
    if (VTCompressionSessionEncodeFrameWithOutputHandler(
            enc, pixel, CMTimeMake(index, 30), kCMTimeInvalid, (__bridge CFDictionaryRef)options, NULL,
            ^(OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
              if (!status && !(flags & kVTEncodeInfo_FrameDropped) && sample)
                  bytes = (uint32_t)CMSampleBufferGetTotalSampleSize(sample);
            }) ||
        VTCompressionSessionCompleteFrames(enc, kCMTimeInvalid))
        return 0;
    return bytes;
}

static tailvision_control visionControl(NSDictionary *spec) {
    static dispatch_once_t once;
    static tailvision_control mode = TAILVISION_BITRATE;
    dispatch_once(&once, ^{
      VTCompressionSessionRef probe = NULL;
      if (VTCompressionSessionCreate(NULL, 512, 512, kCMVideoCodecType_HEVC, (__bridge CFDictionaryRef)spec,
                                     NULL, NULL, NULL, NULL, &probe))
          return;
      VTSessionSetProperty(probe, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
      VTSessionSetProperty(probe, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
      CVPixelBufferRef pixel = NULL;
      NSDictionary *attrs = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{}};
      if (!CVPixelBufferCreate(NULL, 512, 512, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                               (__bridge CFDictionaryRef)attrs, &pixel)) {
          if (!CVPixelBufferLockBaseAddress(pixel, 0)) {
              uint8_t *luma = CVPixelBufferGetBaseAddressOfPlane(pixel, 0);
              size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0);
              for (unsigned y = 0; y < 512; y++)
                  for (unsigned x = 0; x < 512; x++)
                      luma[y * pitch + x] = 16 + ((x * y + 3 * x) % 220);
              memset(CVPixelBufferGetBaseAddressOfPlane(pixel, 1), 128,
                     CVPixelBufferGetBytesPerRowOfPlane(pixel, 1) * 256);
              CVPixelBufferUnlockBaseAddress(pixel, 0);
              uint32_t low = probePicture(probe, pixel, 0);
              uint32_t high = probePicture(probe, pixel, 1);
              mode = tailvision_select_control(true, low, high);
          }
          CVPixelBufferRelease(pixel);
      }
      VTCompressionSessionInvalidate(probe);
      CFRelease(probe);
    });
    return mode;
}

typedef struct {
    tailvision_session *session;
    tailvision_analyzer *analyzer;
    tailvision_ticket ticket;
    tailvision_control mode;
    bool constantRate;
    uint32_t fallbackRate;
} MotifVision;

static void visionComplete(MotifVision *v, uint32_t bytes, double mse) {
    if (!v->ticket.sequence)
        return;
    tailvision_result result = {.time_ns = visionNow(), .sent = bytes > 0, .bytes = bytes};
    if (isfinite(mse) && mse >= 0) {
        result.has_error = true;
        result.rms_error = sqrt(mse);
    }
    tailvision_complete(v->session, v->ticket, &result);
    v->ticket = (tailvision_ticket){0};
}

static void visionClose(MotifVision *v) {
    visionComplete(v, 0, -1);
    tailvision_destroy(v->session);
    tailvision_analyzer_destroy(v->analyzer);
    *v = (MotifVision){0};
}

static tailvision_content visionContent(MotifVision *v, CVPixelBufferRef pixel) {
    if (!v->analyzer ||
        CVPixelBufferGetPixelFormatType(pixel) != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly))
        return (tailvision_content){0};
    size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0);
    uint32_t height = (uint32_t)CVPixelBufferGetHeightOfPlane(pixel, 0);
    tailvision_content c =
        tailvision_analyze(v->analyzer, CVPixelBufferGetBaseAddressOfPlane(pixel, 0), pitch * height, pitch,
                           (uint32_t)CVPixelBufferGetWidth(pixel), height, 1);
    CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    return c;
}

static OSStatus visionWrite(MotifVision *v, VTCompressionSessionRef enc, tailvision_setting value) {
    if (v->mode == TAILVISION_QUALITY)
        return VTSessionSetProperty(enc, kVTCompressionPropertyKey_Quality,
                                    (__bridge CFNumberRef) @(value.quality));
    CFStringRef key = kVTCompressionPropertyKey_AverageBitRate;
    if (@available(macOS 13.0, *)) {
        if (v->constantRate)
            key = kVTCompressionPropertyKey_ConstantBitRate;
    }
    return VTSessionSetProperty(enc, key, (__bridge CFNumberRef) @(value.bits_per_second));
}

static void visionInit(MotifVision *v, VTCompressionSessionRef enc, tailvision_config config) {
    while (v->mode != TAILVISION_NONE) {
        config.control = v->mode;
        v->session = tailvision_create(&config);
        if (!v->session)
            break;
        v->constantRate = v->mode == TAILVISION_BITRATE;
        tailvision_setting initial = tailvision_current(v->session);
        if (!visionWrite(v, enc, initial))
            break;
        if (v->constantRate) {
            v->constantRate = false;
            if (!visionWrite(v, enc, initial))
                break;
        }
        tailvision_destroy(v->session);
        v->session = NULL;
        v->mode = v->mode == TAILVISION_QUALITY ? TAILVISION_BITRATE : TAILVISION_NONE;
    }
    if (v->session)
        v->analyzer = tailvision_analyzer_create();
}

// Return zero only for an optional refinement. A real update must always
// enter the encoder, even when the controller cannot allocate its state.
static int visionPrepare(MotifVision *v, VTCompressionSessionRef enc, CVPixelBufferRef pixel, uint32_t rate,
                         uint16_t fps, uint64_t source, uint64_t now, bool refresh) {
    bool first = !v->session;
    if (first && v->mode != TAILVISION_NONE) {
        visionInit(v, enc,
                   (tailvision_config){.stream_id = now,
                                       .width = (uint32_t)CVPixelBufferGetWidth(pixel),
                                       .height = (uint32_t)CVPixelBufferGetHeight(pixel),
                                       .bits_per_second = rate,
                                       .fps = fps});
    }
    if (!v->session) {
        v->mode = TAILVISION_NONE;
        if (v->fallbackRate != rate && VTSessionSetProperty(enc, kVTCompressionPropertyKey_AverageBitRate,
                                                            (__bridge CFNumberRef) @(rate)))
            return -2;
        v->fallbackRate = rate;
        return 1;
    }
    tailvision_frame frame = {.time_ns = now,
                              .source_ns = source,
                              .bits_per_second = rate,
                              .fps = fps,
                              .refresh = refresh,
                              .keyframe = first};
    if (!refresh)
        frame.content = visionContent(v, pixel);
    tailvision_decision decision;
    if (!tailvision_decide(v->session, &frame, &decision))
        return refresh ? 0 : 1;
    uint64_t start = visionNow();
    bool ok = !decision.needs_write || !visionWrite(v, enc, decision.setting);
    v->ticket = decision.ticket;
    tailvision_submit(v->session, v->ticket, ok, (visionNow() - start) * 1e-9, 0);
    return 1;
}
