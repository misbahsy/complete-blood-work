// Run: clang -fobjc-arc -Wall -Wextra -framework AppKit -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework ScreenCaptureKit -framework VideoToolbox native/record_mac_tests.m -o build/record_tests && build/record_tests DIR
// Nothing here asks macOS for a permission or captures anything: made-up sample buffers go through the real writers.
#include "record_mac.m"

#include <mach/mach.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations" // The plain track and duration properties are enough here

#define CHECK(ok) do { if (!(ok)) { fprintf(stderr, "failed: %s (line %d)\n", #ok, __LINE__); exit(1); } } while (0)
#define NEAR(a, b, by) do { double a_ = (a), b_ = (b); if (!(fabs(a_ - b_) <= (by))) { \
    fprintf(stderr, "failed: %s = %f, wanted %f (line %d)\n", #a, a_, b_, __LINE__); exit(1); } } while (0)

extern char **environ;

void cbw_shell_send_event(uint8_t byte) { (void)byte; }

static NSString *g_dir;
static double g_fake = 1000;
static double fake_now(void) { return g_fake; }
static uint64_t g_fake_free = UINT64_MAX;
static uint64_t fake_free(NSString *folder) { (void)folder; return g_fake_free; }

#pragma mark - Made-up input

static CVPixelBufferRef picture(size_t w, size_t h, int gray) {
    CVPixelBufferRef p = NULL;
    CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}}, &p);
    CVPixelBufferLockBaseAddress(p, 0);
    memset(CVPixelBufferGetBaseAddress(p), gray, CVPixelBufferGetBytesPerRow(p) * h);
    CVPixelBufferUnlockBaseAddress(p, 0);
    return p;
}

static CMSampleBufferRef video_sample(size_t w, size_t h, int gray, double host) {
    CVPixelBufferRef p = picture(w, h, gray);
    CMVideoFormatDescriptionRef format = NULL;
    CMVideoFormatDescriptionCreateForImageBuffer(NULL, p, &format);
    CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimeMakeWithSeconds(host, 1000000000), kCMTimeInvalid};
    CMSampleBufferRef s = NULL;
    CMSampleBufferCreateReadyWithImageBuffer(NULL, p, format, &timing, &s);
    CFRelease(format);
    CVPixelBufferRelease(p);
    NSMutableDictionary *first = (__bridge NSMutableDictionary *)CFArrayGetValueAtIndex(CMSampleBufferGetSampleAttachmentsArray(s, true), 0);
    first[SCStreamFrameInfoStatus] = @(SCFrameStatusComplete);
    return s;
}

// Sound at `host` whose samples are loud for 5 ms from each of the `clicks` (host times). `planar` is stereo floats
// as ScreenCaptureKit sends them; otherwise it is mono 16 bit.
static CMSampleBufferRef sound_sample(double host, int frames, BOOL planar, const double *clicks, int nclicks) {
    AudioStreamBasicDescription d = {.mSampleRate = RATE, .mFormatID = kAudioFormatLinearPCM, .mFramesPerPacket = 1,
        .mChannelsPerFrame = planar ? 2 : 1, .mBitsPerChannel = planar ? 32 : 16,
        .mFormatFlags = kAudioFormatFlagIsPacked | (planar ? kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved : kAudioFormatFlagIsSignedInteger),
        .mBytesPerFrame = planar ? 4 : 2, .mBytesPerPacket = planar ? 4 : 2};
    CMAudioFormatDescriptionRef format = NULL;
    CMAudioFormatDescriptionCreate(NULL, &d, 0, NULL, 0, NULL, NULL, &format);
    size_t bytes = (size_t)frames * (planar ? 8 : 2);
    CMBlockBufferRef block = NULL;
    CMBlockBufferCreateWithMemoryBlock(NULL, NULL, bytes, NULL, NULL, 0, bytes, kCMBlockBufferAssureMemoryNowFlag, &block);
    char *data = NULL;
    CMBlockBufferGetDataPointer(block, 0, NULL, NULL, &data);
    memset(data, 0, bytes);
    for (int i = 0; i < frames; i++) {
        double at = host + (double)i / RATE;
        for (int c = 0; c < nclicks; c++) {
            if (at < clicks[c] - 1e-7 || at >= clicks[c] + 0.005) continue;
            float v = (i / 8) % 2 ? 0.8f : -0.8f;
            if (planar) ((float *)data)[i] = ((float *)data)[frames + i] = v;
            else ((int16_t *)data)[i] = (int16_t)(v * 32767);
        }
    }
    CMSampleBufferRef s = NULL;
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, format, frames, CMTimeMakeWithSeconds(host, 1000000000), NULL, &s);
    CFRelease(block);
    CFRelease(format);
    return s;
}

static void feed_screen(CbwRecording *r, int gray, double host) {
    CMSampleBufferRef s = video_sample(r->width, r->height, gray, host);
    dispatch_sync(queue(), ^{ [r stream:(SCStream * _Nonnull)r->stream didOutputSampleBuffer:s ofType:SCStreamOutputTypeScreen]; });
    CFRelease(s);
}

static void feed_system(CbwRecording *r, CMSampleBufferRef s) {
    dispatch_sync(queue(), ^{ [r stream:(SCStream * _Nonnull)r->stream didOutputSampleBuffer:s ofType:SCStreamOutputTypeAudio]; });
    CFRelease(s);
}

// The microphone and the camera.
static void feed_device(CbwRecording *r, CMSampleBufferRef s) {
    AVCaptureOutput *output = nil;
    AVCaptureConnection *connection = nil;
    dispatch_sync(queue(), ^{ [r captureOutput:(AVCaptureOutput * _Nonnull)output didOutputSampleBuffer:s fromConnection:(AVCaptureConnection * _Nonnull)connection]; });
    CFRelease(s);
}

static void tick(CbwRecording *r, double host) { dispatch_sync(queue(), ^{ [r tick:host]; }); }

#pragma mark - Results

static NSDictionary *next_result(double wait) {
    for (double waited = 0; !cbw_record_result_len() && waited < wait; waited += 0.01)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    if (!cbw_record_result_len()) return nil;
    NSMutableData *out = [NSMutableData dataWithLength:cbw_record_result_len()];
    CHECK(cbw_record_take_result(out.mutableBytes, out.length) == out.length);
    return [NSJSONSerialization JSONObjectWithData:out options:0 error:nil];
}

static NSDictionary *expect(NSString *kind) {
    NSDictionary *result = next_result(20);
    if (![result[@"kind"] isEqual:kind]) { fprintf(stderr, "wanted %s, got %s\n", kind.UTF8String, result.description.UTF8String); exit(1); }
    return result;
}

static id json(NSString *folder, NSString *name) {
    NSData *data = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
}

static BOOL exists(NSString *path) { return [NSFileManager.defaultManager fileExistsAtPath:path]; }

typedef struct { double first, end; size_t w, h; int count; double loud[64]; int nloud; } Track;

// Reads a whole file back. `loud` lists when white pictures or clicks begin.
static Track read_track(NSString *folder, NSString *name) {
    Track t = {.first = -1};
    AVURLAsset *asset = [AVURLAsset assetWithURL:[NSURL fileURLWithPath:[folder stringByAppendingPathComponent:name]]];
    AVAssetTrack *track = asset.tracks.firstObject;
    if (!track) { fprintf(stderr, "no track in %s\n", name.UTF8String); exit(1); }
    BOOL video = [track.mediaType isEqualToString:AVMediaTypeVideo];
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:nil];
    AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:video
        ? @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}
        : @{AVFormatIDKey: @(kAudioFormatLinearPCM), AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsNonInterleaved: @NO}];
    [reader addOutput:output];
    CHECK([reader startReading]);
    t.end = CMTimeGetSeconds(CMTimeRangeGetEnd(track.timeRange));
    t.w = (size_t)track.naturalSize.width;
    t.h = (size_t)track.naturalSize.height;
    BOOL was = NO;
    double quiet_since = -1;
    for (CMSampleBufferRef s; (s = [output copyNextSampleBuffer]); CFRelease(s)) {
        double at = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(s));
        CMItemCount n = CMSampleBufferGetNumSamples(s);
        if (!n) continue;
        if (t.first < 0) t.first = at;
        if (video) {
            CVPixelBufferRef p = CMSampleBufferGetImageBuffer(s);
            if (!p) continue;
            CVPixelBufferLockBaseAddress(p, kCVPixelBufferLock_ReadOnly);
            uint8_t green = ((uint8_t *)CVPixelBufferGetBaseAddress(p))[CVPixelBufferGetBytesPerRow(p) * CVPixelBufferGetHeight(p) / 2 + CVPixelBufferGetWidth(p) * 2 + 1];
            CVPixelBufferUnlockBaseAddress(p, kCVPixelBufferLock_ReadOnly);
            BOOL white = green > 200;
            if (white && !was && t.nloud < 64) t.loud[t.nloud++] = at;
            was = white;
            t.count++;
        } else {
            NSData *samples = stereo_floats(s);
            CHECK(samples != nil);
            const float *f = samples.bytes;
            for (CMItemCount i = 0; i < n; i++) {
                double when = at + (double)i / RATE;
                if (fabsf(f[i * 2]) > 0.3f) {
                    if (when - quiet_since > 0.1 && t.nloud < 64) t.loud[t.nloud++] = when;
                    quiet_since = when;
                }
            }
            t.count += (int)n;
        }
    }
    CHECK(reader.status == AVAssetReaderStatusCompleted);
    return t;
}

#pragma mark - Tests

static CbwRecording *new_recording(NSString *name, size_t w, size_t h, BOOL camera, BOOL mic, BOOL system) {
    CbwRecording *r = [CbwRecording new];
    r->width = w;
    r->height = h;
    r->scale = 2;
    r->fps = 60;
    r->wantCamera = camera;
    r->wantMic = mic;
    r->wantSystem = system;
    __block NSString *why = nil;
    dispatch_sync(queue(), ^{ why = make_current(r, [g_dir stringByAppendingPathComponent:name]); });
    if (why) { fprintf(stderr, "%s\n", why.UTF8String); exit(1); }
    return r;
}

static void test_sizes(void) {
    Geometry g = geometry(CGRectMake(10, 20, 101.5, 50.7), 2);
    CHECK(g.w == 202 && g.h == 100 && g.source.size.width == 101 && g.source.size.height == 50 && g.source.origin.x == 10);
    g = geometry(CGRectMake(0, 0, 1512, 982), 2);
    CHECK(g.w == 3024 && g.h == 1964);
}

static void test_shapes(void) {
    CHECK([shape_of(NSCursor.arrowCursor) isEqualToString:@"arrow"]);
    CHECK([shape_of(NSCursor.IBeamCursor) isEqualToString:@"text"]);
    CHECK([shape_of(NSCursor.pointingHandCursor) isEqualToString:@"hand"]);
    CHECK([shape_of(NSCursor.crosshairCursor) isEqualToString:@"cross"]);
    CHECK([shape_of(NSCursor.columnResizeCursor) isEqualToString:@"resize_h"]);
    CHECK([shape_of(NSCursor.rowResizeCursor) isEqualToString:@"resize_v"]);
    CHECK([shape_of(NSCursor.openHandCursor) isEqualToString:@"grab"]);
    CHECK([shape_of(NSCursor.closedHandCursor) isEqualToString:@"grab"]);
    CHECK([shape_of(NSCursor.operationNotAllowedCursor) isEqualToString:@"other"]);
    CHECK([shape_of(nil) isEqualToString:@"other"]);
}

// Screen, camera and both sounds with a flash and a click at the same moments, delivered late by different
// amounts, with a pause between them. Time 0 is host time B.
static void test_sync(void) {
    const double B = 1000;
    static double clicks[] = {1002.0, 1006.0};
    const double *both = clicks;
    g_fake = B;
    CbwRecording *r = new_recording(@"sync.cbwrec", 640, 360, YES, YES, YES);
    r->area = CGRectMake(100, 100, 200, 100);
    NSString *folder = r->folder;
    NSDictionary *info = json(folder, @"info.json");
    CHECK([info[@"seconds"] doubleValue] == 0 && [info[@"w"] intValue] == 640 && [info[@"mic"] boolValue] && [info[@"name"] isEqualToString:@"sync"]);

    NSMutableArray<NSArray *> *events = [NSMutableArray array]; // arrival time, what to do
    void (^at)(double, void (^)(double)) = ^(double when, void (^what)(double)) { [events addObject:@[@(when), [what copy]]]; };
    // The screen: still, a white flash of a tenth of a second at each click.
    for (NSNumber *n in @[@0, @2.0, @2.1, @6.0, @6.1]) {
        double host = B + n.doubleValue;
        int gray = n.doubleValue == 2.0 || n.doubleValue == 6.0 ? 255 : 60;
        at(host + 0.005, ^(double now) { (void)now; feed_screen(r, gray, host); });
    }
    // System sound starts early and its clock runs 0.1% slow.
    for (int i = 0; i < 910; i++) {
        double host = B - 0.055 + i * 0.01 * 1.001;
        if (host >= B + 9) break;
        at(host + 0.04, ^(double now) { (void)now; feed_system(r, sound_sample(host, 480, YES, both, 2)); });
    }
    // The microphone starts half a second late.
    for (int i = 0; i < 850; i++) {
        double host = B + 0.5 + i * 0.01;
        at(host + 0.045, ^(double now) { (void)now; feed_device(r, sound_sample(host, 480, NO, both, 2)); });
    }
    for (int i = 0; i < 261; i++) {
        double host = B + 0.3 + i / 30.0;
        int gray = i == 51 || i == 171 ? 255 : 60;
        at(host + 0.06, ^(double now) { (void)now; feed_device(r, video_sample(161, 121, gray, host)); });
    }
    // The pointer: moves for a second, rests, moves again, is clicked, changes shape.
    for (int i = 0; i < 9 * 60; i++) {
        double host = B + 0.001 + i / 60.0, x = 110 + MIN(i, 60) + (i > 420 ? i - 420 : 0) * 0.1;
        at(host, ^(double now) { (void)now; dispatch_sync(queue(), ^{ [r pointer:CGPointMake(x, 150) host:host]; }); });
    }
    at(B + 2.0, ^(double now) { dispatch_sync(queue(), ^{ [r click:CGPointMake(170, 150) button:0 host:now]; }); });
    at(B + 4.0, ^(double now) { dispatch_sync(queue(), ^{ [r click:CGPointMake(170, 150) button:1 host:now]; [r shape:@"hand" host:now]; }); });
    at(B + 6.0, ^(double now) { dispatch_sync(queue(), ^{ [r click:CGPointMake(170, 150) button:1 host:now]; [r shape:@"text" host:now]; }); });
    for (int i = 1; i < 90; i++) at(B + i * 0.1, ^(double now) { tick(r, now); });
    at(B + 3.0, ^(double now) { (void)now; cbw_record_pause(1); dispatch_sync(queue(), ^{}); });
    at(B + 4.5, ^(double now) { (void)now; NEAR(cbw_record_elapsed(), 3000, 2); CHECK(cbw_record_level() == 0 || cbw_record_level() <= 1000); });
    at(B + 5.0, ^(double now) { (void)now; cbw_record_pause(0); dispatch_sync(queue(), ^{}); });
    at(B + 8.0, ^(double now) { (void)now; NEAR(cbw_record_elapsed(), 6000, 2); });
    at(B + 9.0, ^(double now) { (void)now; cbw_record_stop(); });
    [events sortUsingComparator:^(NSArray *a, NSArray *b) { return [a[0] compare:b[0]]; }];

    g_wait_for_input = YES;
    for (NSArray *event in events) {
        g_fake = [event[0] doubleValue];
        ((void (^)(double))event[1])(g_fake);
    }
    expect(@"started");
    NSDictionary *saved = expect(@"saved");
    CHECK(!saved[@"note"] && [saved[@"folder"] isEqualToString:folder]);
    NEAR([saved[@"seconds"] doubleValue], 7, 0.001);
    CHECK(cbw_record_elapsed() == 0 && cbw_record_level() == 0);
    info = json(folder, @"info.json");
    NEAR([info[@"seconds"] doubleValue], 7, 0.001);
    CHECK([info[@"camera"] boolValue] && [info[@"system"] boolValue]);
    // The app reads these as true or false, and refuses 1 or 0.
    for (NSString *key in @[@"camera", @"mic", @"system"]) CHECK(CFGetTypeID((__bridge CFTypeRef)info[key]) == CFBooleanGetTypeID());

    Track screen = read_track(folder, @"screen.mov"), camera = read_track(folder, @"camera.mov");
    Track mic = read_track(folder, @"mic.mov"), system = read_track(folder, @"system.mov");
    const Track *all[] = {&screen, &camera, &mic, &system};
    const char *names[] = {"screen", "camera", "mic", "system"};
    for (int i = 0; i < 4; i++) {
        printf("  %-6s first %.3f end %.3f, at", names[i], all[i]->first, all[i]->end);
        for (int k = 0; k < all[i]->nloud; k++) printf(" %.4f", all[i]->loud[k]);
        printf("\n");
        NEAR(all[i]->first, 0, 0.001);
        NEAR(all[i]->end, 7, 0.05);
        CHECK(all[i]->nloud == 2);
        NEAR(all[i]->loud[0], 2, 0.034);
        NEAR(all[i]->loud[1], 4, 0.034);
    }
    CHECK(screen.w == 640 && screen.h == 360 && camera.w == 160 && camera.h == 120);

    CHECK(!exists([folder stringByAppendingPathComponent:@"pointer.log"]));
    NSDictionary *pointer = json(folder, @"pointer.json");
    NSArray *moves = pointer[@"moves"], *marks = pointer[@"clicks"], *shapes = pointer[@"shapes"];
    CHECK(marks.count == 2); // The one during the pause is left out
    NEAR([marks[0][0] doubleValue], 2, 0.001);
    NEAR([marks[1][0] doubleValue], 4, 0.001);
    CHECK([marks[0][3] intValue] == 0 && [marks[1][3] intValue] == 1);
    NEAR([marks[0][1] doubleValue], 0.35, 1e-4);
    NEAR([marks[0][2] doubleValue], 0.5, 1e-4);
    CHECK(shapes.count == 3 && [shapes[0][1] isEqual:@"arrow"] && [shapes[1][1] isEqual:@"hand"] && [shapes[2][1] isEqual:@"text"]);
    NEAR([shapes[1][0] doubleValue], 3, 0.001); // Changed during the pause: seen at the resume
    double last = 0;
    for (NSArray *m in moves) { CHECK([m[0] doubleValue] >= last); last = [m[0] doubleValue]; }
    NEAR([moves[0][0] doubleValue], 0, 0.001);
    NEAR(last, 6.984, 0.002); // Still moving at the last sample
    // A rest keeps its two ends and nothing between: where it stands at 1.0 it still stands when it leaves.
    int resting = 0;
    for (NSArray *m in moves) if (fabs([m[1] doubleValue] - 0.35) < 1e-4) resting++;
    CHECK(resting >= 2 && resting <= 5);
    for (NSArray *m in moves) CHECK([m[0] doubleValue] <= 1.02 || [m[0] doubleValue] >= 2.0 - 0.001 || [m[1] doubleValue] != 0.35);
    CHECK(moves.count < 250);
}

// One picture, then nothing for half a minute: it lasts until the end. The first picture was drawn long ago.
static void test_still_screen(void) {
    g_fake = 2000;
    CbwRecording *r = new_recording(@"still.cbwrec", 320, 200, YES, NO, NO);
    feed_screen(r, 255, 1500);
    expect(@"started");
    for (int i = 1; i <= 300; i++) tick(r, g_fake = 2000 + i * 0.1);
    cbw_record_stop();
    NSDictionary *saved = expect(@"saved");
    NEAR([saved[@"seconds"] doubleValue], 30, 0.001);
    Track screen = read_track(saved[@"folder"], @"screen.mov");
    NEAR(screen.first, 0, 0.001);
    NEAR(screen.end, 30, 0.05);
    CHECK(screen.count >= 15 && screen.count <= 40);
    // Asked for a camera that never sent anything.
    CHECK(!exists([saved[@"folder"] stringByAppendingPathComponent:@"camera.mov"]));
    CHECK(![json(saved[@"folder"], @"info.json")[@"camera"] boolValue]);
}

static void test_paused_start_and_lost_devices(void) {
    g_fake = 3000;
    CbwRecording *r = new_recording(@"lost.cbwrec", 320, 200, YES, YES, NO);
    cbw_record_pause(1);
    feed_screen(r, 60, 3000);
    CHECK(!next_result(0.1) && cbw_record_elapsed() == 0);
    g_fake = 3002;
    cbw_record_pause(0);
    expect(@"started");
    g_wait_for_input = YES;
    // The microphone and camera work for two seconds, then are unplugged.
    for (int i = 0; i < 200; i++) feed_device(r, sound_sample(3002 + i * 0.01, 480, NO, NULL, 0));
    for (int i = 0; i < 60; i++) feed_device(r, video_sample(160, 120, 60, 3002 + i / 30.0));
    for (int i = 0; i < 80; i++) tick(r, g_fake = 3002 + i * 0.1);
    g_fake = 3010;
    cbw_record_stop();
    NSDictionary *saved = expect(@"saved");
    NEAR([saved[@"seconds"] doubleValue], 8, 0.001);
    NEAR(read_track(saved[@"folder"], @"mic.mov").end, 8, 0.05);
    NEAR(read_track(saved[@"folder"], @"camera.mov").end, 8, 0.05);
    NEAR(read_track(saved[@"folder"], @"screen.mov").end, 8, 0.05);
}

static void test_ends_by_itself(void) {
    g_fake = 4000;
    CbwRecording *r = new_recording(@"full.cbwrec", 320, 200, NO, YES, YES);
    feed_screen(r, 60, 4000);
    expect(@"started");
    tick(r, 4000.1);
    g_fake_free = 1000000000;
    tick(r, g_fake = 4003);
    NSDictionary *saved = expect(@"saved");
    CHECK([saved[@"note"] containsString:@"disk is almost full"]);
    NEAR([saved[@"seconds"] doubleValue], 3, 0.001);
    NEAR(read_track(saved[@"folder"], @"screen.mov").end, 3, 0.05);
    NEAR(read_track(saved[@"folder"], @"system.mov").end, 3, 0.05);
    cbw_record_stop(); // Late: nothing to stop, nothing sent
    CHECK(!next_result(0.2));

    // Under the limit it does not start, and makes nothing.
    CbwRecording *no = [CbwRecording new];
    no->fps = 60;
    __block NSString *why = nil;
    dispatch_sync(queue(), ^{ why = make_current(no, [g_dir stringByAppendingPathComponent:@"refused.cbwrec"]); });
    CHECK([why containsString:@"almost full"] && !exists([g_dir stringByAppendingPathComponent:@"refused.cbwrec"]));
    g_fake_free = UINT64_MAX;

    g_fake = 5000;
    r = new_recording(@"stopped.cbwrec", 320, 200, NO, NO, NO);
    feed_screen(r, 60, 5000);
    expect(@"started");
    g_fake = 5002;
    SCStream *none = nil;
    [r stream:(SCStream * _Nonnull)none didStopWithError:[NSError errorWithDomain:SCStreamErrorDomain code:SCStreamErrorSystemStoppedStream userInfo:nil]];
    saved = expect(@"saved");
    CHECK([saved[@"note"] containsString:@"macOS ended"]);
    NEAR([saved[@"seconds"] doubleValue], 2, 0.001);
}

static NSString *g_opened;
static int g_opens;
static id g_fed;
static BOOL g_allow_mic;
static BOOL fake_mic_allowed(void) { return g_allow_mic; }
// A session with no device in it: nothing is opened and macOS is never asked.
static AVCaptureSession *fake_mic_session(NSString *mic, id<AVCaptureAudioDataOutputSampleBufferDelegate> to) {
    g_opened = mic;
    g_opens++;
    g_fed = to;
    return [AVCaptureSession new];
}

static void settle_listening(void) {
    dispatch_sync(device_queue(), ^{});
    dispatch_sync(queue(), ^{});
}

static void hear(id listener) {
    static const double click = 7000.005;
    CMSampleBufferRef loud = sound_sample(7000, 480, YES, &click, 1);
    AVCaptureOutput *none = nil;
    AVCaptureConnection *no_connection = nil;
    dispatch_sync(queue(), ^{
        [(CbwListener *)listener captureOutput:(AVCaptureOutput * _Nonnull)none didOutputSampleBuffer:loud
                                fromConnection:(AVCaptureConnection * _Nonnull)no_connection];
    });
    CFRelease(loud);
}

static void test_listen(void) {
    g_mic_allowed = fake_mic_allowed;
    g_mic_session = fake_mic_session;
    const uint8_t *mic = (const uint8_t *)"built-in";

    g_allow_mic = NO;
    cbw_record_listen(mic, 8);
    settle_listening();
    CHECK(g_opens == 0 && !g_listening);

    g_allow_mic = YES;
    cbw_record_listen(mic, 8);
    settle_listening();
    CHECK(g_opens == 1 && [g_opened isEqualToString:@"built-in"] && g_listening);
    hear(g_fed);
    CHECK(cbw_record_level() > 0);

    id old = g_fed;
    cbw_record_listen(mic, 0);
    settle_listening();
    CHECK(!g_listening && cbw_record_level() == 0);
    hear(old); // Sound that was still on its way
    CHECK(cbw_record_level() == 0);

    // A recording takes the microphone over, even one that is then refused.
    cbw_record_listen(mic, 8);
    settle_listening();
    cbw_record_start((const uint8_t *)"{}", 2);
    settle_listening();
    CHECK(!g_listening && cbw_record_level() == 0);
    CHECK(next_result(0.5) != nil);
}

static void test_stop_discard_twice(void) {
    NSString *kept = [g_dir stringByAppendingPathComponent:@"same.cbwrec"];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:kept withIntermediateDirectories:NO attributes:nil error:nil]);
    CHECK([@"mine" writeToFile:[kept stringByAppendingPathComponent:@"screen.mov"] atomically:NO encoding:NSUTF8StringEncoding error:nil]);

    // Stop before the first picture.
    CbwRecording *r = new_recording(@"same.cbwrec", 320, 200, NO, YES, YES);
    NSString *folder = r->folder;
    CHECK([folder.lastPathComponent isEqualToString:@"same 2.cbwrec"]);
    feed_system(r, sound_sample(6000, 480, YES, NULL, 0));
    cbw_record_stop();
    CHECK([expect(@"failed")[@"why"] containsString:@"before anything"]);
    CHECK(!exists(folder) && exists([kept stringByAppendingPathComponent:@"screen.mov"]));

    // A second start leaves the first alone; discard while starting; a late picture does nothing.
    r = new_recording(@"same.cbwrec", 320, 200, NO, NO, NO);
    CbwRecording *second = [CbwRecording new];
    __block NSString *why = nil;
    dispatch_sync(queue(), ^{ why = make_current(second, [g_dir stringByAppendingPathComponent:@"second.cbwrec"]); });
    CHECK([why containsString:@"already"] && !exists([g_dir stringByAppendingPathComponent:@"second.cbwrec"]));
    folder = r->folder;
    cbw_record_discard();
    feed_screen(r, 60, 6000);
    CHECK(!next_result(0.2) && !exists(folder));

    // Discard while recording.
    g_fake = 6000;
    r = new_recording(@"same.cbwrec", 320, 200, YES, YES, YES);
    folder = r->folder;
    feed_screen(r, 60, 6000);
    expect(@"started");
    feed_device(r, video_sample(160, 120, 60, 6000.1));
    feed_system(r, sound_sample(6000.1, 480, YES, NULL, 0));
    cbw_record_discard();
    cbw_record_discard();
    cbw_record_stop();
    CHECK(!next_result(0.5) && !exists(folder) && exists([kept stringByAppendingPathComponent:@"screen.mov"]));

    // A folder to put it in gets a name with the date.
    r = new_recording(@"films", 320, 200, NO, NO, NO);
    CHECK([r->folder.lastPathComponent hasPrefix:@"Recording 2"] && [r->folder.pathExtension isEqualToString:@"cbwrec"]);
    cbw_record_discard();
    dispatch_sync(queue(), ^{});
}

// In the app nothing else holds the recording, so it has to outlive its own stop and discard.
static void test_nobody_else_holds_it(void) {
    __weak CbwRecording *gone = nil;
    for (int discard = 0; discard < 2; discard++) {
        g_fake = 9000 + discard * 100;
        @autoreleasepool {
            CbwRecording *r = new_recording(discard ? @"alone 2.cbwrec" : @"alone.cbwrec", 320, 200, NO, NO, NO);
            feed_screen(r, 60, g_fake);
            gone = r;
            r = nil;
        }
        expect(@"started");
        CHECK(gone);
        g_fake += 2;
        if (discard) {
            cbw_record_discard();
            CHECK(!next_result(0.5));
        } else {
            cbw_record_stop();
            NEAR([expect(@"saved")[@"seconds"] doubleValue], 2, 0.001);
        }
    }
}

// A sound clock half a percent slow drifts by 100 ms in 20 s unless it is placed by the screen's clock.
static void test_drift(void) {
    static double click = 6518.0;
    const double *clicks = &click;
    g_fake = 6500;
    CbwRecording *r = new_recording(@"drift.cbwrec", 320, 200, NO, NO, YES);
    feed_screen(r, 60, 6500);
    expect(@"started");
    g_wait_for_input = YES;
    for (int i = 0; i * 0.01005 < 20; i++) feed_system(r, sound_sample(6500 + i * 0.01005, 480, YES, clicks, 1));
    g_fake = 6520;
    cbw_record_stop();
    Track system = read_track(expect(@"saved")[@"folder"], @"system.mov");
    CHECK(system.nloud == 1);
    NEAR(system.loud[0], 18, 0.034);
    NEAR(system.end, 20, 0.05);
}

static void test_no_picture(void) {
    g_fake = 6600;
    CbwRecording *r = new_recording(@"nothing.cbwrec", 320, 200, NO, NO, NO);
    NSString *folder = r->folder;
    for (int i = 0; i <= 110; i++) tick(r, g_fake = 6600 + i * 0.1);
    CHECK([expect(@"failed")[@"why"] containsString:@"no picture"] && !exists(folder));
}

// Two pauses: what changed during one shows from the resume on, also while the screen stays still after it.
static void test_resume(void) {
    g_fake = 6700;
    CbwRecording *r = new_recording(@"resume.cbwrec", 320, 200, NO, NO, NO);
    r->area = CGRectMake(0, 0, 100, 100);
    g_wait_for_input = YES;
    feed_screen(r, 60, 6700);
    expect(@"started");
    dispatch_sync(queue(), ^{
        [r pointer:CGPointMake(10, 10) host:6700.5];
        [r pointer:CGPointMake(20, 10) host:6701.010]; // Sampled before the click below is handled
        [r click:CGPointMake(30, 10) button:0 host:6701.004];
    });
    g_fake = 6702;
    cbw_record_pause(1);
    feed_screen(r, 255, 6703);
    g_fake = 6705;
    cbw_record_pause(0);
    feed_screen(r, 60, 6706); // White from 2 s to 3 s of recording
    g_fake = 6707;
    cbw_record_pause(1);
    feed_screen(r, 255, 6708);
    g_fake = 6709;
    cbw_record_pause(0); // White again from 4 s, and nothing more comes
    for (int i = 0; i <= 20; i++) tick(r, g_fake = 6709 + i * 0.1);
    g_fake = 6712;
    cbw_record_pause(1);
    feed_screen(r, 60, 6712.5);
    g_fake = 6713;
    cbw_record_stop();
    NSDictionary *saved = expect(@"saved");
    NEAR([saved[@"seconds"] doubleValue], 7, 0.001);
    Track screen = read_track(saved[@"folder"], @"screen.mov");
    CHECK(screen.nloud == 2);
    NEAR(screen.loud[0], 2, 0.02);
    NEAR(screen.loud[1], 4, 0.02);
    NEAR(screen.end, 7, 0.05);
    double last = 0;
    for (NSArray *m in json(saved[@"folder"], @"pointer.json")[@"moves"]) { CHECK([m[0] doubleValue] >= last); last = [m[0] doubleValue]; }
}

// Run by test_kill in a process of its own, which is then killed.
static void child(void) {
    g_fake = 7000;
    g_wait_for_input = YES;
    CbwRecording *r = new_recording(@"killed.cbwrec", 320, 200, NO, NO, YES);
    r->area = CGRectMake(0, 0, 320, 200);
    for (int i = 0; i < 1200; i++) {
        double host = 7000 + i * 0.01;
        g_fake = host;
        if (i % 5 == 0) feed_screen(r, i % 256, host);
        feed_system(r, sound_sample(host, 480, YES, NULL, 0));
        dispatch_sync(queue(), ^{ [r pointer:CGPointMake(i % 300, 50) host:host]; });
    }
    usleep(1500000); // Fragments are written in the background
    [@"" writeToFile:[g_dir stringByAppendingPathComponent:@"ready"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    sleep(60);
}

static void test_kill(const char *self) {
    char *args[] = {(char *)self, (char *)g_dir.fileSystemRepresentation, "child", NULL};
    pid_t pid = 0;
    CHECK(posix_spawn(&pid, self, NULL, NULL, args, environ) == 0);
    for (int i = 0; i < 300 && !exists([g_dir stringByAppendingPathComponent:@"ready"]); i++) usleep(100000);
    CHECK(exists([g_dir stringByAppendingPathComponent:@"ready"]));
    int status = 0;
    kill(pid, SIGKILL);
    CHECK(waitpid(pid, &status, 0) == pid && WIFSIGNALED(status));

    NSString *folder = [g_dir stringByAppendingPathComponent:@"killed.cbwrec"];
    Track screen = read_track(folder, @"screen.mov"), system = read_track(folder, @"system.mov");
    printf("  after kill -9 at 12 s: screen %.2f s, sound %.2f s\n", screen.end, system.end);
    CHECK(screen.end > 7 && system.end > 7);
    CHECK([json(folder, @"info.json")[@"seconds"] doubleValue] == 0 && !exists([folder stringByAppendingPathComponent:@"pointer.json"]));
    NSString *log = [NSString stringWithContentsOfFile:[folder stringByAppendingPathComponent:@"pointer.log"] encoding:NSUTF8StringEncoding error:nil];
    CHECK([log componentsSeparatedByString:@"\n"].count > 1100 && [log hasSuffix:@"\n"]);
}

static double megabytes(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    return info.phys_footprint / 1048576.0;
}

static void test_memory(int minutes) {
    g_fake = 8000;
    g_wait_for_input = YES;
    CbwRecording *r = new_recording(@"long.cbwrec", 320, 200, YES, YES, YES);
    r->area = CGRectMake(0, 0, 320, 200);
    double early = 0;
    int steps = minutes * 600;
    for (int i = 0; i < steps; i++) {
        @autoreleasepool {
            double host = 8000 + i * 0.1;
            g_fake = host;
            feed_screen(r, i % 256, host);
            // The sound clock runs 50 millionths fast.
            feed_system(r, sound_sample(8000 + i * 0.1 * 0.99995, 4800, YES, NULL, 0));
            feed_device(r, sound_sample(host, 4800, NO, NULL, 0));
            if (i % 3 == 0) feed_device(r, video_sample(160, 120, 60, host));
            dispatch_sync(queue(), ^{ [r pointer:CGPointMake(i % 300, 50) host:host]; [r tick:host]; });
        }
        if (i == 600) early = megabytes();
    }
    double late = megabytes();
    printf("  %d simulated minutes: %.0f MB after one, %.0f MB at the end\n", minutes, early, late);
    CHECK(late - early < 40);
    g_fake = 8000 + steps * 0.1;
    cbw_record_stop();
    expect(@"started");
    NSDictionary *saved = expect(@"saved");
    NEAR(read_track(saved[@"folder"], @"system.mov").end, minutes * 60, 0.05);
    NEAR(read_track(saved[@"folder"], @"screen.mov").end, minutes * 60, 0.05);

    // Pictures faster than the encoder takes them are dropped, not kept.
    g_wait_for_input = NO;
    g_fake = 9000;
    r = new_recording(@"flood.cbwrec", 1920, 1080, NO, NO, NO);
    CMSampleBufferRef one = video_sample(1920, 1080, 90, 9000);
    CVImageBufferRef p = CMSampleBufferGetImageBuffer(one);
    double before = megabytes();
    dispatch_sync(queue(), ^{ for (int i = 0; i < 3000; i++) @autoreleasepool { [r screenPicture:(__bridge id)p at:9000 + i / 60.0]; } });
    CHECK(megabytes() - before < 200);
    CFRelease(one);
    g_fake = 9050;
    cbw_record_stop();
    expect(@"started");
    saved = expect(@"saved");
    NEAR(read_track(saved[@"folder"], @"screen.mov").end, 50, 0.05);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        g_dir = argc > 1 ? @(argv[1]) : [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        g_now = fake_now;
        g_free_bytes = fake_free;
        if (argc > 2 && !strcmp(argv[2], "child")) { child(); return 0; }
        // A fresh folder, so that nothing of anyone's is touched.
        g_dir = [g_dir stringByAppendingPathComponent:[NSString stringWithFormat:@"record-%d", getpid()]];
        CHECK([NSFileManager.defaultManager createDirectoryAtPath:g_dir withIntermediateDirectories:YES attributes:nil error:nil]);
        CHECK(cbw_record_elapsed() == 0 && cbw_record_level() == 0 && cbw_record_result_len() == 0);
        cbw_record_stop();
        cbw_record_pause(1);
        cbw_record_discard();
        struct { const char *name; void (*run)(void); } tests[] = {{"listen", test_listen}, {"sizes", test_sizes}, {"shapes", test_shapes}, {"sync", test_sync}, {"drift", test_drift}, {"resume", test_resume}, {"no picture", test_no_picture},
            {"still screen", test_still_screen}, {"lost devices", test_paused_start_and_lost_devices},
            {"ends by itself", test_ends_by_itself}, {"stop, discard, twice", test_stop_discard_twice}, {"nobody else holds it", test_nobody_else_holds_it}};
        for (size_t i = 0; i < sizeof(tests) / sizeof(*tests); i++) {
            printf("%s\n", tests[i].name);
            fflush(stdout);
            tests[i].run();
        }
        printf("kill\n");
        test_kill(argv[0]);
        printf("memory\n");
        fflush(stdout);
        test_memory(getenv("CBW_MINUTES") ? atoi(getenv("CBW_MINUTES")) : 10);
        [NSFileManager.defaultManager removeItemAtPath:g_dir error:nil];
        printf("ok\n");
    }
    return 0;
}
