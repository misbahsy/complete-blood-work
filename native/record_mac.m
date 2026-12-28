#include "record_mac.h"
#include "shell_mac.h"

#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <unistd.h>

// While a recording runs the pointer is kept in "pointer.log" in the recording folder, one record on each line:
//   m <t> <x> <y>            the pointer moved
//   c <t> <x> <y> <button>   a button went down: 0 left, 1 right, 2 another
//   s <t> <name>             the pointer changed shape
// t is in seconds of recording; x and y are as in pointer.json. A normal end turns the log into pointer.json and
// deletes it. After a crash only the log is there: the opener converts it, and ignores a last line without "\n".

#define RATE 48000
#define NO_END 1e18

static dispatch_queue_t g_q;                 // Owns every recording; capture delivers straight onto it
static NSMutableArray<NSData *> *g_results;  // Oldest first; used on the main thread only
static os_unfair_lock g_clock_lock = OS_UNFAIR_LOCK_INIT;
static struct { BOOL running; double t0, paused, pause_at; } g_clock; // For cbw_record_elapsed
static atomic_uint g_level;
static uint64_t g_min_free = 2000000000;
static BOOL g_wait_for_input; // Tests feed faster than real time, so they wait instead of dropping

static double real_now(void) { return CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())); }
static double (*g_now)(void) = real_now;

static uint64_t real_free_bytes(NSString *folder) {
    NSURL *url = [NSURL fileURLWithPath:folder];
    NSNumber *bytes = nil;
    [url getResourceValue:&bytes forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    if (!bytes.unsignedLongLongValue) [url getResourceValue:&bytes forKey:NSURLVolumeAvailableCapacityKey error:nil];
    return bytes ? bytes.unsignedLongLongValue : UINT64_MAX;
}
static uint64_t (*g_free_bytes)(NSString *) = real_free_bytes;

static dispatch_queue_t queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g_q = dispatch_queue_create("cbw.record", DISPATCH_QUEUE_SERIAL); });
    return g_q;
}

// Work runs off the main thread, so results hop back before the app reads them.
static void finish(NSDictionary *result) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_results) g_results = [NSMutableArray array];
        [g_results addObject:json];
        cbw_shell_send_event(CBW_EV_RECORD);
    });
}

static void failed(NSString *why) { finish(@{@"kind": @"failed", @"why": why}); }

uint64_t cbw_record_result_len(void) { return g_results.firstObject.length; }

uint64_t cbw_record_take_result(uint8_t *out, uint64_t cap) {
    NSData *first = g_results.firstObject;
    if (!first || first.length > cap) return 0;
    [first getBytes:out length:first.length];
    [g_results removeObjectAtIndex:0];
    return first.length;
}

#pragma mark - Files

static void wait_for(AVAssetWriterInput *input, AVAssetWriter *writer, BOOL patient) {
    for (int i = 0; patient && i < 2000 && !input.readyForMoreMediaData && writer.status == AVAssetWriterStatusWriting; i++) usleep(1000);
}

static AVAssetWriter *new_writer(NSString *path, AVAssetWriterInput *input) {
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeQuickTimeMovie error:nil];
    writer.movieFragmentInterval = CMTimeMake(2, 1);
    input.expectsMediaDataInRealTime = YES;
    if (!writer || ![writer canAddInput:input]) return nil;
    [writer addInput:input];
    if (![writer startWriting]) return nil;
    [writer startSessionAtSourceTime:kCMTimeZero];
    return writer;
}

@interface CbwVideoFile : NSObject {
@public
    AVAssetWriter *writer;
    AVAssetWriterInput *input;
    AVAssetWriterInputPixelBufferAdaptor *adaptor;
    double last; // Time of the last picture written, -1 before the first
    id shown;    // The newest picture that belongs in the recording
}
@end

@implementation CbwVideoFile

- (instancetype)initWithPath:(NSString *)path width:(size_t)w height:(size_t)h fps:(int)fps {
    self = [super init];
    double rate = MIN(MAX((double)w * h * fps * 0.08, 8e6), 40e6);
    input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
        AVVideoCodecKey: AVVideoCodecTypeHEVC, AVVideoWidthKey: @(w), AVVideoHeightKey: @(h),
        AVVideoEncoderSpecificationKey: @{(id)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @YES},
        AVVideoColorPropertiesKey: @{AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                     AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                                     AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2},
        AVVideoCompressionPropertiesKey: @{AVVideoAverageBitRateKey: @(rate), AVVideoExpectedSourceFrameRateKey: @(fps),
                                           AVVideoMaxKeyFrameIntervalDurationKey: @2, AVVideoAllowFrameReorderingKey: @NO}}];
    adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input sourcePixelBufferAttributes:nil];
    writer = new_writer(path, input);
    last = -1;
    return writer ? self : nil;
}

- (void)append:(id)picture at:(double)t patient:(BOOL)patient {
    if (!picture || t <= last + 0.001) return;
    wait_for(input, writer, patient || g_wait_for_input);
    // Dropping a picture keeps memory flat when the encoder falls behind.
    if (!input.readyForMoreMediaData) return;
    if ([adaptor appendPixelBuffer:(__bridge CVPixelBufferRef)picture withPresentationTime:CMTimeMakeWithSeconds(t, 600000)]) last = t;
}
@end

// Sound is placed by counting samples: silence fills gaps and extra samples are dropped, so that the file never
// drifts from the screen.
@interface CbwSoundFile : NSObject {
@public
    AVAssetWriter *writer;
    AVAssetWriterInput *input;
    CMAudioFormatDescriptionRef format;
    int64_t written; // Frames in the file
    BOOL resync;     // Place the next buffer exactly: at the start and after a pause
}
@end

@implementation CbwSoundFile

- (instancetype)initWithPath:(NSString *)path {
    self = [super init];
    AudioStreamBasicDescription pcm = {.mSampleRate = RATE, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32, .mFramesPerPacket = 1, .mBytesPerFrame = 8, .mBytesPerPacket = 8};
    AudioChannelLayout stereo = {.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo};
    CMAudioFormatDescriptionCreate(NULL, &pcm, sizeof(stereo), &stereo, 0, NULL, NULL, &format);
    input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(RATE), AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @192000}
        sourceFormatHint:format];
    writer = new_writer(path, input);
    resync = YES;
    return writer ? self : nil;
}

- (void)dealloc { if (format) CFRelease(format); }

// Interleaved stereo floats, or silence when `samples` is NULL. What does not fit now is left out, and is
// filled with silence later.
- (void)write:(const float *)samples count:(int64_t)count patient:(BOOL)patient {
    static const float silence[4800 * 2];
    while (count > 0) {
        int64_t n = MIN(count, 4800);
        wait_for(input, writer, patient || g_wait_for_input);
        if (!input.readyForMoreMediaData) return;
        CMBlockBufferRef block = NULL;
        CMSampleBufferRef sample = NULL;
        CMBlockBufferCreateWithMemoryBlock(NULL, NULL, n * 8, NULL, NULL, 0, n * 8, kCMBlockBufferAssureMemoryNowFlag, &block);
        CMBlockBufferReplaceDataBytes(samples ? samples : silence, block, 0, n * 8);
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, format, n, CMTimeMake(written, RATE), NULL, &sample);
        BOOL ok = sample && [input appendSampleBuffer:sample];
        if (sample) CFRelease(sample);
        if (block) CFRelease(block);
        if (!ok) return;
        written += n;
        count -= n;
        if (samples) samples += n * 2;
    }
}

- (void)padTo:(double)t patient:(BOOL)patient { [self write:NULL count:llround(t * RATE) - written patient:patient]; }
@end

// Any linear PCM as interleaved stereo floats at 48 kHz, which is what both sources are asked for.
static NSData *stereo_floats(CMSampleBufferRef sample) {
    const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(sample));
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    if (!asbd || asbd->mFormatID != kAudioFormatLinearPCM || asbd->mSampleRate != RATE || !asbd->mChannelsPerFrame || frames <= 0) return nil;
    BOOL is_float = asbd->mFormatFlags & kAudioFormatFlagIsFloat;
    if (asbd->mBitsPerChannel != (is_float ? 32 : 16)) return nil;
    size_t size = 0;
    CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, &size, NULL, 0, NULL, NULL, 0, NULL);
    AudioBufferList *list = malloc(size);
    CMBlockBufferRef block = NULL;
    NSMutableData *out = nil;
    if (list && CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, NULL, list, size, NULL, NULL, 0, &block) == noErr) {
        out = [NSMutableData dataWithLength:frames * 8];
        float *to = out.mutableBytes;
        BOOL planar = asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved;
        for (int side = 0; side < 2; side++) {
            int channel = asbd->mChannelsPerFrame > 1 ? side : 0;
            const void *from = list->mBuffers[planar ? channel : 0].mData;
            size_t stride = planar ? 1 : asbd->mChannelsPerFrame, first = planar ? 0 : channel;
            for (CMItemCount i = 0; i < frames; i++)
                to[i * 2 + side] = is_float ? ((const float *)from)[first + i * stride] : ((const int16_t *)from)[first + i * stride] / 32768.0f;
        }
    }
    if (block) CFRelease(block);
    free(list);
    return out;
}

static void meter(NSData *samples) {
    const float *s = samples.bytes;
    size_t n = samples.length / 4;
    double sum = 0;
    for (size_t i = 0; i < n; i++) sum += (double)s[i] * s[i];
    double db = 10 * log10(sum / MAX(n, 1) + 1e-12);
    atomic_store(&g_level, (unsigned)lround(MIN(MAX((db + 50) / 50, 0), 1) * 1000));
}

#pragma mark - Pointer shapes

#define SHAPE_SIDE 32

static BOOL cursor_picture(NSCursor *cursor, uint8_t out[SHAPE_SIDE * SHAPE_SIDE * 4]) {
    CGImageRef image = [cursor.image CGImageForProposedRect:NULL context:nil hints:nil];
    if (!image) return NO;
    memset(out, 0, SHAPE_SIDE * SHAPE_SIDE * 4);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(out, SHAPE_SIDE, SHAPE_SIDE, 8, SHAPE_SIDE * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(c, CGRectMake(0, 0, SHAPE_SIDE, SHAPE_SIDE), image);
    CGContextRelease(c);
    CGColorSpaceRelease(space);
    return YES;
}

// macOS does not say which cursor is shown, so compare how it looks and where it points. Main thread only.
static NSString *shape_of(NSCursor *cursor) {
    static NSArray<NSArray *> *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *named = @[@[@"arrow", NSCursor.arrowCursor], @[@"text", NSCursor.IBeamCursor], @[@"text", NSCursor.IBeamCursorForVerticalLayout],
            @[@"hand", NSCursor.pointingHandCursor], @[@"cross", NSCursor.crosshairCursor],
            @[@"resize_h", NSCursor.columnResizeCursor], @[@"resize_h", [NSCursor columnResizeCursorInDirections:NSHorizontalDirectionsRight]],
            @[@"resize_v", NSCursor.rowResizeCursor], @[@"grab", NSCursor.openHandCursor], @[@"grab", NSCursor.closedHandCursor]];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations" // Many apps still show the old resize cursors
        named = [named arrayByAddingObjectsFromArray:@[@[@"resize_h", NSCursor.resizeLeftRightCursor], @[@"resize_v", NSCursor.resizeUpDownCursor]]];
#pragma clang diagnostic pop
        NSMutableArray *made = [NSMutableArray array];
        for (NSArray *pair in named) {
            uint8_t picture[SHAPE_SIDE * SHAPE_SIDE * 4];
            NSCursor *c = pair[1];
            if (cursor_picture(c, picture))
                [made addObject:@[pair[0], [NSData dataWithBytes:picture length:sizeof(picture)],
                                  [NSValue valueWithPoint:c.hotSpot], [NSValue valueWithSize:c.image.size]]];
        }
        known = made;
    });
    uint8_t picture[SHAPE_SIDE * SHAPE_SIDE * 4];
    if (!cursor || !cursor_picture(cursor, picture)) return @"other";
    NSString *best = @"other";
    double closest = 8; // Mean difference for each byte that still counts as the same picture
    for (NSArray *k in known) {
        NSPoint hot = [k[2] pointValue];
        NSSize size = [k[3] sizeValue];
        if (hypot(hot.x - cursor.hotSpot.x, hot.y - cursor.hotSpot.y) > 3 || fabs(size.width - cursor.image.size.width) > 3 ||
            fabs(size.height - cursor.image.size.height) > 3) continue;
        const uint8_t *other = [k[1] bytes];
        double sum = 0;
        for (size_t i = 0; i < sizeof(picture); i++) sum += abs(picture[i] - other[i]);
        if (sum / sizeof(picture) < closest) { closest = sum / sizeof(picture); best = k[0]; }
    }
    return best;
}

#pragma mark - A recording

typedef struct { size_t w, h; CGRect source; } Geometry;

// Even pixel sizes, with a source rectangle that matches them exactly so that nothing is scaled.
static Geometry geometry(CGRect points, double scale) {
    size_t w = (size_t)floor(points.size.width * scale) & ~(size_t)1, h = (size_t)floor(points.size.height * scale) & ~(size_t)1;
    return (Geometry){w, h, CGRectMake(points.origin.x, points.origin.y, w / scale, h / scale)};
}

typedef struct { double from, to; } Span;

@interface CbwRecording : NSObject <SCStreamOutput, SCStreamDelegate, AVCaptureVideoDataOutputSampleBufferDelegate,
                                    AVCaptureAudioDataOutputSampleBufferDelegate> {
@public
    // Set before capture starts.
    NSString *folder;
    dev_t dev;
    ino_t ino;
    size_t width, height;
    double scale;
    int fps;
    BOOL wantCamera, wantMic, wantSystem;

    double t0; // Host time of the first screen picture, or < 0
    BOOL ending, over;
    Span *pauses;
    size_t pauseCount;

    CbwVideoFile *screen, *camera;
    CbwSoundFile *mic, *system;
    id latest;      // The newest screen picture, also one taken during a pause
    BOOL resumed;   // A picture is owed at resumeTime
    double resumeTime;
    id cameraEarly; // The newest camera picture before time 0
    NSMutableArray<NSArray *> *early; // Sound from before time 0: file, buffer, host time

    int logFile;
    BOOL havePointer, moveWritten;
    double px, py, restAt, moveAt; // moveAt: the latest time written for a move
    NSString *shape, *shapeWritten;
    CGRect area;    // The recorded area in points from the top left of the main screen
    CGRect inVideo; // Where that area is in the video, 0 to 1

    double lastDiskCheck, waitingSince;
    CGWindowID window;
    CGDirectDisplayID display;

    SCStream *stream;
    SCStream *soundStream; // Only when recording a window
    AVCaptureSession *micSession, *cameraSession;
    CMClockRef screenClock;
    dispatch_source_t ticker, pointerTimer, cursorTimer;
    NSArray *monitors; // Main thread only
    id<NSObject> awake;
}
@end

static CbwRecording *g_current; // On g_q

// Starting and stopping a capture session blocks. One queue, so that a stop can never overtake its start.
static dispatch_queue_t device_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("cbw.record.devices", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static AVCaptureAudioDataOutput *sound_output(id<AVCaptureAudioDataOutputSampleBufferDelegate> to);
static AVCaptureSession *session_for(AVCaptureDevice *device, AVCaptureOutput *output);

@implementation CbwRecording

- (instancetype)init {
    self = [super init];
    t0 = -1;
    logFile = -1;
    inVideo = CGRectMake(0, 0, 1, 1);
    shape = @"arrow";
    early = [NSMutableArray array];
    return self;
}

- (void)dealloc {
    free(pauses);
    if (logFile >= 0) close(logFile);
    if (screenClock) CFRelease(screenClock);
}

- (NSDictionary *)info:(double)seconds {
    NSString *name = folder.lastPathComponent.stringByDeletingPathExtension;
    BOOL ended = over;
    return @{@"version": @1, @"w": @(width), @"h": @(height), @"scale": @(scale), @"fps": @(fps), @"seconds": @(seconds),
             @"camera": @((BOOL)(ended ? camera != nil : wantCamera)), @"mic": @(wantMic), @"system": @(wantSystem), @"name": name};
}

- (void)writeJSON:(id)value to:(NSString *)name {
    [[NSJSONSerialization dataWithJSONObject:value options:0 error:nil]
        writeToFile:[folder stringByAppendingPathComponent:name] atomically:YES];
}

// Makes the folder and its first files. Returns why it could not, or nil.
- (NSString *)prepareAt:(NSString *)wanted {
    if (![wanted.pathExtension isEqualToString:@"cbwrec"]) {
        NSDateFormatter *date = [NSDateFormatter new];
        date.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        date.dateFormat = @"yyyy-MM-dd 'at' HH.mm.ss";
        wanted = [wanted stringByAppendingPathComponent:[NSString stringWithFormat:@"Recording %@.cbwrec", [date stringFromDate:NSDate.date]]];
    }
    NSString *parent = wanted.stringByDeletingLastPathComponent, *base = wanted.lastPathComponent.stringByDeletingPathExtension;
    [NSFileManager.defaultManager createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil];
    if (g_free_bytes(parent) < g_min_free) return @"The disk is almost full. Free at least 2 GB, then record again.";
    for (int i = 1; i < 1000; i++) {
        NSString *path = i == 1 ? wanted : [parent stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d.cbwrec", base, i]];
        if (mkdir(path.fileSystemRepresentation, 0755) == 0) { folder = path; break; }
        if (errno != EEXIST) break;
    }
    struct stat st;
    if (!folder || stat(folder.fileSystemRepresentation, &st) != 0) return @"The recording folder could not be created.";
    dev = st.st_dev;
    ino = st.st_ino;
    logFile = open([folder stringByAppendingPathComponent:@"pointer.log"].fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (wantMic) mic = [[CbwSoundFile alloc] initWithPath:[folder stringByAppendingPathComponent:@"mic.mov"]];
    if (wantSystem) system = [[CbwSoundFile alloc] initWithPath:[folder stringByAppendingPathComponent:@"system.mov"]];
    [self writeJSON:[self info:0] to:@"info.json"];
    if (logFile < 0 || (wantMic && !mic) || (wantSystem && !system)) {
        [self remove];
        return @"The recording files could not be created.";
    }
    return nil;
}

// Deletes the folder this recording made, and nothing that has since taken its place.
- (void)remove {
    for (AVAssetWriter *writer in [self writers]) [writer cancelWriting];
    struct stat st;
    if (folder && lstat(folder.fileSystemRepresentation, &st) == 0 && st.st_dev == dev && st.st_ino == ino)
        [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

#pragma mark Time

// Seconds of recording at a host time: what has passed since time 0 without the pauses.
- (double)map:(double)host {
    double t = host - t0;
    for (size_t i = 0; i < pauseCount; i++) t -= MAX(0, MIN(host, pauses[i].to) - MAX(t0, pauses[i].from));
    return t;
}

- (BOOL)isPaused:(double)host {
    for (size_t i = 0; i < pauseCount; i++) if (host >= pauses[i].from && host < pauses[i].to) return YES;
    return NO;
}

- (BOOL)pausedNow { return pauseCount && pauses[pauseCount - 1].to == NO_END; }

- (void)updateClock {
    if (g_current != self) return;
    double paused = 0;
    for (size_t i = 0; i < pauseCount; i++)
        if (pauses[i].to != NO_END) paused += MAX(0, pauses[i].to - MAX(t0, pauses[i].from));
    os_unfair_lock_lock(&g_clock_lock);
    g_clock.running = t0 >= 0 && !ending;
    g_clock.t0 = t0;
    g_clock.paused = paused;
    g_clock.pause_at = [self pausedNow] ? MAX(t0, pauses[pauseCount - 1].from) : 0;
    os_unfair_lock_unlock(&g_clock_lock);
}

- (void)pause:(double)host {
    if (ending || [self pausedNow]) return;
    if (t0 >= 0) {
        [self showResumed:[self map:host]];
        [self restEnds:[self map:host]];
    }
    Span *more = realloc(pauses, (pauseCount + 1) * sizeof(Span));
    if (!more) return;
    pauses = more;
    pauses[pauseCount++] = (Span){host, NO_END};
    [self updateClock];
}

- (void)resume:(double)host {
    if (ending || ![self pausedNow]) return;
    pauses[pauseCount - 1].to = host;
    if (mic) mic->resync = YES;
    if (system) system->resync = YES;
    if (t0 < 0) {
        if (latest) [self begin:host];
        return;
    }
    resumed = YES;
    resumeTime = [self map:host];
    if (havePointer) [self writeMove:resumeTime];
    [self writeShape:resumeTime];
    [self updateClock];
}

#pragma mark Pictures

// The screen only sends pictures when it changes: what was there at a resume is shown from then on.
- (void)showResumed:(double)t {
    if (!resumed || t <= resumeTime) return;
    screen->shown = latest;
    [screen append:latest at:resumeTime patient:NO];
    resumed = NO;
}

- (void)begin:(double)host {
    t0 = host;
    screen = [[CbwVideoFile alloc] initWithPath:[folder stringByAppendingPathComponent:@"screen.mov"] width:width height:height fps:fps];
    if (!screen) {
        t0 = -1;
        [self end:host note:@"The recording files could not be created."];
        return;
    }
    screen->shown = latest;
    [screen append:latest at:0 patient:YES];
    if (cameraEarly && camera) {
        camera->shown = cameraEarly;
        [camera append:cameraEarly at:0 patient:YES];
    }
    cameraEarly = nil;
    if (havePointer) [self writeMove:0];
    [self writeShape:0];
    for (NSArray *held in early) [self sound:held[0] samples:held[1] at:[held[2] doubleValue]];
    [early removeAllObjects];
    [self updateClock];
    finish(@{@"kind": @"started"});
}

- (void)screenPicture:(id)picture at:(double)host {
    if (over) return;
    if ([self isPaused:host]) {
        if (!ending) latest = picture;
        return;
    }
    if (t0 < 0) {
        latest = picture;
        if (!ending) [self begin:host];
        return;
    }
    double t = [self map:host];
    [self showResumed:t];
    resumed = NO;
    latest = screen->shown = picture;
    [screen append:picture at:t patient:NO];
}

- (void)cameraPicture:(CVImageBufferRef)picture at:(double)host {
    if (over) return;
    id held = (__bridge id)picture;
    if (t0 < 0) {
        if (![self isPaused:host]) cameraEarly = held;
    }
    if (!camera) {
        camera = [[CbwVideoFile alloc] initWithPath:[folder stringByAppendingPathComponent:@"camera.mov"]
            width:CVPixelBufferGetWidth(picture) & ~(size_t)1 height:CVPixelBufferGetHeight(picture) & ~(size_t)1 fps:30];
        if (!camera) return;
    }
    if (t0 < 0 || [self isPaused:host]) return;
    double t = [self map:host];
    if (t < 0) return;
    if (camera->last < 0) [camera append:held at:0 patient:NO]; // A camera that wakes late still starts at time 0
    camera->shown = held;
    [camera append:held at:t patient:NO];
}

#pragma mark Sound

- (void)sound:(CbwSoundFile *)file samples:(NSData *)samples at:(double)host {
    if (!file || over) return;
    if (t0 < 0) {
        [early addObject:@[file, samples, @(host)]];
        if (early.count > 300) [early removeObjectAtIndex:0];
        return;
    }
    const float *all = samples.bytes;
    int64_t count = samples.length / 8;
    double from = MAX(host, t0), end = host + (double)count / RATE;
    size_t i = 0;
    // Take the parts of the buffer that are not in a pause.
    while (from < end - 0.5 / RATE) {
        while (i < pauseCount && pauses[i].to <= from) i++;
        if (i < pauseCount && pauses[i].from <= from) { from = pauses[i].to; continue; }
        double to = i < pauseCount ? MIN(end, pauses[i].from) : end;
        int64_t first = llround((from - host) * RATE), last = MIN(llround((to - host) * RATE), count);
        [self place:file samples:all + first * 2 count:last - first at:llround([self map:from] * RATE)];
        from = to;
    }
}

- (void)place:(CbwSoundFile *)file samples:(const float *)samples count:(int64_t)count at:(int64_t)position {
    int64_t gap = position - file->written, slack = file->resync ? 0 : RATE * 15 / 1000;
    // Real gaps are filled as they happen, so this is a wrong time stamp and must not fill the disk.
    if (gap > RATE * 10) return;
    if (gap > slack) [file write:NULL count:gap patient:NO];
    else if (gap < -slack) { samples += -gap * 2; count += gap; }
    file->resync = NO;
    if (count > 0) [file write:samples count:count patient:NO];
}

#pragma mark Pointer

- (void)line:(NSString *)text {
    const char *s = [text stringByAppendingString:@"\n"].UTF8String;
    if (logFile >= 0) (void)write(logFile, s, strlen(s)); // Straight to the system, so a kill loses nothing
}

// A click is handled a moment after later positions were sampled, and the moves must stay in order.
- (void)writeMove:(double)t {
    moveAt = MAX(t, moveAt);
    [self line:[NSString stringWithFormat:@"m %.3f %.5f %.5f", moveAt, px, py]];
    moveWritten = YES;
}

// Writes the end of a rest, so that the pointer does not glide while it stood still.
- (void)restEnds:(double)t {
    if (!moveWritten && havePointer) [self writeMove:MIN(restAt, t)];
}

// x and y as in pointer.json.
- (void)move:(double)x y:(double)y at:(double)host {
    if (over) return;
    BOOL same = havePointer && fabs(x - px) < 1e-5 && fabs(y - py) < 1e-5;
    if (t0 < 0 || [self isPaused:host]) {
        if (!ending) { px = x; py = y; havePointer = YES; }
        return;
    }
    double t = [self map:host];
    if (t < 0) return;
    if (same && moveWritten) { moveWritten = NO; restAt = t; return; }
    if (same) { restAt = t; return; }
    [self restEnds:t];
    px = x;
    py = y;
    havePointer = YES;
    [self writeMove:t];
}

- (void)pointer:(CGPoint)at host:(double)host {
    double x = inVideo.origin.x + (at.x - area.origin.x) / area.size.width * inVideo.size.width;
    double y = inVideo.origin.y + (at.y - area.origin.y) / area.size.height * inVideo.size.height;
    if (isfinite(x) && isfinite(y)) [self move:x y:y at:host];
}

- (void)click:(CGPoint)at button:(int)button host:(double)host {
    if (over || t0 < 0 || [self isPaused:host] || [self map:host] < 0) return;
    [self pointer:at host:host];
    [self line:[NSString stringWithFormat:@"c %.3f %.5f %.5f %d", [self map:host], px, py, button]];
}

- (void)writeShape:(double)t {
    if ([shape isEqualToString:shapeWritten]) return;
    [self line:[NSString stringWithFormat:@"s %.3f %@", t, shape]];
    shapeWritten = shape;
}

- (void)shape:(NSString *)name host:(double)host {
    if (over || ending) return;
    shape = name;
    if (t0 >= 0 && ![self isPaused:host] && [self map:host] >= 0) [self writeShape:[self map:host]];
}

- (void)writePointer {
    NSString *path = [folder stringByAppendingPathComponent:@"pointer.log"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSMutableArray *moves = [NSMutableArray array], *clicks = [NSMutableArray array], *shapes = [NSMutableArray array];
    [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        (void)stop;
        NSArray<NSString *> *f = [line componentsSeparatedByString:@" "];
        if (f.count == 4 && [f[0] isEqualToString:@"m"])
            [moves addObject:@[@(f[1].doubleValue), @(f[2].doubleValue), @(f[3].doubleValue)]];
        else if (f.count == 5 && [f[0] isEqualToString:@"c"])
            [clicks addObject:@[@(f[1].doubleValue), @(f[2].doubleValue), @(f[3].doubleValue), @(f[4].intValue)]];
        else if (f.count == 3 && [f[0] isEqualToString:@"s"])
            [shapes addObject:@[@(f[1].doubleValue), f[2]]];
    }];
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"moves": moves, @"clicks": clicks, @"shapes": shapes} options:0 error:nil];
    if ([json writeToFile:[folder stringByAppendingPathComponent:@"pointer.json"] atomically:YES]) unlink(path.fileSystemRepresentation);
}

#pragma mark Keeping going and ending

// About ten times a second.
- (void)tick:(double)host {
    if (over || ending) return;
    if (host - lastDiskCheck >= 2) {
        lastDiskCheck = host;
        if (g_free_bytes(folder) < g_min_free) { [self end:host note:@"Recording stopped because the disk is almost full."]; return; }
    }
    for (AVAssetWriter *writer in [self writers]) {
        if (writer.status == AVAssetWriterStatusFailed) {
            [self end:host note:@"Recording stopped because it could not be written to the disk."];
            return;
        }
    }
    if ([self pausedNow]) { waitingSince = 0; return; }
    if (t0 < 0) {
        if (!waitingSince) waitingSince = host;
        else if (host - waitingSince > 10) [self end:host note:@"The screen sent no picture. A minimised window cannot be recorded."];
        return;
    }
    double t = [self map:host];
    if (t > resumeTime + 0.2) [self showResumed:t];
    // A still screen sends nothing, but the file must keep growing to survive a crash. The margin leaves room
    // for pictures that are still on their way.
    if (t - screen->last > 1.5) [screen append:screen->shown at:t - 0.5 patient:NO];
    if (camera && t - camera->last > 1.5) [camera append:camera->shown at:t - 0.5 patient:NO];
    // A sound source that went away leaves silence behind.
    for (CbwSoundFile *s in [self sounds])
        if (t - (double)s->written / RATE > 2) { [s padTo:t - 1 patient:NO]; s->resync = YES; }
}

- (NSArray<CbwSoundFile *> *)sounds {
    NSMutableArray *all = [NSMutableArray array];
    if (mic) [all addObject:mic];
    if (system) [all addObject:system];
    return all;
}

- (NSArray<AVAssetWriter *> *)writers {
    NSMutableArray *all = [NSMutableArray array];
    for (CbwSoundFile *s in [self sounds]) [all addObject:s->writer];
    if (screen) [all addObject:screen->writer];
    if (camera) [all addObject:camera->writer];
    return all;
}

// The one way out: everything is cut at `host`, then the files are closed.
- (void)end:(double)host note:(NSString *)note {
    if (ending || over) return;
    __attribute__((objc_precise_lifetime)) CbwRecording *keep = self; // g_current may be the last reference
    if (![self pausedNow]) [self pause:host];
    ending = YES;
    if (g_current == self) {
        g_current = nil;
        os_unfair_lock_lock(&g_clock_lock);
        g_clock.running = NO;
        os_unfair_lock_unlock(&g_clock_lock);
        atomic_store(&g_level, 0);
    }
    if (t0 < 0) {
        over = YES;
        [self stopCapture];
        [self remove];
        failed(note ?: @"Stopped before anything was recorded.");
        return;
    }
    // Sound and camera from just before the end are still on their way, so capture runs a moment longer.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), queue(), ^{
        [self stopCapture];
        [self close:note];
    });
}

- (void)close:(NSString *)note {
    if (over) return;
    over = YES;
    double seconds = MAX([self map:pauses[pauseCount - 1].from], 1.0 / fps);
    CMTime end = CMTimeMakeWithSeconds(seconds, 600000);
    [screen append:screen->shown at:seconds - 1.0 / fps patient:YES];
    if (camera) [camera append:camera->shown at:seconds - 1.0 / 30 patient:YES];
    [self restEnds:seconds];

    // A camera that only ran during pauses has nothing to show.
    if (camera && camera->last < 0) {
        [camera->writer cancelWriting];
        camera = nil;
    }

    for (CbwSoundFile *f in [self sounds]) [f padTo:seconds patient:YES];
    NSArray<AVAssetWriter *> *writers = [self writers];
    dispatch_group_t group = dispatch_group_create();
    for (AVAssetWriter *writer in writers) {
        if (writer.status != AVAssetWriterStatusWriting) continue;
        for (AVAssetWriterInput *input in writer.inputs) [input markAsFinished];
        [writer endSessionAtSourceTime:end];
        dispatch_group_enter(group);
        [writer finishWritingWithCompletionHandler:^{ dispatch_group_leave(group); }];
    }
    dispatch_group_notify(group, queue(), ^{
        NSString *why = note;
        for (AVAssetWriter *writer in writers)
            if (writer.status != AVAssetWriterStatusCompleted && !why)
                why = @"Part of the recording could not be written. What was saved may be shorter.";
        [self writePointer];
        [self writeJSON:[self info:seconds] to:@"info.json"];
        NSMutableDictionary *saved = [@{@"kind": @"saved", @"folder": self->folder, @"seconds": @(seconds)} mutableCopy];
        saved[@"note"] = why;
        finish(saved);
    });
}

- (void)discard {
    __attribute__((objc_precise_lifetime)) CbwRecording *keep = self;
    ending = YES;
    [self stopCapture];
    if (g_current == self) {
        g_current = nil;
        os_unfair_lock_lock(&g_clock_lock);
        g_clock.running = NO;
        os_unfair_lock_unlock(&g_clock_lock);
        atomic_store(&g_level, 0);
    }
    if (!over) { over = YES; [self remove]; }
}

#pragma mark Capture

static double host_seconds(CMSampleBufferRef sample, CMClockRef clock) {
    CMTime t = CMSampleBufferGetPresentationTimeStamp(sample);
    if (clock) t = CMSyncConvertTime(t, clock, CMClockGetHostTimeClock());
    return CMTimeGetSeconds(t);
}

- (void)stream:(SCStream *)from didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (!CMSampleBufferDataIsReady(sample)) return;
    double host = host_seconds(sample, from && from == soundStream ? from.synchronizationClock : screenClock);
    if (type == SCStreamOutputTypeAudio) {
        NSData *samples = stereo_floats(sample);
        if (samples) [self sound:system samples:samples at:host];
        return;
    }
    if (type != SCStreamOutputTypeScreen) return;
    NSDictionary *info = [(__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false) firstObject];
    NSNumber *status = info[SCStreamFrameInfoStatus];
    CVImageBufferRef picture = CMSampleBufferGetImageBuffer(sample);
    if (!picture || (status && status.integerValue != SCFrameStatusComplete && status.integerValue != SCFrameStatusStarted)) return;
    // A still screen may hand over a picture that was drawn long ago.
    if (t0 < 0 && host < g_now() - 1) host = g_now();
    // A window that changed size is fitted inside the video, so the pointer must follow.
    NSDictionary *content = info[SCStreamFrameInfoContentRect];
    CGRect rect;
    if (window && content && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)content, &rect)) {
        double k = [info[SCStreamFrameInfoScaleFactor] doubleValue] ?: 1;
        inVideo = CGRectMake(rect.origin.x * k / width, rect.origin.y * k / height, rect.size.width * k / width, rect.size.height * k / height);
    }
    [self screenPicture:(__bridge id)picture at:host];
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample fromConnection:(AVCaptureConnection *)connection {
    (void)output; (void)connection;
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (!format || over) return;
    if (CMFormatDescriptionGetMediaType(format) == kCMMediaType_Audio) {
        NSData *samples = stereo_floats(sample);
        if (!samples) return;
        meter(samples);
        [self sound:mic samples:samples at:host_seconds(sample, micSession.synchronizationClock)];
    } else {
        CVImageBufferRef picture = CMSampleBufferGetImageBuffer(sample);
        if (picture) [self cameraPicture:picture at:host_seconds(sample, cameraSession.synchronizationClock)];
    }
}

- (void)stream:(SCStream *)from didStopWithError:(NSError *)error {
    dispatch_async(queue(), ^{
        if (from && from == self->soundStream && error.code != SCStreamErrorUserStopped) return; // The picture goes on, with silence
        NSString *note = error.code == SCStreamErrorUserStopped ? @"Recording was stopped from the menu bar."
            : [NSString stringWithFormat:@"Recording stopped because macOS ended the screen capture. %@", error.localizedDescription];
        [self end:g_now() note:note];
    });
}

// The window's place on screen, or NO once it is gone.
static BOOL window_bounds(CGWindowID window, CGRect *out) {
    const void *ids[] = {(const void *)(uintptr_t)window};
    CFArrayRef wanted = CFArrayCreate(NULL, ids, 1, NULL);
    NSArray *found = CFBridgingRelease(CGWindowListCreateDescriptionFromArray(wanted));
    CFRelease(wanted);
    NSDictionary *bounds = found.firstObject[(__bridge id)kCGWindowBounds];
    return bounds && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bounds, out);
}

- (void)samplePointer {
    if (over || ending) return;
    CGEventRef event = CGEventCreate(NULL);
    if (!event) return;
    CGPoint at = CGEventGetLocation(event);
    CFRelease(event);
    if (window) {
        CGRect bounds;
        if (window_bounds(window, &bounds)) area = bounds;
    }
    [self pointer:at host:g_now()];
}

- (void)watch {
    if (over || ending) return;
    CGRect bounds;
    if (window && !window_bounds(window, &bounds)) [self end:g_now() note:@"Recording stopped because the window was closed."];
    else if (!window && !CGDisplayIsOnline(display)) [self end:g_now() note:@"Recording stopped because the screen was disconnected."];
    else [self tick:g_now()];
}

static dispatch_source_t every(double seconds, dispatch_queue_t on, dispatch_block_t block) {
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, on);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, (uint64_t)(seconds * NSEC_PER_SEC), NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, block);
    dispatch_resume(timer);
    return timer;
}

- (void)startWatching {
    awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityIdleDisplaySleepDisabled
                                                        reason:@"Recording the screen"];
    __weak CbwRecording *weak = self;
    ticker = every(0.1, queue(), ^{ [weak watch]; });
    pointerTimer = every(1.0 / 60, queue(), ^{ [weak samplePointer]; });
    cursorTimer = every(0.1, dispatch_get_main_queue(), ^{
        NSString *name = shape_of(NSCursor.currentSystemCursor);
        dispatch_async(queue(), ^{ [weak shape:name host:g_now()]; });
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        CbwRecording *me = weak;
        if (!me) return; // A stop queues the removal after this
        void (^down)(NSEvent *) = ^(NSEvent *event) {
            CGEventRef cg = event.CGEvent;
            if (!cg) return;
            CGPoint at = CGEventGetLocation(cg);
            int button = event.type == NSEventTypeLeftMouseDown ? 0 : event.type == NSEventTypeRightMouseDown ? 1 : 2;
            double when = event.timestamp; // The same clock as the host time
            dispatch_async(queue(), ^{ [weak click:at button:button host:when]; });
        };
        NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
        NSMutableArray *added = [NSMutableArray array];
        id global = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:down];
        id local = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) { down(event); return event; }];
        if (global) [added addObject:global];
        if (local) [added addObject:local];
        me->monitors = added;
    });
}

- (void)stopCapture {
    if (ticker) dispatch_source_cancel(ticker);
    if (pointerTimer) dispatch_source_cancel(pointerTimer);
    if (cursorTimer) dispatch_source_cancel(cursorTimer);
    ticker = pointerTimer = cursorTimer = nil;
    [stream stopCaptureWithCompletionHandler:nil];
    [soundStream stopCaptureWithCompletionHandler:nil];
    stream = soundStream = nil;
    AVCaptureSession *a = micSession, *b = cameraSession;
    micSession = cameraSession = nil;
    if (a || b) dispatch_async(device_queue(), ^{ [a stopRunning]; [b stopRunning]; });
    if (awake) [NSProcessInfo.processInfo endActivity:awake];
    awake = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (id monitor in self->monitors) [NSEvent removeMonitor:monitor];
        self->monitors = nil;
    });
}

// Camera and microphone first: they only start to matter once the first screen picture arrives.
- (NSString *)startDevices:(NSString *)micID camera:(NSString *)cameraID {
    if (wantMic) {
        micSession = session_for([AVCaptureDevice deviceWithUniqueID:micID], sound_output(self));
        if (!micSession) return @"The microphone you picked could not be opened.";
    }
    if (wantCamera) {
        AVCaptureVideoDataOutput *output = [AVCaptureVideoDataOutput new];
        output.alwaysDiscardsLateVideoFrames = YES;
        output.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
        [output setSampleBufferDelegate:self queue:queue()];
        cameraSession = session_for([AVCaptureDevice deviceWithUniqueID:cameraID], output);
        if (!cameraSession) return @"The camera you picked could not be opened.";
    }
    AVCaptureSession *a = micSession, *b = cameraSession;
    dispatch_async(device_queue(), ^{
        [a startRunning];
        [b startRunning];
    });
    return nil;
}

@end

#pragma mark - Listening before recording

static atomic_uint g_listen_turn;      // Each listen call takes the next; an older one no longer counts
static AVCaptureSession *g_listening;  // On device_queue
static id g_listener;                  // On device_queue

@interface CbwListener : NSObject <AVCaptureAudioDataOutputSampleBufferDelegate> {
@public
    unsigned turn;
}
@end

@implementation CbwListener
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample fromConnection:(AVCaptureConnection *)connection {
    (void)output; (void)connection;
    if (turn != atomic_load(&g_listen_turn) || g_current) return;
    NSData *samples = stereo_floats(sample);
    if (samples) meter(samples);
}
@end

static AVCaptureAudioDataOutput *sound_output(id<AVCaptureAudioDataOutputSampleBufferDelegate> to) {
    AVCaptureAudioDataOutput *output = [AVCaptureAudioDataOutput new];
    output.audioSettings = @{AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(RATE), AVNumberOfChannelsKey: @2,
        AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsNonInterleaved: @NO};
    [output setSampleBufferDelegate:to queue:queue()];
    return output;
}

static AVCaptureSession *session_for(AVCaptureDevice *device, AVCaptureOutput *output) {
    AVCaptureDeviceInput *input = device ? [AVCaptureDeviceInput deviceInputWithDevice:device error:nil] : nil;
    AVCaptureSession *session = [AVCaptureSession new];
    if (!input || ![session canAddInput:input]) return nil;
    [session addInput:input];
    if (![session canAddOutput:output]) return nil;
    [session addOutput:output];
    return session;
}

static BOOL real_mic_allowed(void) { return [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized; }
static BOOL (*g_mic_allowed)(void) = real_mic_allowed;
static AVCaptureSession *real_mic_session(NSString *mic, id<AVCaptureAudioDataOutputSampleBufferDelegate> to) {
    return session_for([AVCaptureDevice deviceWithUniqueID:mic], sound_output(to));
}
static AVCaptureSession *(*g_mic_session)(NSString *, id<AVCaptureAudioDataOutputSampleBufferDelegate>) = real_mic_session;

static void listen_to(NSString *mic) {
    unsigned turn = atomic_fetch_add(&g_listen_turn, 1) + 1;
    // After any sound still on its way, so that the meter ends at rest.
    dispatch_async(queue(), ^{ if (!g_current) atomic_store(&g_level, 0); });
    dispatch_async(device_queue(), ^{
        [g_listening stopRunning];
        g_listening = nil;
        g_listener = nil;
        // Opening a microphone that was never allowed would show the macOS prompt.
        if (!mic.length || turn != atomic_load(&g_listen_turn) || !g_mic_allowed()) return;
        CbwListener *listener = [CbwListener new];
        listener->turn = turn;
        g_listening = g_mic_session(mic, listener);
        g_listener = listener;
        [g_listening startRunning];
    });
}

#pragma mark - Public

void cbw_record_listen(const uint8_t *mic, uint64_t len) {
    NSString *name = len ? [[NSString alloc] initWithBytes:mic length:len encoding:NSUTF8StringEncoding] : nil;
    listen_to(name ?: @"");
}

// Replaces the current recording. Returns why it could not, or nil.
static NSString *make_current(CbwRecording *r, NSString *folder) {
    if (g_current) return @"A recording is already running.";
    NSString *why = [r prepareAt:folder];
    if (!why) g_current = r;
    return why;
}

// The whole screen's filter without this app, whose own sounds are not wanted either.
static SCContentFilter *without_me(SCDisplay *display, SCShareableContent *content) {
    NSMutableArray *mine = [NSMutableArray array];
    for (SCRunningApplication *app in content.applications) if (app.processID == getpid()) [mine addObject:app];
    return [[SCContentFilter alloc] initWithDisplay:display excludingApplications:mine exceptingWindows:@[]];
}

// A window's own capture only hears the app it belongs to, so the Mac's sound comes from a second one.
static NSString *add_sound_stream(CbwRecording *r, SCShareableContent *content) {
    SCDisplay *display = content.displays.firstObject;
    if (!display) return @"The Mac sound could not be recorded.";
    SCStreamConfiguration *config = [SCStreamConfiguration new];
    config.width = config.height = 2;
    config.minimumFrameInterval = CMTimeMake(1, 1);
    config.capturesAudio = YES;
    config.sampleRate = RATE;
    config.channelCount = 2;
    config.excludesCurrentProcessAudio = YES;
    SCStream *stream = [[SCStream alloc] initWithFilter:without_me(display, content) configuration:config delegate:r];
    if (![stream addStreamOutput:r type:SCStreamOutputTypeAudio sampleHandlerQueue:queue() error:nil]) return @"The Mac sound could not be recorded.";
    r->soundStream = stream;
    [stream startCaptureWithCompletionHandler:^(NSError *e) {
        dispatch_async(queue(), ^{
            if (r->ending || r->over) [stream stopCaptureWithCompletionHandler:nil];
            else if (e) [r end:g_now() note:[NSString stringWithFormat:@"The Mac sound could not be recorded. %@", e.localizedDescription]];
        });
    }];
    return nil;
}

// What can only be known once the shareable content is here.
static void start_stream(CbwRecording *r, SCShareableContent *content, NSDictionary *setup) {
    SCContentFilter *filter = nil;
    CGRect points = CGRectZero;
    uint32_t window = [setup[@"window"] unsignedIntValue];
    if (window) {
        for (SCWindow *w in content.windows) if (w.windowID == window) {
            filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:w];
            r->area = w.frame;
            points = CGRectMake(0, 0, filter.contentRect.size.width, filter.contentRect.size.height);
        }
        r->window = window;
    } else {
        NSUInteger index = [setup[@"screen"] unsignedIntegerValue];
        if (index < content.displays.count) {
            SCDisplay *display = content.displays[index];
            filter = without_me(display, content);
            CGRect all = CGRectMake(0, 0, display.frame.size.width, display.frame.size.height);
            points = [setup[@"w"] doubleValue] > 0
                ? CGRectIntersection(all, CGRectMake([setup[@"x"] doubleValue], [setup[@"y"] doubleValue], [setup[@"w"] doubleValue], [setup[@"h"] doubleValue]))
                : all;
            r->display = display.displayID;
        }
    }
    double scale = filter.pointPixelScale;
    Geometry g = geometry(points, scale);
    if (!filter || g.w < 64 || g.h < 64) {
        [r discard];
        failed(window ? @"That window is no longer there, or it is too small to record." : @"That screen or area cannot be recorded.");
        return;
    }
    if (!window) r->area = CGRectOffset(g.source, CGDisplayBounds(r->display).origin.x, CGDisplayBounds(r->display).origin.y);

    r->width = g.w;
    r->height = g.h;
    r->scale = scale;
    [r writeJSON:[r info:0] to:@"info.json"];

    SCStreamConfiguration *config = [SCStreamConfiguration new];
    config.width = g.w;
    config.height = g.h;
    if (!window) config.sourceRect = g.source;
    // A little under 1/fps, or frames that arrive a moment early are left out.
    config.minimumFrameInterval = CMTimeMake(1000, r->fps * 1050);
    config.pixelFormat = kCVPixelFormatType_32BGRA;
    config.colorSpaceName = kCGColorSpaceSRGB;
    config.showsCursor = NO;
    config.ignoreShadowsSingleWindow = YES;
    config.queueDepth = 8;
    config.captureResolution = SCCaptureResolutionBest;
    config.capturesAudio = r->wantSystem && !window;
    config.sampleRate = RATE;
    config.channelCount = 2;
    config.excludesCurrentProcessAudio = YES;

    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:r];
    NSError *error = nil;
    BOOL ok = [stream addStreamOutput:r type:SCStreamOutputTypeScreen sampleHandlerQueue:queue() error:&error];
    if (ok && config.capturesAudio) ok = [stream addStreamOutput:r type:SCStreamOutputTypeAudio sampleHandlerQueue:queue() error:&error];
    NSString *why = ok ? [r startDevices:setup[@"mic"] camera:setup[@"camera"]] : @"The screen capture could not be set up.";
    if (!why && window && r->wantSystem) why = add_sound_stream(r, content);
    if (why) {
        [r discard];
        failed(why);
        return;
    }
    r->stream = stream;
    [r startWatching];
    [stream startCaptureWithCompletionHandler:^(NSError *e) {
        dispatch_async(queue(), ^{
            if (r->ending || r->over) {
                [stream stopCaptureWithCompletionHandler:nil]; // Ended while it was starting
            } else if (e) {
                [r end:g_now() note:[NSString stringWithFormat:@"The screen could not be recorded. %@", e.localizedDescription]];
            } else if (stream.synchronizationClock) {
                r->screenClock = (CMClockRef)CFRetain(stream.synchronizationClock);
            }
        });
    }];
}

uint32_t cbw_record_allowed(void) {
    AVAuthorizationStatus mic = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    AVAuthorizationStatus camera = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    return (CGPreflightScreenCaptureAccess() ? 1u : 0) | (mic == AVAuthorizationStatusAuthorized ? 2u : 0) |
           (camera == AVAuthorizationStatusAuthorized ? 4u : 0) | (mic == AVAuthorizationStatusNotDetermined ? 8u : 0) |
           (camera == AVAuthorizationStatusNotDetermined ? 16u : 0);
}

void cbw_record_ask(uint32_t what) {
    // macOS kills an app that asks without saying why in its Info.plist, as a bare development build would.
    NSString *key = what == 2 ? @"NSCameraUsageDescription" : @"NSMicrophoneUsageDescription";
    if ((what != 1 && what != 2) || ![NSBundle.mainBundle objectForInfoDictionaryKey:key]) {
        finish(@{@"kind": @"allowed"});
        return;
    }
    [AVCaptureDevice requestAccessForMediaType:what == 2 ? AVMediaTypeVideo : AVMediaTypeAudio completionHandler:^(BOOL granted) {
        (void)granted;
        finish(@{@"kind": @"allowed"});
    }];
}

void cbw_record_open_privacy_settings(uint32_t what) {
    NSString *pane = what == 1 ? @"Privacy_Microphone" : what == 2 ? @"Privacy_Camera" : @"Privacy_ScreenCapture";
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:[@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:pane]]];
}

static NSArray *devices(AVMediaType media, NSArray<AVCaptureDeviceType> *types) {
    AVCaptureDevice *first = [AVCaptureDevice defaultDeviceWithMediaType:media];
    NSMutableArray *out = [NSMutableArray array];
    for (AVCaptureDevice *d in [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types mediaType:media
                                    position:AVCaptureDevicePositionUnspecified].devices) {
        NSDictionary *entry = @{@"id": d.uniqueID, @"name": d.localizedName};
        if ([d.uniqueID isEqualToString:first.uniqueID]) [out insertObject:entry atIndex:0];
        else [out addObject:entry];
    }
    return out;
}

void cbw_record_list_devices(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        finish(@{@"kind": @"devices",
                 @"mics": devices(AVMediaTypeAudio, @[AVCaptureDeviceTypeMicrophone]),
                 @"cameras": devices(AVMediaTypeVideo, @[AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternal,
                                                         AVCaptureDeviceTypeContinuityCamera])});
    });
}

void cbw_record_start(const uint8_t *setup, uint64_t len) {
    listen_to(@""); // Before the recording opens the microphone, on the same queue
    NSDictionary *s = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:setup length:len] options:0 error:nil];
    if (![s isKindOfClass:NSDictionary.class] || ![s[@"folder"] isKindOfClass:NSString.class] || ![s[@"folder"] length]) {
        failed(@"The recording settings could not be read.");
        return;
    }
    NSString *mic = [s[@"mic"] isKindOfClass:NSString.class] ? s[@"mic"] : @"";
    NSString *camera = [s[@"camera"] isKindOfClass:NSString.class] ? s[@"camera"] : @"";
    uint32_t allowed = cbw_record_allowed();
    NSString *why = !(allowed & 1) ? @"Allow screen recording for this app in System Settings, then try again."
        : mic.length && !(allowed & 2) ? @"Allow the microphone for this app in System Settings, or record without it."
        : camera.length && !(allowed & 4) ? @"Allow the camera for this app in System Settings, or record without it." : nil;
    if (why) { failed(why); return; }

    CbwRecording *r = [CbwRecording new];
    r->wantMic = mic.length > 0;
    r->wantCamera = camera.length > 0;
    r->wantSystem = [s[@"system_sound"] boolValue];
    r->fps = (int)MIN(MAX([s[@"fps"] intValue] ?: 60, 1), 60);
    r->width = r->height = 64; // Until the screen is known
    r->scale = 1;
    dispatch_async(queue(), ^{
        NSString *no = make_current(r, s[@"folder"]);
        if (no) { failed(no); return; }
        [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:NO
            completionHandler:^(SCShareableContent *content, NSError *error) {
            dispatch_async(queue(), ^{
                if (r->ending || r->over) return; // Stopped or discarded while starting
                if (!content) {
                    [r discard];
                    failed([NSString stringWithFormat:@"The screen could not be recorded. %@", error.localizedDescription]);
                    return;
                }
                start_stream(r, content, s);
            });
        }];
    });
}

void cbw_record_pause(uint32_t on) {
    double now = g_now();
    dispatch_async(queue(), ^{
        if (on) [g_current pause:now];
        else [g_current resume:now];
    });
}

void cbw_record_stop(void) {
    double now = g_now();
    dispatch_async(queue(), ^{ [g_current end:now note:nil]; });
}

void cbw_record_discard(void) {
    dispatch_async(queue(), ^{ [g_current discard]; });
}

uint64_t cbw_record_elapsed(void) {
    os_unfair_lock_lock(&g_clock_lock);
    double t = 0;
    if (g_clock.running) t = (g_clock.pause_at ? g_clock.pause_at : g_now()) - g_clock.t0 - g_clock.paused;
    os_unfair_lock_unlock(&g_clock_lock);
    return (uint64_t)(MAX(t, 0) * 1000);
}

uint32_t cbw_record_level(void) { return atomic_load(&g_level); }
