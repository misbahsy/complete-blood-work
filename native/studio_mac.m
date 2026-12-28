#include "studio_mac.h"
#include "shell_mac.h"

#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreImage/CIFilterBuiltins.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>
#import <QuartzCore/QuartzCore.h>
#include <stdatomic.h>
#include <sys/mount.h>
#include <sys/stdio.h>

static NSMutableArray<NSData *> *g_results; // Oldest first; used on the main thread only
static NSString *g_last_kind;

// Work runs off the main thread, so results hop back before the app reads them.
static void finish(NSDictionary *result) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    NSString *kind = result[@"kind"];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_results) g_results = [NSMutableArray array];
        // A slow reader only needs the newest of these, so they never pile up.
        if (g_results.count && [kind isEqual:g_last_kind] && ([kind isEqual:@"frame"] || [kind isEqual:@"progress"])) {
            g_results[g_results.count - 1] = json;
            return;
        }
        g_last_kind = kind;
        [g_results addObject:json];
        cbw_shell_send_event(CBW_EV_STUDIO);
    });
}

static void failed(NSString *why) { finish(@{@"kind": @"failed", @"why": why}); }

uint64_t cbw_studio_result_len(void) { return g_results.firstObject.length; }

uint64_t cbw_studio_take_result(uint8_t *out, uint64_t cap) {
    NSData *first = g_results.firstObject;
    if (!first || first.length > cap) return 0;
    [first getBytes:out length:first.length];
    [g_results removeObjectAtIndex:0];
    return first.length;
}

static NSString *text_of(const uint8_t *bytes, uint64_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

static double num(id value, double fallback) {
    return [value isKindOfClass:NSNumber.class] && isfinite([value doubleValue]) ? [value doubleValue] : fallback;
}

static double clampd(double v, double lo, double hi) { return v < lo ? lo : v > hi ? hi : v; }

static id read_json(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
}

static CGColorSpaceRef srgb(void) {
    static CGColorSpaceRef space;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); });
    return space;
}

static CIContext *ci_context(void) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Blending happens on the sRGB values, as the screen itself does it.
        context = [CIContext contextWithMTLDevice:MTLCreateSystemDefaultDevice()
            options:@{kCIContextCacheIntermediates: @NO, kCIContextWorkingColorSpace: (__bridge id)srgb()}];
    });
    return context;
}

static CVPixelBufferPoolRef new_pool(size_t w, size_t h) {
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)@{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey: @(w),
        (id)kCVPixelBufferHeightKey: @(h), (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES}, &pool);
    return pool;
}

static CVPixelBufferRef new_buffer(CVPixelBufferPoolRef pool) {
    CVPixelBufferRef b = NULL;
    if (!pool || CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &b) != kCVReturnSuccess) return NULL;
    CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(b, kCVImageBufferCGColorSpaceKey, srgb(), kCVAttachmentMode_ShouldPropagate);
    return b;
}

#pragma mark - Recording

@interface CBWCursor : NSObject
@property CIImage *image;
@property CGPoint hot;      // Image pixels from the top left
@property double perPoint;  // Image pixels per screen point
@end
@implementation CBWCursor
@end

@interface CBWRec : NSObject
@property NSString *folder;
@property double w, h, scale, seconds;
@property NSURL *screen, *camera;
@property NSArray<NSURL *> *sounds;          // mic, system; the files may be missing
@property NSArray<AVURLAsset *> *soundAssets; // Keeps the tracks below alive
@property NSArray *soundTracks;              // AVAssetTrack or NSNull, in the same order
@property NSData *screenTimes, *cameraTimes; // double seconds of each frame, sorted
@property NSData *peaks;                     // float, one per 10 ms
@property NSArray<CBWCursor *> *cursors;     // By shape number
@end
@implementation CBWRec
@end

static int by_time(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

static AVAssetTrack *first_track(AVAsset *asset, AVMediaType type) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block AVAssetTrack *track = nil;
    [asset loadTracksWithMediaType:type completionHandler:^(NSArray<AVAssetTrack *> *tracks, __unused NSError *error) {
        track = tracks.firstObject;
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return track;
}

static AVURLAsset *asset_at(NSURL *url) {
    return [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
}

// The time of every frame, from the file's own tables where it can, so that an hour opens quickly.
// `end` gets the time the last one ends.
static NSData *frame_times(NSURL *url, double *end) {
    AVURLAsset *asset = asset_at(url);
    AVAssetTrack *track = first_track(asset, AVMediaTypeVideo);
    if (!track) return nil;
    NSMutableData *times = [NSMutableData data];
    __block double last = 0;
    void (^note)(CMTime, CMTime) = ^(CMTime at, CMTime length) {
        if (!CMTIME_IS_NUMERIC(at)) return;
        double t = CMTimeGetSeconds(at);
        if (!(t > -1 && t < 1e6)) return;
        [times appendBytes:&t length:sizeof t];
        last = MAX(last, t + (CMTIME_IS_NUMERIC(length) ? CMTimeGetSeconds(length) : 0));
    };
    AVSampleCursor *cursor = track.canProvideSampleCursors ? [track makeSampleCursorAtFirstSampleInDecodeOrder] : nil;
    if (cursor) {
        do note(cursor.presentationTimeStamp, cursor.currentSampleDuration);
        while ([cursor stepInDecodeOrderByCount:1] == 1);
    } else {
        AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:nil];
        AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:nil];
        out.alwaysCopiesSampleData = NO;
        if (!reader || ![reader canAddOutput:out]) return nil;
        [reader addOutput:out];
        if (![reader startReading]) return nil;
        for (;;) @autoreleasepool {
            CMSampleBufferRef s = [out copyNextSampleBuffer];
            if (!s) break;
            for (CMItemCount i = 0, n = CMSampleBufferGetNumSamples(s); i < n; i++) {
                CMSampleTimingInfo info;
                if (CMSampleBufferGetSampleTimingInfo(s, i, &info) == noErr) note(info.presentationTimeStamp, info.duration);
            }
            CFRelease(s);
        }
    }
    if (!times.length) return nil;
    qsort(times.mutableBytes, times.length / sizeof(double), sizeof(double), by_time);
    if (end) *end = MAX(last, ((const double *)times.bytes)[times.length / sizeof(double) - 1]);
    return times;
}

// PCM of a sound file as floats, two channels side by side, handed over in pieces. Counts and places are in pairs.
// Not mixed down to one channel, which would make everything 3 dB louder.
static void read_samples(NSURL *url, double rate, void (^piece)(const float *samples, size_t count, size_t start)) {
    AVURLAsset *asset = asset_at(url);
    AVAssetTrack *track = first_track(asset, AVMediaTypeAudio);
    AVAssetReader *reader = track ? [AVAssetReader assetReaderWithAsset:asset error:nil] : nil;
    if (!reader) return;
    AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:@{
        AVFormatIDKey: @(kAudioFormatLinearPCM), AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO, AVNumberOfChannelsKey: @2, AVSampleRateKey: @(rate)}];
    out.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:out]) return;
    [reader addOutput:out];
    if (![reader startReading]) return;
    for (;;) @autoreleasepool {
        CMSampleBufferRef s = [out copyNextSampleBuffer];
        if (!s) break;
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(s);
        size_t bytes = block ? CMBlockBufferGetDataLength(block) : 0;
        double t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(s));
        if (bytes && t >= -1 && t < 1e6) {
            NSMutableData *data = [NSMutableData dataWithLength:bytes];
            if (data && CMBlockBufferCopyDataBytes(block, 0, bytes, data.mutableBytes) == noErr)
                piece(data.bytes, bytes / (2 * sizeof(float)), (size_t)llround(MAX(0, t) * rate));
        }
        CFRelease(s);
    }
}

static NSData *sound_peaks(NSArray<NSURL *> *sounds, double seconds) {
    size_t buckets = (size_t)ceil(MIN(seconds, 100000.0) * 100);
    if (!buckets) return [NSData data];
    NSMutableData *peaks = [NSMutableData dataWithLength:buckets * sizeof(float)];
    float *p = peaks.mutableBytes;
    for (NSURL *url in sounds) {
        if (![NSFileManager.defaultManager fileExistsAtPath:url.path]) continue;
        read_samples(url, 8000, ^(const float *s, size_t n, size_t start) {
            for (size_t i = 0; i < n; i++) {
                size_t b = (start + i) / 80;
                float v = MAX(fabsf(s[i * 2]), fabsf(s[i * 2 + 1]));
                if (b < buckets && v > p[b]) p[b] = MIN(v, 1.0f);
            }
        });
    }
    return peaks;
}

#pragma mark - Pointer pictures

static CGContextRef new_bitmap(size_t w, size_t h) {
    return CGBitmapContextCreate(NULL, w, h, 8, 0, srgb(), (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
}

// The system's vector pointer with its own hot spot and shadow.
static CBWCursor *vector_cursor(NSString *name) {
    NSString *dir = [@"/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/Resources/cursors"
        stringByAppendingPathComponent:name];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[dir stringByAppendingPathComponent:@"info.plist"]];
    CGPDFDocumentRef pdf = CGPDFDocumentCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"cursor.pdf"]]);
    CGPDFPageRef page = pdf ? CGPDFDocumentGetPage(pdf, 1) : NULL;
    CBWCursor *c = nil;
    if (info && page) {
        CGRect box = CGPDFPageGetBoxRect(page, kCGPDFMediaBox);
        double k = 10, pad = 4; // Points of room for the shadow
        CGContextRef g = new_bitmap((size_t)((box.size.width + pad * 2) * k), (size_t)((box.size.height + pad * 2) * k));
        NSArray *color = info[@"shadowcolor"];
        if (color.count == 4 && [color[3] doubleValue] > 0) {
            CGColorRef shade = CGColorCreate(srgb(), (CGFloat[]){0, 0, 0, [color[3] doubleValue]});
            CGContextSetShadowWithColor(g, CGSizeMake([info[@"shadowoffsetx"] doubleValue] * k, [info[@"shadowoffsety"] doubleValue] * k),
                                        [info[@"blur"] doubleValue] * k, shade);
            CGColorRelease(shade);
        }
        CGContextBeginTransparencyLayer(g, NULL);
        CGContextScaleCTM(g, k, k);
        CGContextTranslateCTM(g, pad - box.origin.x, pad - box.origin.y);
        CGContextDrawPDFPage(g, page);
        CGContextEndTransparencyLayer(g);
        CGImageRef image = CGBitmapContextCreateImage(g);
        c = [CBWCursor new];
        c.image = [CIImage imageWithCGImage:image];
        c.hot = CGPointMake(([info[@"hotx"] doubleValue] + pad) * k, ([info[@"hoty"] doubleValue] + pad) * k);
        c.perPoint = k;
        CGImageRelease(image);
        CGContextRelease(g);
    }
    CGPDFDocumentRelease(pdf);
    return c;
}

static CBWCursor *system_cursor(NSCursor *cursor) {
    NSSize size = cursor.image.size;
    NSRect r = NSMakeRect(0, 0, size.width * 10, size.height * 10);
    CGImageRef image = [cursor.image CGImageForProposedRect:&r context:nil hints:nil];
    CBWCursor *c = [CBWCursor new];
    if (!image || size.width <= 0) return c;
    c.image = [CIImage imageWithCGImage:image];
    c.perPoint = CGImageGetWidth(image) / size.width;
    c.hot = CGPointMake(cursor.hotSpot.x * c.perPoint, cursor.hotSpot.y * c.perPoint);
    return c;
}

// NSCursor belongs to the main thread.
static NSArray<CBWCursor *> *cursors(void) {
    static NSArray *all;
    if (all) return all;
    [NSApplication sharedApplication];
    all = @[system_cursor(NSCursor.arrowCursor), system_cursor(NSCursor.IBeamCursor),
            vector_cursor(@"pointinghand") ?: system_cursor(NSCursor.pointingHandCursor),
            vector_cursor(@"cross") ?: system_cursor(NSCursor.crosshairCursor),
            vector_cursor(@"resizeleftright") ?: system_cursor(NSCursor.resizeLeftRightCursor),
            vector_cursor(@"resizeupdown") ?: system_cursor(NSCursor.resizeUpDownCursor),
            vector_cursor(@"openhand") ?: system_cursor(NSCursor.openHandCursor)];
    return all;
}

#pragma mark - Look

@interface CBWDoc : NSObject
@property size_t w, h;
@property double fps, pad, corner, shadow, mic, system;
@property uint32_t back0, back1, click;
@property NSString *wallpaper;
@property CGRect crop;
@property BOOL mirror;
@property NSArray<NSArray<NSNumber *> *> *cuts;
@property NSData *rows;
@property NSUInteger count;
@property NSArray<NSDictionary *> *captions; // Checked: in order, each with from, to and text
@property double captionSize;
@property BOOL captionTop, captionBack;
@end
@implementation CBWDoc
@end

static CBWDoc *parse_doc(NSData *json, const float *frames, uint64_t floats) {
    NSDictionary *d = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
    if (![d isKindOfClass:NSDictionary.class] || !frames || !floats || floats % CBW_STUDIO_ROW || floats > 100000000) return nil;
    CBWDoc *doc = [CBWDoc new];
    double w = num(d[@"w"], 0), h = num(d[@"h"], 0);
    doc.fps = num(d[@"fps"], 0);
    if (w < 16 || h < 16 || w > 8192 || h > 8192 || (long)w % 2 || (long)h % 2 || doc.fps < 1 || doc.fps > 240) return nil;
    doc.w = (size_t)w;
    doc.h = (size_t)h;
    NSArray *back = d[@"back"], *crop = d[@"crop"], *cuts = d[@"cuts"];
    if (![back isKindOfClass:NSArray.class] || back.count != 2 || ![cuts isKindOfClass:NSArray.class]) return nil;
    doc.back0 = (uint32_t)clampd(num(back[0], 0), 0, 0xffffff);
    doc.back1 = (uint32_t)clampd(num(back[1], 0), 0, 0xffffff);
    doc.click = (uint32_t)clampd(num(d[@"click_color"], 0xffffff), 0, 0xffffff);
    doc.wallpaper = [d[@"wallpaper"] isKindOfClass:NSString.class] ? d[@"wallpaper"] : @"";
    doc.pad = clampd(num(d[@"pad"], 0), 0, 0.3);
    doc.corner = clampd(num(d[@"corner"], 0), 0, 0.1);
    doc.shadow = clampd(num(d[@"shadow"], 0), 0, 1);
    doc.mirror = [d[@"mirror_camera"] isKindOfClass:NSNumber.class] && [d[@"mirror_camera"] boolValue];
    doc.mic = clampd(num(d[@"mic"], 1), 0, 2);
    doc.system = clampd(num(d[@"system"], 1), 0, 2);
    doc.crop = CGRectMake(0, 0, 1, 1);
    if ([crop isKindOfClass:NSArray.class] && crop.count == 4) {
        double x = clampd(num(crop[0], 0), 0, 0.99), y = clampd(num(crop[1], 0), 0, 0.99);
        doc.crop = CGRectMake(x, y, clampd(num(crop[2], 1), 0.01, 1 - x), clampd(num(crop[3], 1), 0.01, 1 - y));
    }
    double previous = 0;
    for (NSArray *cut in cuts) {
        if (![cut isKindOfClass:NSArray.class] || cut.count != 2) return nil;
        double from = num(cut[0], -1), to = num(cut[1], -1);
        if (from < previous - 1e-6 || to <= from || to > 1e6) return nil;
        previous = to;
    }
    doc.cuts = cuts;
    NSArray *captions = d[@"captions"] ?: @[];
    if (![captions isKindOfClass:NSArray.class]) return nil;
    previous = -1e9;
    for (NSDictionary *c in captions) {
        if (![c isKindOfClass:NSDictionary.class] || ![c[@"text"] isKindOfClass:NSString.class] || [c[@"text"] length] > 2000) return nil;
        double from = num(c[@"from"], NAN), to = num(c[@"to"], NAN);
        if (!(from >= previous && to > from)) return nil;
        previous = from;
    }
    doc.captions = captions;
    doc.captionSize = clampd(num(d[@"caption_size"], 0.046), 0.02, 0.1);
    doc.captionTop = [d[@"caption_top"] isKindOfClass:NSNumber.class] && [d[@"caption_top"] boolValue];
    doc.captionBack = ![d[@"caption_back"] isKindOfClass:NSNumber.class] || [d[@"caption_back"] boolValue];
    for (uint64_t i = 0; i < floats; i++) if (!isfinite(frames[i])) return nil;
    doc.rows = [NSData dataWithBytes:frames length:floats * sizeof(float)];
    doc.count = floats / CBW_STUDIO_ROW;
    return doc;
}

static const float *row_at(CBWDoc *doc, NSUInteger i) {
    return (const float *)doc.rows.bytes + MIN(i, doc.count - 1) * CBW_STUDIO_ROW;
}

#pragma mark - Reading video

// Gives the last frame at or before a time, reading on where it can and seeking where it must.
@interface CBWVideo : NSObject
- (instancetype)initWithURL:(NSURL *)url times:(NSData *)times;
- (CVPixelBufferRef)frameAt:(double)t; // Valid until the next call
@end

@implementation CBWVideo {
    AVURLAsset *_asset;
    AVAssetTrack *_track;
    NSData *_times;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_out;
    CVPixelBufferRef _frame;
    NSUInteger _index;
}

- (instancetype)initWithURL:(NSURL *)url times:(NSData *)times {
    if (!(self = [super init]) || !times.length) return nil;
    _asset = asset_at(url);
    _track = first_track(_asset, AVMediaTypeVideo);
    _times = times;
    return _track ? self : nil;
}

- (void)dealloc {
    [_reader cancelReading];
    CVPixelBufferRelease(_frame);
}

- (BOOL)startAt:(double)t {
    [_reader cancelReading];
    _reader = [AVAssetReader assetReaderWithAsset:_asset error:nil];
    if (!_reader) return NO;
    _reader.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(t, 600000), kCMTimePositiveInfinity);
    _out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:_track outputSettings:@{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES}];
    _out.alwaysCopiesSampleData = NO;
    if (![_reader canAddOutput:_out]) return NO;
    [_reader addOutput:_out];
    return [_reader startReading];
}

- (CVPixelBufferRef)frameAt:(double)t {
    const double *times = _times.bytes;
    NSUInteger lo = 0, hi = _times.length / sizeof(double);
    while (hi - lo > 1) { // Last frame at or before t; the first one before that
        NSUInteger mid = (lo + hi) / 2;
        if (times[mid] <= t + 0.0005) lo = mid;
        else hi = mid;
    }
    if (_frame && lo == _index) return _frame;
    BOOL seek = !_frame || lo < _index || lo > _index + 90 || _reader.status != AVAssetReaderStatusReading;
    if (seek && ![self startAt:times[lo]]) return _frame;
    for (int tries = 0; tries < 400; tries++) {
        CMSampleBufferRef s = [_out copyNextSampleBuffer];
        if (!s) break;
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(s);
        double pts = CMTimeGetSeconds(CMSampleBufferGetOutputPresentationTimeStamp(s));
        if (image) {
            CVPixelBufferRetain(image);
            CVPixelBufferRelease(_frame);
            _frame = image;
        }
        CFRelease(s);
        if (image && pts >= times[lo] - 0.0005) break;
    }
    _index = lo;
    return _frame;
}
@end

#pragma mark - Drawing

static CGPathRef new_card_path(CGRect r, double radius) {
    // Corners that ease into the edges, as macOS draws its windows.
    double k = 1.528665, q = MIN(radius, MIN(r.size.width, r.size.height) / 2 / k);
    if (q < 0.5) return CGPathCreateWithRect(r, NULL);
    double x0 = CGRectGetMinX(r), y0 = CGRectGetMinY(r), x1 = CGRectGetMaxX(r), y1 = CGRectGetMaxY(r);
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, x0 + k * q, y0);
    // One corner in its own frame: u runs back along the edge coming in, v along the edge going out.
    struct { double cx, cy, ux, uy, vx, vy; } corners[4] = {
        {x1, y0, -1, 0, 0, 1}, {x1, y1, 0, -1, -1, 0}, {x0, y1, 1, 0, 0, -1}, {x0, y0, 0, 1, 1, 0}};
    for (int i = 0; i < 4; i++) {
#define AT(u, v) corners[i].cx + (corners[i].ux * (u) + corners[i].vx * (v)) * q, corners[i].cy + (corners[i].uy * (u) + corners[i].vy * (v)) * q
        CGPathAddLineToPoint(p, NULL, AT(k, 0));
        CGPathAddCurveToPoint(p, NULL, AT(1.08849, 0), AT(0.86840, 0), AT(0.63149, 0.07491));
        CGPathAddCurveToPoint(p, NULL, AT(0.37282, 0.16906), AT(0.16906, 0.37282), AT(0.07491, 0.63149));
        CGPathAddCurveToPoint(p, NULL, AT(0, 0.86840), AT(0, 1.08849), AT(0, k));
#undef AT
    }
    CGPathCloseSubpath(p);
    return p;
}

static CIImage *faded(CIImage *image, double alpha) {
    if (alpha >= 1) return image;
    CIFilter<CIColorMatrix> *m = CIFilter.colorMatrixFilter;
    m.inputImage = image;
    m.AVector = [CIVector vectorWithX:0 Y:0 Z:0 W:alpha];
    return m.outputImage;
}

static CIImage *over(CIImage *top, CIImage *bottom) { return [top imageByCompositingOverImage:bottom]; }

static CIImage *moved(CIImage *image, double x, double y) {
    return [image imageByApplyingTransform:CGAffineTransformMakeTranslation(x, y)];
}

static CIImage *masked(CIImage *image, CIImage *mask, CIImage *back) {
    CIFilter<CIBlendWithMask> *f = CIFilter.blendWithAlphaMaskFilter;
    f.inputImage = image;
    f.backgroundImage = back;
    f.maskImage = mask;
    return f.outputImage;
}

static CIColor *ci_color(uint32_t rgb, double alpha) {
    return [CIColor colorWithRed:(rgb >> 16 & 255) / 255.0 green:(rgb >> 8 & 255) / 255.0 blue:(rgb & 255) / 255.0
                           alpha:alpha colorSpace:srgb()];
}

// Scales about the origin with resampling that keeps text sharp in both directions.
static CIImage *resampled(CIImage *image, double sx, double sy) {
    if (sx < 0.98) {
        CIFilter<CILanczosScaleTransform> *f = CIFilter.lanczosScaleTransformFilter;
        f.inputImage = image;
        f.scale = (float)sy;
        f.aspectRatio = (float)(sx / sy);
        return f.outputImage;
    }
    if (sx > 1.02) {
        CIFilter<CIBicubicScaleTransform> *f = CIFilter.bicubicScaleTransformFilter;
        f.inputImage = image;
        f.scale = (float)sy;
        f.aspectRatio = (float)(sx / sy);
        f.parameterB = 0;
        f.parameterC = 0.6f;
        return f.outputImage;
    }
    return [image imageByApplyingTransform:CGAffineTransformMakeScale(sx, sy)];
}

// Where the screen lands: a screen pixel (from the top left) is at origin + pixel * s, in output pixels from the top left.
typedef struct { double sx, sy, ox, oy; } Mapping;

typedef struct {
    size_t w, h;
    CGRect card; // Output pixels from the top left, on whole pixels
    CGRect crop; // Screen pixels from the top left
    double screenW, screenH, fit;
} Layout;

static Layout layout_of(CBWDoc *doc, double screenW, double screenH, size_t w, size_t h) {
    Layout l = {.w = w, .h = h, .screenW = screenW, .screenH = screenH};
    l.crop = CGRectMake(doc.crop.origin.x * screenW, doc.crop.origin.y * screenH, doc.crop.size.width * screenW, doc.crop.size.height * screenH);
    double pad = doc.pad * MIN(w, h), aw = w - 2 * pad, ah = h - 2 * pad;
    l.fit = MIN(aw / l.crop.size.width, ah / l.crop.size.height);
    double cw = MAX(2, round(l.crop.size.width * l.fit)), ch = MAX(2, round(l.crop.size.height * l.fit));
    l.card = CGRectMake(round((w - cw) / 2), round((h - ch) / 2), cw, ch);
    return l;
}

static Mapping mapping_for(Layout l, const float *row) {
    double z = clampd(row[1], 1, 20);
    double vw = l.crop.size.width / z, vh = l.crop.size.height / z;
    double cx = clampd(row[2] * l.screenW, CGRectGetMinX(l.crop) + vw / 2, CGRectGetMaxX(l.crop) - vw / 2);
    double cy = clampd(row[3] * l.screenH, CGRectGetMinY(l.crop) + vh / 2, CGRectGetMaxY(l.crop) - vh / 2);
    Mapping m = {.sx = l.card.size.width / vw, .sy = l.card.size.height / vh};
    m.ox = l.card.origin.x - (cx - vw / 2) * m.sx;
    m.oy = l.card.origin.y - (cy - vh / 2) * m.sy;
    return m;
}

// The screen placed by one mapping, filling the card and nothing else.
static CIImage *content(CIImage *screen, Layout l, Mapping m, BOOL cheap) {
    // The part that shows, plus room for the resampling filter. Only the crop can be read, so nothing outside it leaks in.
    CGRect seen = CGRectMake((l.card.origin.x - m.ox) / m.sx - 4, (l.card.origin.y - m.oy) / m.sy - 4,
                             l.card.size.width / m.sx + 8, l.card.size.height / m.sy + 8);
    seen = CGRectIntersection(CGRectIntegral(seen), CGRectIntegral(l.crop));
    CGRect ci = CGRectMake(seen.origin.x, l.screenH - CGRectGetMaxY(seen), seen.size.width, seen.size.height);
    CIImage *part = moved([[screen imageByCroppingToRect:ci] imageByClampingToExtent], -ci.origin.x, -ci.origin.y);
    part = cheap ? [part imageByApplyingTransform:CGAffineTransformMakeScale(m.sx, m.sy)] : resampled(part, m.sx, m.sy);
    return moved(part, m.ox + seen.origin.x * m.sx, l.h - (m.oy + CGRectGetMaxY(seen) * m.sy));
}

// The card while the camera moves: the average along the way between the neighbouring rows. Nil when it hardly moves.
static CIImage *blurred(CIImage *screen, Layout l, CBWDoc *doc, NSUInteger index, double blur) {
    Mapping m = mapping_for(l, row_at(doc, index));
    Mapping a = mapping_for(l, row_at(doc, index ? index - 1 : 0)), b = mapping_for(l, row_at(doc, index + 1));
    double k = blur * 0.5, travel = 0;
    for (int corner = 0; corner < 2; corner++) {
        double px = (l.card.origin.x + corner * l.card.size.width - m.ox) / m.sx;
        double py = (l.card.origin.y + corner * l.card.size.height - m.oy) / m.sy;
        travel = MAX(travel, hypot(b.ox + px * b.sx - a.ox - px * a.sx, b.oy + py * b.sy - a.oy - py * a.sy) * k);
    }
    if (travel < 2) return nil;
    // Very fast moves are held to a length that still has enough steps to look smooth.
    double most = 0.022 * l.w;
    if (travel > most) {
        k *= most / travel;
        travel = most;
    }
    CGRect card = CGRectMake(l.card.origin.x, l.h - CGRectGetMaxY(l.card), l.card.size.width, l.card.size.height);
    int n = (int)clampd(ceil(travel / 1.6), 4, 24);
    CIImage *sum = nil;
    for (int i = 0; i < n; i++) {
        double t = ((i + 0.5) / n - 0.5) * k;
        Mapping s = {m.sx + (b.sx - a.sx) * t, m.sy + (b.sy - a.sy) * t, m.ox + (b.ox - a.ox) * t, m.oy + (b.oy - a.oy) * t};
        CIImage *part = faded([content(screen, l, s, YES) imageByCroppingToRect:card], 1.0 / n);
        sum = sum ? [part imageByApplyingFilter:@"CIAdditionCompositing" withInputParameters:@{kCIInputBackgroundImageKey: sum}] : part;
    }
    return sum;
}

static CIImage *baked(CIImage *image, size_t w, size_t h) {
    CVPixelBufferPoolRef pool = new_pool(w, h);
    CVPixelBufferRef b = new_buffer(pool);
    CVPixelBufferPoolRelease(pool);
    if (!b) return image;
    [ci_context() render:image toCVPixelBuffer:b bounds:CGRectMake(0, 0, w, h) colorSpace:srgb()];
    CIImage *result = [CIImage imageWithCVPixelBuffer:b options:@{kCIImageColorSpace: (__bridge id)srgb()}];
    CVPixelBufferRelease(b);
    return result;
}

static CIImage *ring_image(uint32_t color) {
    CGContextRef g = new_bitmap(256, 256);
    CGColorRef c = CGColorCreate(srgb(), (CGFloat[]){(color >> 16 & 255) / 255.0, (color >> 8 & 255) / 255.0, (color & 255) / 255.0, 1});
    CGColorRef fill = CGColorCreateCopyWithAlpha(c, 0.22);
    CGRect r = CGRectMake(28, 28, 200, 200);
    CGContextSetFillColorWithColor(g, fill);
    CGContextFillEllipseInRect(g, r);
    CGContextSetShadowWithColor(g, CGSizeZero, 14, c);
    CGContextSetStrokeColorWithColor(g, c);
    CGContextSetLineWidth(g, 14);
    CGContextStrokeEllipseInRect(g, r);
    CGImageRef image = CGBitmapContextCreateImage(g);
    CIImage *ring = [CIImage imageWithCGImage:image];
    CGImageRelease(image);
    CGContextRelease(g);
    CGColorRelease(fill);
    CGColorRelease(c);
    return ring;
}

#pragma mark - Captions

// The text of the caption that covers a moment of the recording, or nil.
static NSString *caption_at(CBWDoc *doc, double t) {
    NSUInteger lo = 0, hi = doc.captions.count;
    while (lo < hi) { // The first one that starts after t
        NSUInteger mid = (lo + hi) / 2;
        if ([doc.captions[mid][@"from"] doubleValue] <= t + 1e-4) lo = mid + 1;
        else hi = mid;
    }
    NSDictionary *c = lo ? doc.captions[lo - 1] : nil;
    return c && t < [c[@"to"] doubleValue] ? c[@"text"] : nil;
}

// The text broken into lines no wider than `width`.
static NSArray *caption_break(NSAttributedString *text, double width) {
    CTTypesetterRef setter = CTTypesetterCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    NSMutableArray *lines = [NSMutableArray array];
    for (CFIndex at = 0; at < (CFIndex)text.length && lines.count < 40;) {
        CFIndex n = CTTypesetterSuggestLineBreak(setter, at, width);
        if (n < 1) break;
        CTLineRef line = CTTypesetterCreateLine(setter, CFRangeMake(at, n));
        [lines addObject:CFBridgingRelease(line)];
        at += n;
    }
    CFRelease(setter);
    return lines;
}

static double line_width(id line) {
    CTLineRef l = (__bridge CTLineRef)line;
    return CTLineGetTypographicBounds(l, NULL, NULL, NULL) - CTLineGetTrailingWhitespaceWidth(l);
}

typedef struct { double font, width, height; } CaptionBox;

// Lays a caption out at the size of the film, so that its lines break the same however large it is drawn.
static NSArray *caption_layout(NSString *words, double font, double widest, CaptionBox *box) {
    NSArray *lines = nil;
    NSAttributedString *text = nil;
    for (;; font *= 0.9) {
        text = [[NSAttributedString alloc] initWithString:words attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:font weight:NSFontWeightSemibold],
            (__bridge NSString *)kCTForegroundColorFromContextAttributeName: @YES}];
        lines = caption_break(text, widest - font);
        if (lines.count <= 3 || font < 8) break;
    }
    // Two or three lines of about one length read better than a full one and a stub.
    if (lines.count > 1) {
        double low = 0, high = widest - font;
        for (int i = 0; i < 12; i++) {
            double mid = (low + high) / 2;
            if (caption_break(text, mid).count > lines.count) low = mid;
            else high = mid;
        }
        lines = caption_break(text, high);
    }
    double wide = 0;
    for (id line in lines) wide = MAX(wide, line_width(line));
    *box = (CaptionBox){font, ceil(wide + font), ceil(lines.count * font * 1.28 + font * 0.4)};
    return lines;
}

// Where the caption goes, in film pixels from the top left, keeping clear of the camera when there is room to.
static NSArray *caption_place(CBWDoc *doc, NSString *words, CGRect camera, CaptionBox *box, CGPoint *at) {
    double W = doc.w, H = doc.h, unit = MIN(W, H), margin = 0.045 * unit, gap = 0.02 * unit;
    double font = doc.captionSize * unit;
    NSArray *lines = caption_layout(words, font, W - 2 * margin, box);
    *at = CGPointMake(round((W - box->width) / 2), round(doc.captionTop ? margin : H - margin - box->height));
    if (CGRectIsEmpty(camera)) return lines;
    CGRect keep = CGRectInset(camera, -gap, -gap);
    if (!CGRectIntersectsRect(keep, CGRectMake(at->x, at->y, box->width, box->height))) return lines;
    BOOL left = CGRectGetMidX(camera) < W / 2;
    double from = left ? CGRectGetMaxX(keep) : margin, to = left ? W - margin : CGRectGetMinX(keep);
    if (to - from >= 0.5 * W) { // Beside it, moved no further than needed
        lines = caption_layout(words, font, to - from, box);
        at->x = round(clampd((W - box->width) / 2, from, MAX(from, to - box->width)));
        at->y = round(doc.captionTop ? margin : H - margin - box->height);
    } else { // Above or below it
        double y = doc.captionTop ? CGRectGetMaxY(keep) : CGRectGetMinY(keep) - box->height;
        if (y >= 0 && y + box->height <= H) at->y = round(y);
    }
    return lines;
}

// The caption drawn once at the size it is shown, into memory the graphics processor reads directly.
static CIImage *caption_image(CBWDoc *doc, NSString *words, CGRect camera, size_t w, size_t h) {
    CaptionBox box;
    CGPoint at;
    NSArray *lines = caption_place(doc, words, camera, &box, &at);
    if (!lines.count) return nil;
    double k = (double)w / doc.w, edge = ceil(box.font * 0.3 * k); // Room for the outline
    size_t pw = (size_t)ceil(box.width * k + 2 * edge), ph = (size_t)ceil(box.height * k + 2 * edge);
    CVPixelBufferRef b = NULL;
    CVPixelBufferCreate(NULL, pw, ph, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)@{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES}, &b);
    if (!b) return nil;
    CVPixelBufferLockBaseAddress(b, 0);
    CGContextRef g = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(b), pw, ph, 8, CVPixelBufferGetBytesPerRow(b), srgb(),
                                           (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    if (g) {
        CGContextClearRect(g, CGRectMake(0, 0, pw, ph));
        CGContextSetShouldSmoothFonts(g, false);
        CGContextTranslateCTM(g, edge, ph - edge - box.height * k);
        CGContextScaleCTM(g, k, k);
        if (doc.captionBack) {
            CGPathRef path = CGPathCreateWithRoundedRect(CGRectMake(0, 0, box.width, box.height),
                MIN(box.font * 0.3, box.height / 2), MIN(box.font * 0.3, box.height / 2), NULL);
            CGContextSetRGBFillColor(g, 0.05, 0.05, 0.06, 0.74);
            CGContextAddPath(g, path);
            CGContextFillPath(g);
            CGPathRelease(path);
        }
        // Outline first, all lines, so that it never covers the letters of the line above.
        for (int pass = doc.captionBack ? 1 : 0; pass < 2; pass++) {
            CGContextSetTextDrawingMode(g, pass ? kCGTextFill : kCGTextStroke);
            CGContextSetRGBStrokeColor(g, 0, 0, 0, 0.9);
            CGContextSetRGBFillColor(g, 1, 1, 1, 1);
            CGContextSetLineWidth(g, box.font * 0.16);
            CGContextSetLineJoin(g, kCGLineJoinRound);
            double y = box.height - box.font * 0.2 - box.font;
            for (id line in lines) {
                CGContextSetTextPosition(g, (box.width - line_width(line)) / 2, y);
                CTLineDraw((__bridge CTLineRef)line, g);
                y -= box.font * 1.28;
            }
        }
        CGContextRelease(g);
    }
    CVPixelBufferUnlockBaseAddress(b, 0);
    CIImage *image = [CIImage imageWithCVPixelBuffer:b options:@{kCIImageColorSpace: (__bridge id)srgb()}];
    CVPixelBufferRelease(b);
    return moved(image, round(at.x * k) - edge, (double)h - round(at.y * k) - (ph - edge));
}

// The one place a picture is put together, for the still preview, playback and export alike.
// It keeps the layers that do not change from frame to frame, so each user has its own.
@interface CBWPainter : NSObject
- (CIRenderTask *)draw:(CBWDoc *)doc index:(NSUInteger)index rec:(CBWRec *)rec screen:(CVPixelBufferRef)screen
                camera:(CVPixelBufferRef)camera into:(CVPixelBufferRef)out;
@end

@implementation CBWPainter {
    NSString *_key, *_ringKey, *_captionKey;
    CIImage *_back, *_shadowed, *_mask, *_ring, *_caption;
}

// The caption for a row, drawn again only when something about it changes.
- (CIImage *)caption:(CBWDoc *)doc row:(const float *)row w:(size_t)w h:(size_t)h camera:(BOOL)camera {
    NSString *words = caption_at(doc, row[0]);
    if (!words.length) return nil;
    CGRect bubble = CGRectZero; // In film pixels from the top left
    if (camera && row[17] > 0.5 && row[14] > 0.005) {
        double ch = clampd(row[14], 0, 2) * doc.h, cw = ch * clampd(row[15], 0.1, 10);
        bubble = CGRectMake(row[12] * doc.w - cw / 2, row[13] * doc.h - ch / 2, cw, ch);
    }
    NSString *key = [NSString stringWithFormat:@"%zu %zu %zu %zu %f %d %d %@ %@", w, h, doc.w, doc.h, doc.captionSize,
                     doc.captionTop, doc.captionBack, NSStringFromRect(bubble), words];
    if (![key isEqual:_captionKey]) {
        _captionKey = key;
        _caption = caption_image(doc, words, bubble, w, h);
    }
    return _caption;
}

- (void)prepare:(CBWDoc *)doc layout:(Layout)l {
    size_t w = l.w, h = l.h;
    NSString *key = [NSString stringWithFormat:@"%zu %zu %f %f %f %f %u %u %f %f %@", w, h, l.card.origin.x, l.card.origin.y,
                     l.card.size.width, l.card.size.height, doc.back0, doc.back1, doc.corner, doc.shadow, doc.wallpaper];
    if ([key isEqual:_key]) return;
    _key = key;
    CGRect all = CGRectMake(0, 0, w, h);
    CIImage *back = nil;
    if (doc.wallpaper.length) {
        CIImage *picture = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:doc.wallpaper]
                                                   options:@{kCIImageApplyOrientationProperty: @YES}];
        CGRect e = picture.extent;
        if (picture && e.size.width >= 1 && e.size.height >= 1) {
            double s = MAX(w / e.size.width, h / e.size.height);
            picture = resampled([moved(picture, -e.origin.x, -e.origin.y) imageByClampingToExtent], s, s);
            picture = moved(picture, (w - e.size.width * s) / 2, (h - e.size.height * s) / 2);
            back = over(picture, [CIImage imageWithColor:CIColor.blackColor]);
        }
    }
    if (!back) {
        CIFilter<CILinearGradient> *g = CIFilter.linearGradientFilter;
        // From the top left corner to the bottom right one, turned so that the two others get the middle color.
        double k = (double)w * h / ((double)w * w + (double)h * h);
        g.point0 = CGPointMake(w / 2.0 - h * k, h / 2.0 + w * k);
        g.point1 = CGPointMake(w / 2.0 + h * k, h / 2.0 - w * k);
        g.color0 = ci_color(doc.back0, 1);
        g.color1 = ci_color(doc.back1, 1);
        CIFilter<CIDither> *dither = CIFilter.ditherFilter; // Hides the steps of a slow gradient
        dither.inputImage = g.outputImage;
        dither.intensity = 1.0 / 255;
        back = dither.outputImage;
    }
    _back = baked([back imageByCroppingToRect:all], w, h);

    CGRect card = CGRectMake(l.card.origin.x, h - CGRectGetMaxY(l.card), l.card.size.width, l.card.size.height);
    CGContextRef g = new_bitmap(w, h);
    CGPathRef path = new_card_path(card, doc.corner * MIN(card.size.width, card.size.height));
    CGContextSetRGBFillColor(g, 1, 1, 1, 1);
    CGContextAddPath(g, path);
    CGContextFillPath(g);
    CGPathRelease(path);
    CGImageRef shape = CGBitmapContextCreateImage(g);
    CGContextRelease(g);
    _mask = baked([CIImage imageWithCGImage:shape], w, h);
    CGImageRelease(shape);

    CIImage *under = _back;
    if (doc.shadow > 0) {
        double unit = MIN(w, h);
        // A wide soft shadow for depth and a tight one that lifts the edge.
        double sigma[2] = {0.035 * unit, 0.008 * unit}, drop[2] = {0.022 * unit, 0.006 * unit}, ink[2] = {0.55, 0.28};
        for (int i = 0; i < 2; i++) {
            CIFilter<CIColorMatrix> *black = CIFilter.colorMatrixFilter;
            black.inputImage = _mask;
            black.RVector = black.GVector = black.BVector = [CIVector vectorWithX:0 Y:0 Z:0 W:0];
            black.AVector = [CIVector vectorWithX:0 Y:0 Z:0 W:ink[i] * doc.shadow];
            CIImage *soft = moved([black.outputImage imageByApplyingGaussianBlurWithSigma:sigma[i]], 0, -drop[i]);
            under = [over(soft, under) imageByCroppingToRect:all];
        }
    }
    _shadowed = baked(under, w, h);
}

- (CIImage *)card:(CBWDoc *)doc index:(NSUInteger)index rec:(CBWRec *)rec shot:(CIImage *)shot layout:(Layout)l {
    const float *row = row_at(doc, index);
    double h = l.h, sw = l.screenW, sh = l.screenH;
    CGRect card = CGRectMake(l.card.origin.x, h - CGRectGetMaxY(l.card), l.card.size.width, l.card.size.height);
    Mapping m = mapping_for(l, row);
    CIImage *inner = nil;
    double blur = clampd(row[18], 0, 1);
    if (blur > 0) inner = blurred(shot, l, doc, index, blur);
    if (!inner) inner = content(shot, l, m, NO);
    inner = [inner imageByCroppingToRect:card];

    double unit = rec.scale * l.fit * sqrt(clampd(row[1], 1, 20)); // Output pixels per screen point
    double progress = row[8];
    if (progress >= 0 && progress < 1) {
        if (!_ring || ![_ringKey isEqual:@(doc.click).stringValue]) {
            _ringKey = @(doc.click).stringValue;
            _ring = ring_image(doc.click);
        }
        double x = m.ox + row[9] * sw * m.sx, y = h - (m.oy + row[10] * sh * m.sy);
        double eased = 1 - pow(1 - progress, 3), k = (8 + 22 * eased) * unit / 100;
        CIImage *ring = [_ring imageByApplyingTransform:CGAffineTransformMake(k, 0, 0, k, x - 128 * k, y - 128 * k)];
        inner = [over(faded(ring, pow(1 - progress, 1.3)), inner) imageByCroppingToRect:card];
    }
    CIImage *scene = masked(inner, _mask, _shadowed);

    double size = row[6];
    long shape = row[7] > 0 && row[7] < 7 ? lroundf(row[7]) : 0;
    CBWCursor *cursor = rec.cursors[shape >= 0 && shape < 7 ? shape : 0];
    double px = m.ox + row[4] * sw * m.sx, py = m.oy + row[5] * sh * m.sy;
    // A pointer whose tip is out of the card is not shown; its body may hang over the edge.
    if (size > 0 && cursor.image && CGRectContainsPoint(CGRectInset(l.card, -1, -1), CGPointMake(px, py))) {
        double k = unit * size / cursor.perPoint;
        double imageH = cursor.image.extent.size.height;
        CIImage *p = moved(resampled(cursor.image, k, k), px - cursor.hot.x * k, h - py - (imageH - cursor.hot.y) * k);
        scene = over(p, scene);
    }
    return scene;
}

- (CIImage *)camera:(CBWDoc *)doc row:(const float *)row picture:(CVPixelBufferRef)camera w:(double)w h:(double)h {
    double ch = clampd(row[14], 0, 2) * h, cw = ch * clampd(row[15], 0.1, 10);
    CGRect r = CGRectMake(row[12] * w - cw / 2, h - row[13] * h - ch / 2, cw, ch);
    CIImage *cam = [CIImage imageWithCVPixelBuffer:camera];
    CGSize size = cam.extent.size;
    double s = MAX(cw / size.width, ch / size.height);
    cam = resampled(moved([cam imageByClampingToExtent], -size.width / 2, -size.height / 2), s, s);
    if (doc.mirror) cam = [cam imageByApplyingTransform:CGAffineTransformMakeScale(-1, 1)];
    cam = [moved(cam, CGRectGetMidX(r), CGRectGetMidY(r)) imageByCroppingToRect:CGRectInset(CGRectIntegral(r), -1, -1)];
    CIFilter<CIRoundedRectangleGenerator> *round = CIFilter.roundedRectangleGeneratorFilter;
    round.extent = r;
    round.radius = (float)(clampd(row[16], 0, 1) * MIN(cw, ch) / 2);
    round.color = CIColor.whiteColor;
    CIImage *mask = round.outputImage;
    round.color = [CIColor colorWithRed:0 green:0 blue:0 alpha:0.35];
    double unit = MIN(w, h);
    CIImage *shadow = moved([round.outputImage imageByApplyingGaussianBlurWithSigma:0.012 * unit], 0, -0.006 * unit);
    return over(masked(cam, mask, [CIImage emptyImage]), shadow);
}

- (CIRenderTask *)draw:(CBWDoc *)doc index:(NSUInteger)index rec:(CBWRec *)rec screen:(CVPixelBufferRef)screen
                camera:(CVPixelBufferRef)camera into:(CVPixelBufferRef)out {
    size_t w = CVPixelBufferGetWidth(out), h = CVPixelBufferGetHeight(out);
    const float *row = row_at(doc, index);
    double sw = screen ? CVPixelBufferGetWidth(screen) : rec.w, sh = screen ? CVPixelBufferGetHeight(screen) : rec.h;
    CIImage *shot = screen ? [CIImage imageWithCVPixelBuffer:screen]
                           : [[CIImage imageWithColor:CIColor.blackColor] imageByCroppingToRect:CGRectMake(0, 0, sw, sh)];
    Layout l = layout_of(doc, sw, sh, w, h);
    [self prepare:doc layout:l];
    CGRect all = CGRectMake(0, 0, w, h);
    CIImage *picture = _back;
    double visible = clampd(row[11], 0, 1);
    if (visible > 0) {
        picture = [self card:doc index:index rec:rec shot:shot layout:l];
        if (visible < 1) {
            CIFilter<CIDissolveTransition> *mix = CIFilter.dissolveTransitionFilter;
            mix.inputImage = _back;
            mix.targetImage = picture;
            mix.time = (float)visible;
            picture = mix.outputImage;
        }
        picture = [picture imageByCroppingToRect:all];
    }
    double seen = clampd(row[17], 0, 1);
    if (camera && seen > 0 && row[14] > 0.005) {
        CIImage *layer = [self camera:doc row:row picture:camera w:w h:h];
        picture = [over(faded(layer, seen), picture) imageByCroppingToRect:all];
    }
    CIImage *caption = [self caption:doc row:row w:w h:h camera:camera != NULL];
    if (caption) picture = [over(caption, picture) imageByCroppingToRect:all];
    CIRenderDestination *to = [[CIRenderDestination alloc] initWithPixelBuffer:out];
    to.colorSpace = srgb();
    return [ci_context() startTaskToRender:picture toDestination:to error:nil];
}
@end

// Everything one user of the recording needs: its own place in each video and its own cached layers.
@interface CBWSource : NSObject
- (instancetype)initWithRec:(CBWRec *)rec;
- (CIRenderTask *)draw:(CBWDoc *)doc index:(NSUInteger)index into:(CVPixelBufferRef)out;
@end

@implementation CBWSource {
    CBWRec *_rec;
    CBWVideo *_screen, *_camera;
    CBWPainter *_painter;
}
- (instancetype)initWithRec:(CBWRec *)rec {
    if (!(self = [super init])) return nil;
    _rec = rec;
    _screen = [[CBWVideo alloc] initWithURL:rec.screen times:rec.screenTimes];
    _camera = rec.camera ? [[CBWVideo alloc] initWithURL:rec.camera times:rec.cameraTimes] : nil;
    _painter = [CBWPainter new];
    return self;
}
- (CIRenderTask *)draw:(CBWDoc *)doc index:(NSUInteger)index into:(CVPixelBufferRef)out {
    double t = row_at(doc, index)[0];
    return [_painter draw:doc index:index rec:_rec screen:[_screen frameAt:t] camera:[_camera frameAt:t] into:out];
}
@end

#pragma mark - Sound

static const double FADE = 0.008; // At every cut, so that there is no click

static CMTimeRange cut_range(NSArray<NSNumber *> *cut) {
    return CMTimeRangeMake(CMTimeMakeWithSeconds(cut[0].doubleValue, 48000),
                           CMTimeMakeWithSeconds(cut[1].doubleValue - cut[0].doubleValue, 48000));
}

// The kept parts of mic and system joined together, for playing and for export. Nil without any sound.
// `ramps` asks the mix to fade at the cuts, which is only roughly done; export fades the samples itself.
static AVMutableComposition *soundtrack(CBWRec *rec, CBWDoc *doc, BOOL ramps, AVMutableAudioMix **mix) {
    AVMutableComposition *all = [AVMutableComposition composition];
    NSMutableArray *levels = [NSMutableArray array];
    for (NSUInteger source = 0; source < 2; source++) {
        double volume = source ? doc.system : doc.mic;
        AVAssetTrack *track = rec.soundTracks[source];
        if (volume <= 0 || (id)track == NSNull.null) continue;
        CMTimeRange whole = track.timeRange;
        // A volume above 1 is a second copy on top, which mixes the same everywhere.
        for (double left = volume; left > 0.001; left -= 1) {
            AVMutableCompositionTrack *into = [all addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            AVMutableAudioMixInputParameters *level = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:into];
            float gain = (float)MIN(left, 1);
            CMTime at = CMTimeMake(0, 48000); // Counted in whole samples, so that the fades of two cuts never overlap
            for (NSArray<NSNumber *> *cut in doc.cuts) {
                CMTimeRange wanted = cut_range(cut);
                CMTimeRange have = CMTimeRangeGetIntersection(wanted, whole);
                if (CMTimeGetSeconds(have.duration) > 0.001) {
                    CMTime start = CMTimeAdd(at, CMTimeSubtract(have.start, wanted.start));
                    [into insertTimeRange:have ofTrack:track atTime:start error:nil];
                    double edge = MIN(FADE, CMTimeGetSeconds(have.duration) / 2);
                    CMTime e = CMTimeMakeWithSeconds(edge, 48000);
                    if (ramps) {
                        [level setVolumeRampFromStartVolume:0 toEndVolume:gain timeRange:CMTimeRangeMake(start, e)];
                        [level setVolumeRampFromStartVolume:gain toEndVolume:0
                            timeRange:CMTimeRangeMake(CMTimeSubtract(CMTimeAdd(start, have.duration), e), e)];
                    } else {
                        [level setVolume:gain atTime:start];
                    }
                }
                at = CMTimeAdd(at, wanted.duration);
            }
            [levels addObject:level];
        }
    }
    if (!levels.count || !(CMTimeGetSeconds(all.duration) > 0)) return nil;
    AVMutableAudioMix *m = [AVMutableAudioMix audioMix];
    m.inputParameters = levels;
    *mix = m;
    return all;
}

#pragma mark - State

static CBWRec *g_rec;           // Main thread
static uint64_t g_opening;      // Main thread: counts open and close, so late results are dropped
static NSLock *g_lock;          // Guards the seven below
static CBWDoc *g_doc;
static CBWRec *g_want_rec;      // Whose still is waiting
static uint64_t g_session;      // Changes when the recording changes
static BOOL g_want_still, g_draw_queued;
static uint64_t g_want_frame, g_want_h;

static dispatch_queue_t g_video; // Draws stills and playback
static CBWSource *g_source;      // Video queue, like the three below
static uint64_t g_source_session;
static CVPixelBufferPoolRef g_pool;
static size_t g_pool_w, g_pool_h;

static CVPixelBufferRef g_latest, g_shown; // Main thread
static uint64_t g_latest_frame;

static BOOL g_playing;           // Main thread, like the four below
static AVPlayer *g_player;
static dispatch_source_t g_timer;
static NSString *g_sound_key;    // What the player was built from
static uint64_t g_play_h;
static BOOL g_muted;             // For tests

static void setup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_lock = [NSLock new];
        g_video = dispatch_queue_create("cbw.studio.video",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    });
}

// On the video queue. Returns NO when there is nothing to draw with.
static BOOL present(CBWRec *rec, CBWDoc *doc, uint64_t session, NSUInteger frame, uint64_t max_h) {
    if (!g_source || g_source_session != session) {
        g_source = [[CBWSource alloc] initWithRec:rec];
        g_source_session = session;
    }
    size_t w = doc.w, h = doc.h;
    if (max_h >= 16 && max_h < h) {
        size_t small = max_h & ~1ull;
        w = (size_t)llround((double)w * small / h / 2) * 2;
        h = small;
    }
    if (!g_pool || w != g_pool_w || h != g_pool_h) {
        CVPixelBufferPoolRelease(g_pool);
        g_pool = new_pool(w, h);
        g_pool_w = w;
        g_pool_h = h;
    }
    CVPixelBufferRef out = new_buffer(g_pool);
    if (!out) return NO;
    [[g_source draw:doc index:frame into:out] waitUntilCompletedAndReturnError:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        [g_lock lock];
        BOOL current = session == g_session;
        [g_lock unlock];
        if (!current) {
            CVPixelBufferRelease(out);
            return;
        }
        CVPixelBufferRelease(g_latest);
        g_latest = out;
        g_latest_frame = frame;
        finish(@{@"kind": @"frame"});
    });
    return YES;
}

static void draw_still(void) {
    @autoreleasepool {
        [g_lock lock];
        BOOL wanted = g_want_still;
        CBWRec *rec = g_want_rec;
        CBWDoc *doc = g_doc;
        uint64_t session = g_session, frame = g_want_frame, max_h = g_want_h;
        g_want_still = NO;
        g_draw_queued = NO;
        [g_lock unlock];
        if (wanted && doc) present(rec, doc, session, MIN(frame, doc.count - 1), max_h);
    }
}

void cbw_studio_show(uint64_t frame, uint64_t max_h) {
    setup();
    cbw_studio_pause();
    CBWRec *rec = g_rec;
    if (!rec) return;
    // Only one draw waits at a time, and it takes whatever was asked for last.
    [g_lock lock];
    g_want_still = YES;
    g_want_rec = rec;
    g_want_frame = frame;
    g_want_h = max_h;
    BOOL queue = !g_draw_queued;
    g_draw_queued = YES;
    [g_lock unlock];
    if (queue) dispatch_async(g_video, ^{ draw_still(); });
}

#pragma mark - Playing

void cbw_studio_pause(void) {
    g_playing = NO;
    if (g_timer) dispatch_source_cancel(g_timer);
    g_timer = nil;
    [g_player pause];
    g_player = nil;
    g_sound_key = nil;
}

static NSString *sound_key(CBWDoc *doc) {
    return [NSString stringWithFormat:@"%f %f %f %@", doc.fps, doc.mic, doc.system, [doc.cuts componentsJoinedByString:@";"]];
}

// The player keeps the time; pictures follow it and are skipped rather than allowed to fall behind.
static void start_clock(CBWRec *rec, CBWDoc *doc, uint64_t session, NSUInteger frame, uint64_t max_h) {
    cbw_studio_pause();
    g_playing = YES;
    g_play_h = max_h;
    double from = frame / doc.fps;
    AVMutableAudioMix *mix = nil;
    AVMutableComposition *sound = soundtrack(rec, doc, YES, &mix);
    double sound_end = sound ? CMTimeGetSeconds(sound.duration) : 0;
    AVPlayer *player = nil;
    if (sound && from < sound_end - 0.05) {
        AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:sound];
        item.audioMix = mix;
        player = [AVPlayer playerWithPlayerItem:item];
        player.muted = g_muted;
        player.automaticallyWaitsToMinimizeStalling = NO;
        [player seekToTime:CMTimeMakeWithSeconds(from, 48000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
        [player play];
    }
    g_player = player;
    g_sound_key = sound_key(doc);

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, g_video);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, (uint64_t)(NSEC_PER_SEC / doc.fps / 4), NSEC_PER_MSEC);
    __block NSUInteger last = NSNotFound;
    __block double host = CACurrentMediaTime(), at = from;
    __block BOOL heard = NO;
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            if (dispatch_source_testcancel(timer)) return;
            double now = CACurrentMediaTime(), t = at + (now - host);
            if (player && (!heard || at < sound_end - 0.1)) {
                double p = CMTimeGetSeconds(player.currentTime);
                // Until the sound starts the picture waits; a player that never does falls back to the Mac's clock.
                if (p > from + 0.001 && p != at) {
                    heard = YES;
                    t = at = p;
                    host = now;
                } else if (!heard) {
                    t = now - host < 1 ? from : from + (now - host - 1);
                }
            }
            [g_lock lock];
            CBWDoc *current = g_doc;
            BOOL same = session == g_session;
            [g_lock unlock];
            if (!same || !current) return;
            NSUInteger i = (NSUInteger)MAX(0, floor(t * current.fps + 0.001));
            if (i >= current.count) {
                dispatch_source_cancel(timer);
                if (last != current.count - 1) present(rec, current, session, current.count - 1, max_h);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_timer != timer) return;
                    cbw_studio_pause();
                    finish(@{@"kind": @"ended"});
                });
                return;
            }
            if (i != last && present(rec, current, session, i, max_h)) last = i;
        }
    });
    g_timer = timer;
    dispatch_resume(timer);
}

void cbw_studio_play(uint64_t frame, uint64_t max_h) {
    setup();
    cbw_studio_pause();
    [g_lock lock];
    CBWDoc *doc = g_doc;
    uint64_t session = g_session;
    g_want_still = NO;
    [g_lock unlock];
    if (g_rec && doc) start_clock(g_rec, doc, session, (NSUInteger)MIN(frame, doc.count - 1), max_h);
}

uint32_t cbw_studio_set(const uint8_t *look, uint64_t look_len, const float *frames, uint64_t count) {
    setup();
    CBWDoc *doc = parse_doc([NSData dataWithBytes:look length:look_len], frames, count);
    if (!doc) return 0;
    [g_lock lock];
    g_doc = doc;
    uint64_t session = g_session;
    [g_lock unlock];
    // New cuts or volumes need a new soundtrack; playing goes on from the same place.
    if (g_playing && ![sound_key(doc) isEqual:g_sound_key]) {
        start_clock(g_rec, doc, session, (NSUInteger)MIN(g_latest_frame, doc.count - 1), g_play_h);
    }
    return 1;
}

uint64_t cbw_studio_position(void) { return g_latest_frame; }

uint64_t cbw_studio_frame(void) {
    CVPixelBufferRetain(g_latest);
    CVPixelBufferRelease(g_shown);
    g_shown = g_latest;
    return (uint64_t)(uintptr_t)g_shown;
}

#pragma mark - Opening

// Only records of the right shape get through, so that a damaged file costs those records and nothing else.
static NSArray *records(id list, NSUInteger numbers, BOOL named) {
    NSMutableArray *good = [NSMutableArray array];
    if (![list isKindOfClass:NSArray.class]) return good;
    for (NSArray *one in list) {
        if (![one isKindOfClass:NSArray.class] || one.count != numbers + named) continue;
        BOOL ok = !named || [one[numbers] isKindOfClass:NSString.class];
        for (NSUInteger i = 0; i < numbers; i++) ok = ok && isfinite(num(one[i], NAN));
        if (ok) [good addObject:one];
    }
    return good;
}

static NSDictionary *checked_pointer(NSDictionary *d) {
    return @{@"moves": records(d[@"moves"], 3, NO), @"clicks": records(d[@"clicks"], 4, NO), @"shapes": records(d[@"shapes"], 1, YES)};
}

// The recorder appends the pointer to a log as it goes, and only writes pointer.json at a normal end.
static NSDictionary *pointer_from_log(NSString *folder) {
    NSData *data = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:@"pointer.log"]];
    if (!data) return nil;
    NSSet *known = [NSSet setWithObjects:@"arrow", @"text", @"hand", @"cross", @"resize_h", @"resize_v", @"grab", @"other", nil];
    NSMutableArray *moves = [NSMutableArray array], *clicks = [NSMutableArray array], *shapes = [NSMutableArray array];
    const char *bytes = data.bytes;
    size_t start = 0;
    for (size_t i = 0; i < data.length; i++) {
        if (bytes[i] != '\n') continue; // A line cut off by the crash has none and is left out
        char line[128];
        size_t len = i - start;
        if (len < sizeof line) {
            memcpy(line, bytes + start, len);
            line[len] = 0;
            double t, x, y;
            int button;
            char name[16];
            if (sscanf(line, "m %lf %lf %lf", &t, &x, &y) == 3 && isfinite(t) && isfinite(x) && isfinite(y))
                [moves addObject:@[@(t), @(x), @(y)]];
            else if (sscanf(line, "c %lf %lf %lf %d", &t, &x, &y, &button) == 4 && isfinite(t) && isfinite(x) && isfinite(y))
                [clicks addObject:@[@(t), @(x), @(y), @(button)]];
            else if (sscanf(line, "s %lf %15s", &t, name) == 2 && isfinite(t)) {
                NSString *shape = [NSString stringWithUTF8String:name]; // Nil when the bytes are not text
                [shapes addObject:@[@(t), shape && [known containsObject:shape] ? shape : @"other"]];
            }
        }
        start = i + 1;
    }
    return @{@"moves": moves, @"clicks": clicks, @"shapes": shapes};
}

static NSDictionary *pointer_of(NSString *folder) {
    NSString *path = [folder stringByAppendingPathComponent:@"pointer.json"];
    NSDictionary *d = read_json(path);
    if ([d isKindOfClass:NSDictionary.class]) return checked_pointer(d);
    d = pointer_from_log(folder) ?: checked_pointer(@{});
    [[NSJSONSerialization dataWithJSONObject:d options:0 error:nil] writeToFile:path options:NSDataWritingWithoutOverwriting error:nil];
    return d;
}

static CBWRec *load(NSString *folder, NSDictionary **info_out, NSString **why) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *(^in)(NSString *) = ^(NSString *name) { return [folder stringByAppendingPathComponent:name]; };
    NSDictionary *info = read_json(in(@"info.json"));
    if (![info isKindOfClass:NSDictionary.class]) {
        *why = [files fileExistsAtPath:folder] ? @"This recording's description is missing or damaged." : @"That recording is not there any more.";
        return nil;
    }
    if (num(info[@"version"], 1) > 1) {
        *why = @"This recording was made by a newer version of the app.";
        return nil;
    }
    CBWRec *rec = [CBWRec new];
    rec.folder = folder;
    rec.w = num(info[@"w"], 0);
    rec.h = num(info[@"h"], 0);
    rec.scale = clampd(num(info[@"scale"], 1), 0.5, 4);
    rec.seconds = num(info[@"seconds"], 0);
    if (rec.seconds > 1e6) rec.seconds = 0;
    rec.screen = [NSURL fileURLWithPath:in(@"screen.mov")];
    double end = 0;
    rec.screenTimes = [files fileExistsAtPath:rec.screen.path] ? frame_times(rec.screen, &end) : nil;
    if (!rec.screenTimes || rec.w < 1 || rec.h < 1 || rec.w > 16384 || rec.h > 16384) {
        *why = @"The screen video of this recording is missing or damaged.";
        return nil;
    }
    NSString *camera = in(@"camera.mov");
    if ([files fileExistsAtPath:camera]) {
        rec.cameraTimes = frame_times([NSURL fileURLWithPath:camera], NULL);
        if (rec.cameraTimes) rec.camera = [NSURL fileURLWithPath:camera];
    }
    rec.sounds = @[[NSURL fileURLWithPath:in(@"mic.mov")], [NSURL fileURLWithPath:in(@"system.mov")]];
    NSMutableArray *assets = [NSMutableArray array], *tracks = [NSMutableArray array];
    for (NSURL *url in rec.sounds) {
        AVURLAsset *asset = asset_at(url);
        AVAssetTrack *track = [files fileExistsAtPath:url.path] ? first_track(asset, AVMediaTypeAudio) : nil;
        [assets addObject:asset];
        [tracks addObject:track ?: (id)NSNull.null];
    }
    rec.soundAssets = assets;
    rec.soundTracks = tracks;
    if (rec.seconds <= 0) { // A crash: the files themselves say how long it is.
        for (AVAssetTrack *track in tracks) {
            if ((id)track == NSNull.null) continue;
            double last = CMTimeGetSeconds(CMTimeRangeGetEnd(track.timeRange));
            if (last > end && last < 1e6) end = last;
        }
        rec.seconds = end;
        NSMutableDictionary *fixed = [info mutableCopy];
        fixed[@"seconds"] = @(end);
        info = fixed;
        [[NSJSONSerialization dataWithJSONObject:fixed options:0 error:nil] writeToFile:in(@"info.json") options:NSDataWritingAtomic error:nil];
    }
    rec.peaks = sound_peaks(rec.sounds, rec.seconds);
    *info_out = info;
    return rec;
}

static void forget(void) {
    cbw_studio_pause();
    g_rec = nil;
    [g_lock lock];
    g_doc = nil;
    g_session++;
    g_want_still = NO;
    g_want_rec = nil;
    [g_lock unlock];
    CVPixelBufferRelease(g_latest);
    g_latest = NULL;
    g_latest_frame = 0;
    dispatch_async(g_video, ^{ g_source = nil; });
}

void cbw_studio_open(const uint8_t *folder, uint64_t len) {
    setup();
    forget();
    NSString *path = text_of(folder, len);
    uint64_t opening = ++g_opening;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSDictionary *info = nil;
            NSString *why = nil;
            CBWRec *rec = load(path, &info, &why);
            NSDictionary *pointer = rec ? pointer_of(path) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (opening != g_opening) return;
                if (!rec) {
                    failed(why);
                    return;
                }
                rec.cursors = cursors();
                g_rec = rec;
                finish(@{@"kind": @"opened", @"folder": path, @"info": info, @"pointer": pointer});
            });
        }
    });
}

void cbw_studio_close(void) {
    setup();
    g_opening++;
    forget();
}

uint64_t cbw_studio_peaks(float *out, uint64_t count) {
    NSData *peaks = g_rec.peaks;
    size_t n = peaks.length / sizeof(float);
    if (!n || !count) return 0;
    const float *p = peaks.bytes;
    for (uint64_t i = 0; i < count; i++) {
        size_t a = (size_t)((double)i * n / count), b = (size_t)((double)(i + 1) * n / count);
        float high = 0;
        for (size_t j = a; j < MAX(b, a + 1) && j < n; j++) high = MAX(high, p[j]);
        out[i] = high;
    }
    return count;
}

#pragma mark - Strip

static NSData *g_strip; // Main thread

static CGImageRef new_picture_at(AVAssetImageGenerator *generator, double t) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block CGImageRef result = NULL;
    [generator generateCGImageAsynchronouslyForTime:CMTimeMakeWithSeconds(t, 600)
                                  completionHandler:^(CGImageRef image, __unused CMTime actual, __unused NSError *error) {
        result = CGImageRetain(image);
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return result;
}

void cbw_studio_make_strip(uint64_t pictures, uint64_t height) {
    setup();
    CBWRec *rec = g_rec;
    uint64_t opening = g_opening;
    if (!rec || !pictures || pictures > 500 || !height || height > 512) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            size_t each = (size_t)MAX(1, llround(height * rec.w / rec.h)), w = each * pictures, h = height;
            if (w > 32768) return;
            NSMutableData *data = [NSMutableData dataWithLength:w * h * 4];
            CGContextRef c = CGBitmapContextCreate(data.mutableBytes, w, h, 8, w * 4, srgb(), (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
            if (!data || !c) return CGContextRelease(c);
            CGContextSetRGBFillColor(c, 0, 0, 0, 1);
            CGContextFillRect(c, CGRectMake(0, 0, w, h));
            CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
            AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset_at(rec.screen)];
            generator.maximumSize = CGSizeMake(each * 2, h * 2);
            generator.requestedTimeToleranceBefore = generator.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(1, 600);
            for (uint64_t i = 0; i < pictures; i++) @autoreleasepool {
                CGImageRef image = new_picture_at(generator, (i + 0.5) / pictures * rec.seconds);
                if (image) CGContextDrawImage(c, CGRectMake(i * each, 0, each, h), image);
                CGImageRelease(image);
            }
            CGContextRelease(c);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (opening != g_opening) return;
                g_strip = data;
                finish(@{@"kind": @"strip", @"w": @(w), @"h": @(h)});
            });
        }
    });
}

uint64_t cbw_studio_take_strip(uint8_t *out, uint64_t cap) {
    NSData *strip = g_strip;
    if (!strip || strip.length > cap) return 0;
    [strip getBytes:out length:strip.length];
    g_strip = nil;
    return strip.length;
}

#pragma mark - Export

@interface CBWExport : NSObject {
@public
    atomic_bool cancel, stop;
}
@end
@implementation CBWExport
@end

static CBWExport *g_export; // Main thread; nil when none is running

static void progress(double done) { finish(@{@"kind": @"progress", @"done": @(clampd(done, 0, 1))}); }

// A copy of some stereo float sound, faded in and out at the edges of the cuts. `ends` holds where each cut ends, in
// samples. A copy, because the reader may hand out memory in several pieces or that it still uses. NULL when the
// sound is not what was asked for, or there is no memory.
static CMSampleBufferRef new_faded(CMSampleBufferRef s, const int64_t *ends, size_t count, size_t *cut) {
    CMAudioFormatDescriptionRef format = CMSampleBufferGetFormatDescription(s);
    const AudioStreamBasicDescription *f = format ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : NULL;
    CMBlockBufferRef from = CMSampleBufferGetDataBuffer(s);
    CMItemCount n = CMSampleBufferGetNumSamples(s);
    CMTime time = CMSampleBufferGetPresentationTimeStamp(s);
    if (!f || f->mFormatID != kAudioFormatLinearPCM || !(f->mFormatFlags & kAudioFormatFlagIsFloat) ||
        (f->mFormatFlags & (kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian)) ||
        f->mChannelsPerFrame != 2 || f->mBitsPerChannel != 32 || f->mBytesPerFrame != 8 || !from || n <= 0 ||
        !CMTIME_IS_NUMERIC(time) || !count) return NULL;
    size_t length = (size_t)n * 8;
    if (CMBlockBufferGetDataLength(from) != length) return NULL;
    CMBlockBufferRef own = NULL;
    char *bytes = NULL;
    size_t together = 0;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, length, kCFAllocatorDefault, NULL, 0, length,
                                           kCMBlockBufferAssureMemoryNowFlag, &own) != noErr) return NULL;
    if (CMBlockBufferGetDataPointer(own, 0, &together, NULL, &bytes) != noErr || together != length ||
        CMBlockBufferCopyDataBytes(from, 0, length, bytes) != noErr) {
        CFRelease(own);
        return NULL;
    }
    float *samples = (float *)bytes;
    int64_t at = CMTimeConvertScale(time, 48000, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value;
    double fade = FADE * 48000;
    for (CMItemCount i = 0; i < n; i++, at++) {
        while (*cut + 1 < count && at >= ends[*cut]) ++*cut;
        int64_t start = *cut ? ends[*cut - 1] : 0;
        double gain = clampd(MIN(at - start + 0.5, ends[*cut] - at - 0.5) / fade, 0, 1);
        samples[i * 2] *= (float)gain;
        samples[i * 2 + 1] *= (float)gain;
    }
    CMSampleBufferRef result = NULL;
    if (CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, own, format, n, time, NULL, &result) != noErr) result = NULL;
    CFRelease(own);
    return result;
}

static NSString *why_it_failed(NSError *error, NSString *folder) {
    for (NSError *e = error; e; e = e.userInfo[NSUnderlyingErrorKey]) {
        if (([e.domain isEqual:AVFoundationErrorDomain] && e.code == AVErrorDiskFull) ||
            ([e.domain isEqual:NSPOSIXErrorDomain] && (e.code == ENOSPC || e.code == EDQUOT))) return @"The disk is full.";
    }
    struct statfs fs;
    if (statfs(folder.fileSystemRepresentation, &fs) == 0 && (double)fs.f_bavail * fs.f_bsize < 1e6) return @"The disk is full.";
    return error ? [@"The export failed: " stringByAppendingString:error.localizedDescription] : @"The export failed.";
}

// Renames to the wanted name, or "name 2.ext" and so on; a file that is there already is never replaced.
static NSString *move_in_place(NSString *temp, NSString *wanted) {
    NSString *base = wanted.stringByDeletingPathExtension, *ext = wanted.pathExtension;
    for (int i = 1; i < 1000; i++) {
        NSString *path = i == 1 ? wanted : [NSString stringWithFormat:@"%@ %d.%@", base, i, ext];
        if (renamex_np(temp.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_EXCL) == 0) return path;
        if (errno == ENOTSUP || errno == EINVAL) { // Disks without it, such as some USB sticks
            if (![NSFileManager.defaultManager fileExistsAtPath:path] &&
                rename(temp.fileSystemRepresentation, path.fileSystemRepresentation) == 0) return path;
        } else if (errno != EEXIST) {
            return nil;
        }
    }
    return nil;
}

// Returns nil when the film was written to `temp`, or why not. A cancelled one returns "".
static NSString *write_film(CBWRec *rec, CBWDoc *doc, BOOL hevc, NSString *temp, CBWExport *job) {
    NSString *folder = temp.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    NSError *error = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:temp] fileType:AVFileTypeMPEG4 error:&error];
    if (!writer) return why_it_failed(error, folder);
    writer.shouldOptimizeForNetworkUse = YES;
    // Generous for screen content, so small text stays clean.
    double rate = MAX(2e6, (double)doc.w * doc.h * doc.fps * (hevc ? 0.09 : 0.14));
    NSDictionary *settings = @{
        AVVideoCodecKey: hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264, AVVideoWidthKey: @(doc.w), AVVideoHeightKey: @(doc.h),
        AVVideoColorPropertiesKey: @{AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2},
        AVVideoCompressionPropertiesKey: @{AVVideoAverageBitRateKey: @(rate), AVVideoMaxKeyFrameIntervalKey: @((int)(doc.fps * 2)),
            AVVideoExpectedSourceFrameRateKey: @(doc.fps),
            // Without this a 4K film takes longer to write than to watch; at these bit rates text looks the same.
            (__bridge NSString *)kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: @YES,
            AVVideoProfileLevelKey: hevc ? (__bridge NSString *)kVTProfileLevel_HEVC_Main_AutoLevel : AVVideoProfileLevelH264HighAutoLevel}};
    if (![writer canApplyOutputSettings:settings forMediaType:AVMediaTypeVideo]) return @"This Mac cannot make a video of that size.";
    AVAssetWriterInput *video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
    video.expectsMediaDataInRealTime = NO;
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:video sourcePixelBufferAttributes:nil];
    [writer addInput:video];

    double total = doc.count / doc.fps;
    AVMutableAudioMix *mix = nil;
    AVMutableComposition *sound = soundtrack(rec, doc, NO, &mix);
    AVAssetReader *listener = nil;
    AVAssetReaderAudioMixOutput *samples = nil;
    AVAssetWriterInput *audio = nil;
    if (sound) {
        listener = [AVAssetReader assetReaderWithAsset:sound error:&error];
        samples = [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:[sound tracksWithMediaType:AVMediaTypeAudio] audioSettings:@{
            AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2, AVLinearPCMBitDepthKey: @32,
            AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO}];
        samples.audioMix = mix;
        listener.timeRange = CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(total, 48000));
        if (!listener || ![listener canAddOutput:samples]) return @"The sound of this recording cannot be read.";
        [listener addOutput:samples];
        if (![listener startReading]) return @"The sound of this recording cannot be read.";
        audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
            AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @192000}];
        audio.expectsMediaDataInRealTime = NO;
        [writer addInput:audio];
    }
    if (![writer startWriting]) return why_it_failed(writer.error, folder);
    [writer startSessionAtSourceTime:kCMTimeZero];

    CBWSource *source = [[CBWSource alloc] initWithRec:rec];
    CVPixelBufferPoolRef pool = new_pool(doc.w, doc.h);
    NSMutableData *ends = [NSMutableData data];
    int64_t end = 0;
    for (NSArray<NSNumber *> *cut in doc.cuts) {
        end += cut_range(cut).duration.value;
        [ends appendBytes:&end length:sizeof end];
    }
    __block size_t at_cut = 0;
    __block BOOL sound_broke = NO;
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    dispatch_queue_t video_queue = dispatch_queue_create("cbw.studio.export.video", attr);
    dispatch_queue_t audio_queue = dispatch_queue_create("cbw.studio.export.audio", attr);

    // A few frames are on the graphics processor while the one before them is encoded.
    enum { AHEAD = 3 };
    NSMutableArray *queued = [NSMutableArray array]; // @[buffer, task], video queue
    __block NSUInteger drawn = 0, written = 0;
    __block BOOL video_done = NO, audio_done = NO;
    __block double told = 0;

    dispatch_group_enter(group);
    [video requestMediaDataWhenReadyOnQueue:video_queue usingBlock:^{
        if (video_done) return;
        while (video.readyForMoreMediaData) @autoreleasepool {
            while (drawn < doc.count && queued.count < AHEAD) {
                CVPixelBufferRef b = new_buffer(pool);
                if (!b) break;
                CIRenderTask *task = [source draw:doc index:drawn into:b];
                if (task) [queued addObject:@[CFBridgingRelease(b), task]];
                else CVPixelBufferRelease(b);
                if (!task) break;
                drawn++;
            }
            BOOL ok = queued.count && !atomic_load(&job->stop) && !atomic_load(&job->cancel);
            if (ok) {
                NSArray *next = queued.firstObject;
                CVPixelBufferRef b = (__bridge CVPixelBufferRef)next[0];
                ok = [(CIRenderTask *)next[1] waitUntilCompletedAndReturnError:nil] != nil &&
                     [adaptor appendPixelBuffer:b withPresentationTime:CMTimeMake((int64_t)llround(written * 60000.0 / doc.fps), 60000)];
                [queued removeObjectAtIndex:0];
                if (ok) written++;
            }
            if (!ok || written >= doc.count) {
                video_done = YES;
                [video markAsFinished];
                dispatch_group_leave(group);
                break;
            }
            if (CACurrentMediaTime() - told > 0.1) {
                told = CACurrentMediaTime();
                progress(0.99 * written / doc.count);
            }
        }
    }];
    if (audio) {
        dispatch_group_enter(group);
        [audio requestMediaDataWhenReadyOnQueue:audio_queue usingBlock:^{
            if (audio_done) return;
            while (audio.readyForMoreMediaData) @autoreleasepool {
                CMSampleBufferRef s = atomic_load(&job->stop) || atomic_load(&job->cancel) ? NULL : [samples copyNextSampleBuffer];
                CMSampleBufferRef faded_copy = NULL;
                if (s && CMSampleBufferGetNumSamples(s)) {
                    faded_copy = new_faded(s, ends.bytes, ends.length / sizeof(int64_t), &at_cut);
                    if (!faded_copy) sound_broke = YES;
                }
                BOOL ok = s && !sound_broke && (!faded_copy || [audio appendSampleBuffer:faded_copy]);
                if (faded_copy) CFRelease(faded_copy);
                if (s) CFRelease(s);
                if (!ok) {
                    audio_done = YES;
                    [audio markAsFinished];
                    dispatch_group_leave(group);
                    break;
                }
            }
        }];
    }
    // A writer that fails may never ask for more, so this also watches it.
    while (dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10))) {
        if (writer.status == AVAssetWriterStatusFailed || atomic_load(&job->cancel)) break;
    }
    atomic_store(&job->stop, true);
    dispatch_sync(video_queue, ^{
        for (NSArray *one in queued) [(CIRenderTask *)one[1] waitUntilCompletedAndReturnError:nil];
        [queued removeAllObjects];
        video_done = YES;
    });
    dispatch_sync(audio_queue, ^{ audio_done = YES; });
    CVPixelBufferPoolRelease(pool);
    // Sound that stops half way must not pass for a finished film.
    if (listener.status == AVAssetReaderStatusFailed) sound_broke = YES;
    [listener cancelReading];

    if (atomic_load(&job->cancel)) {
        [writer cancelWriting];
        return @"";
    }
    if (sound_broke) {
        [writer cancelWriting];
        return @"The sound of this recording cannot be read.";
    }
    if (writer.status != AVAssetWriterStatusWriting || written < doc.count) {
        NSString *why = why_it_failed(writer.error, folder);
        [writer cancelWriting];
        return why;
    }
    [writer endSessionAtSourceTime:CMTimeMake((int64_t)llround(doc.count * 60000.0 / doc.fps), 60000)];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return writer.status == AVAssetWriterStatusCompleted ? nil : why_it_failed(writer.error, folder);
}

// ImageIO keeps every picture of an animation in memory until the end, so it is only asked for one at a time: it picks
// the palette and compresses, and the picture is moved from its small file into the long one.
// Appends the frame at (x, y) with its delay in hundredths of a second.
static BOOL append_gif_frame(FILE *file, CGImageRef image, size_t x, size_t y, unsigned delay) {
    NSMutableData *one = [NSMutableData data];
    CGImageDestinationRef to = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)one, CFSTR("com.compuserve.gif"), 1, NULL);
    if (!to) return NO;
    CGImageDestinationAddImage(to, image, NULL);
    BOOL made = CGImageDestinationFinalize(to);
    CFRelease(to);
    const uint8_t *p = one.bytes;
    size_t n = one.length, i = 13;
    if (!made || n < 14) return NO;
    const uint8_t *table = NULL;
    unsigned bits = 0;
    if (p[10] & 0x80) {
        bits = p[10] & 7;
        table = p + i;
        i += (size_t)3 << (bits + 1);
    }
    int clear = -1; // The color that lets the picture before show through
    while (i + 2 < n && p[i] == 0x21) { // Extensions
        if (p[i + 1] == 0xF9 && i + 6 < n && (p[i + 3] & 1)) clear = p[i + 6];
        for (i += 2; i < n && p[i]; i += p[i] + 1) {}
        i++;
    }
    if (i + 10 >= n || p[i] != 0x2C) return NO;
    const uint8_t *picture = p + i;
    i += 10;
    if (picture[9] & 0x80) {
        bits = picture[9] & 7;
        table = p + i;
        i += (size_t)3 << (bits + 1);
    }
    size_t data = i;
    for (i += 1; i < n && p[i]; i += p[i] + 1) {}
    if (!table || i >= n) return NO;
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    uint8_t head[18] = {0x21, 0xF9, 4, 0x04 /* stays on screen */ | (clear >= 0), delay & 255, delay >> 8, clear >= 0 ? clear : 0, 0,
                        0x2C, x & 255, x >> 8, y & 255, y >> 8, w & 255, w >> 8, h & 255, h >> 8,
                        (uint8_t)(0x80 | (picture[9] & 0x40) | bits)};
    fwrite(head, 1, sizeof head, file);
    fwrite(table, 1, (size_t)3 << (bits + 1), file);
    fwrite(p + data, 1, i + 1 - data, file);
    return !ferror(file);
}

// The part of `now` that differs from `before`, or an empty rect.
static CGRect changed_part(const uint32_t *now, const uint32_t *before, size_t w, size_t h) {
    size_t x0 = w, x1 = 0, y0 = h, y1 = 0;
    for (size_t y = 0; y < h; y++) {
        const uint32_t *a = now + y * w, *b = before + y * w;
        if (!memcmp(a, b, w * 4)) continue;
        y0 = MIN(y0, y);
        y1 = y + 1;
        size_t x = 0, end = w;
        while (a[x] == b[x]) x++;
        while (a[end - 1] == b[end - 1]) end--;
        x0 = MIN(x0, x);
        x1 = MAX(x1, end);
    }
    return y1 ? CGRectMake(x0, y0, x1 - x0, y1 - y0) : CGRectZero;
}

static NSString *write_gif(CBWRec *rec, CBWDoc *doc, NSString *temp, CBWExport *job) {
    double total = doc.count / doc.fps, rate = MIN(doc.fps, 15);
    size_t w = MIN(doc.w, (size_t)960), h = (size_t)llround((double)doc.h * w / doc.w);
    NSUInteger n = (NSUInteger)MAX(1, ceil(total * rate - 1e-6));
    NSString *folder = temp.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    FILE *file = fopen(temp.fileSystemRepresentation, "wbx");
    if (!file) return why_it_failed([NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil], folder);
    const uint8_t header[] = {'G', 'I', 'F', '8', '9', 'a', w & 255, w >> 8, h & 255, h >> 8, 0, 0, 0,
        0x21, 0xFF, 11, 'N', 'E', 'T', 'S', 'C', 'A', 'P', 'E', '2', '.', '0', 3, 1, 0, 0, 0}; // Repeats for ever
    fwrite(header, 1, sizeof header, file);
    CBWSource *source = [[CBWSource alloc] initWithRec:rec];
    CVPixelBufferPoolRef pool = new_pool(w, h);
    // The picture being drawn, the one waiting to be written (which lasts longer while nothing changes), and the one
    // written before it. Only what differs from that one is stored.
    NSMutableData *now = [NSMutableData dataWithLength:w * h * 4], *held = [NSMutableData dataWithLength:w * h * 4],
                  *shown = [NSMutableData dataWithLength:w * h * 4], *cut = [NSMutableData dataWithLength:w * h * 4];
    CGRect part = CGRectZero;
    double told = 0;
    unsigned long long start = 0;
    BOOL ok = YES;
    for (NSUInteger i = 0; i <= n && ok && !atomic_load(&job->cancel); i++) @autoreleasepool {
        CGRect differs = CGRectZero;
        if (i < n) {
            CVPixelBufferRef b = new_buffer(pool);
            if (!b) { ok = NO; break; }
            BOOL drew = [[source draw:doc index:(NSUInteger)llround(i * doc.fps / rate) into:b] waitUntilCompletedAndReturnError:nil] != nil;
            if (!drew || CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
                CVPixelBufferRelease(b);
                ok = NO;
                break;
            }
            const uint8_t *from = CVPixelBufferGetBaseAddress(b);
            for (size_t y = 0; y < h; y++) memcpy((uint8_t *)now.mutableBytes + y * w * 4, from + y * CVPixelBufferGetBytesPerRow(b), w * 4);
            CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
            CVPixelBufferRelease(b);
            differs = i ? changed_part(now.bytes, held.bytes, w, h) : CGRectMake(0, 0, w, h);
            if (CGRectIsEmpty(differs)) continue;
        }
        // Delays are whole hundredths of a second; rounding the running total keeps the length right.
        unsigned long long end = (unsigned long long)llround(MIN(i, n) * 100 / rate);
        if (i) {
            size_t pw = (size_t)part.size.width, ph = (size_t)part.size.height, px = (size_t)part.origin.x, py = (size_t)part.origin.y;
            uint32_t *to = cut.mutableBytes;
            for (size_t y = py; y < py + ph; y++) {
                const uint32_t *a = (const uint32_t *)held.bytes + y * w, *b = (const uint32_t *)shown.bytes + y * w;
                for (size_t x = px; x < px + pw; x++) *to++ = a[x] == b[x] ? 0 : a[x] | 0xff000000;
            }
            CGContextRef c = CGBitmapContextCreate(cut.mutableBytes, pw, ph, 8, pw * 4, srgb(),
                                                   (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
            CGImageRef image = CGBitmapContextCreateImage(c);
            ok = append_gif_frame(file, image, px, py, (unsigned)MIN(end - start, 65535ull));
            CGImageRelease(image);
            CGContextRelease(c);
        }
        start = end;
        part = differs;
        NSMutableData *free_one = shown;
        shown = held;
        held = now;
        now = free_one;
        if (CACurrentMediaTime() - told > 0.1) {
            told = CACurrentMediaTime();
            progress(0.99 * i / n);
        }
    }
    CVPixelBufferPoolRelease(pool);
    fputc(0x3B, file);
    ok = ok && !ferror(file);
    int error = errno;
    if (fclose(file)) ok = NO, error = errno;
    if (atomic_load(&job->cancel)) return @"";
    return ok ? nil : why_it_failed(error == ENOSPC || error == EDQUOT ? [NSError errorWithDomain:NSPOSIXErrorDomain code:error userInfo:nil] : nil, folder);
}

void cbw_studio_export(const uint8_t *path, uint64_t len, uint32_t kind) {
    setup();
    NSString *wanted = text_of(path, len);
    CBWRec *rec = g_rec;
    [g_lock lock];
    CBWDoc *doc = g_doc;
    [g_lock unlock];
    if (g_export) return failed(@"Another export is still running.");
    if (!rec || !doc || !wanted.length || kind > 2) return failed(@"There is nothing to export yet.");
    cbw_studio_pause();
    CBWExport *job = [CBWExport new];
    g_export = job;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            id<NSObject> awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated reason:@"Exporting a recording"];
            NSString *folder = wanted.stringByDeletingLastPathComponent;
            // A hidden folder of its own, since the writer puts helper files next to what it writes.
            NSString *work = [folder stringByAppendingPathComponent:[@".export-" stringByAppendingString:NSUUID.UUID.UUIDString]];
            NSString *temp = [work stringByAppendingPathComponent:wanted.lastPathComponent];
            NSString *why = nil, *result = nil;
            NSError *error = nil;
            if (![NSFileManager.defaultManager createDirectoryAtPath:work withIntermediateDirectories:NO attributes:nil error:&error])
                why = [why_it_failed(error, folder) isEqual:@"The disk is full."] ? @"The disk is full." : @"The app cannot save into that folder.";
            else why = kind == 2 ? write_gif(rec, doc, temp, job) : write_film(rec, doc, kind == 1, temp, job);
            if (!why) {
                result = move_in_place(temp, wanted);
                if (!result) why = @"The finished file could not be saved there.";
            }
            [NSFileManager.defaultManager removeItemAtPath:work error:nil];
            uint64_t bytes = result ? [[NSFileManager.defaultManager attributesOfItemAtPath:result error:nil] fileSize] : 0;
            [NSProcessInfo.processInfo endActivity:awake];
            dispatch_async(dispatch_get_main_queue(), ^{
                g_export = nil;
                if (result) finish(@{@"kind": @"exported", @"path": result, @"bytes": @(bytes)});
                else if (why.length) failed(why);
                else finish(@{@"kind": @"cancelled"});
            });
        }
    });
}

void cbw_studio_cancel_export(void) {
    if (g_export) atomic_store(&g_export->cancel, true);
}
