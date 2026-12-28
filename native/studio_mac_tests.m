// Run:  clang -fobjc-arc -Wall -Wextra -framework AppKit -framework IOKit -framework AVFoundation -framework CoreImage \
//         -framework CoreVideo -framework CoreMedia -framework ImageIO -framework Metal -framework VideoToolbox \
//         -framework QuartzCore native/studio_mac_tests.m -o build/studio_tests && build/studio_tests DIR
// A sample recording for trying the app:  build/studio_tests --fixture PATH [seconds [w h]] [--crashed]
// Speed and memory:                       build/studio_tests --bench DIR
#include "shell_mac.m"
#include "studio_mac.m"
#include <mach/mach.h>
#include <sys/clonefile.h>

#define CHECK(ok) do { if (!(ok)) { fprintf(stderr, "failed: %s (line %d)\n", #ok, __LINE__); exit(1); } } while (0)

#pragma mark - Sample recording

static const uint32_t patch_rgb[6] = {0xc81e32, 0x1ea046, 0x2850dc, 0xf0c814, 0x808080, 0x14b4c8};

// Where things are in a sample screen, as shares of its size, from the top left.
static CGRect patch_rect(int i) { return CGRectMake(0.06 + i * 0.1, 0.80, 0.08, 0.10); }
static const CGRect flash_rect = {{0.82, 0.78}, {0.14, 0.16}};

static void fill(CGContextRef c, uint32_t rgb, CGRect r) {
    CGContextSetFillColorWithColor(c, [NSColor colorWithSRGBRed:(rgb >> 16 & 255) / 255.0 green:(rgb >> 8 & 255) / 255.0
                                                             blue:(rgb & 255) / 255.0 alpha:1].CGColor);
    CGContextFillRect(c, r);
}

static void write_text(NSString *s, double x, double y, double size, uint32_t rgb, NSFontWeight weight) {
    [s drawAtPoint:NSMakePoint(x, y) withAttributes:@{NSFontAttributeName: [NSFont systemFontOfSize:size weight:weight],
        NSForegroundColorAttributeName: [NSColor colorWithSRGBRed:(rgb >> 16 & 255) / 255.0 green:(rgb >> 8 & 255) / 255.0
                                                             blue:(rgb & 255) / 255.0 alpha:1]}];
}

// Draws with y going down, like the recording's coordinates.
static void paint_screen(CGContextRef c, double w, double h, double t, long number) {
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, 0, h);
    CGContextScaleCTM(c, 1, -1);
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:YES];
    double u = h / 800;
    fill(c, 0xf5f5f7, CGRectMake(0, 0, w, h));
    fill(c, 0xe4e4e9, CGRectMake(0, 0, w, 52 * u));
    for (int i = 0; i < 3; i++) {
        CGContextSetFillColorWithColor(c, [NSColor colorWithSRGBRed:i == 2 ? 0.16 : 0.99 green:i == 0 ? 0.37 : i == 1 ? 0.74 : 0.79 blue:i == 2 ? 0.25 : 0.2 alpha:1].CGColor);
        CGContextFillEllipseInRect(c, CGRectMake((20 + i * 26) * u, 18 * u, 15 * u, 15 * u));
    }
    write_text(@"Quarterly report.txt", w / 2 - 80 * u, 15 * u, 17 * u, 0x3a3a3c, NSFontWeightSemibold);
    fill(c, 0xececf0, CGRectMake(0, 52 * u, 0.2 * w, h));
    NSArray *items = @[@"Inbox", @"Drafts", @"Projects", @"Invoices", @"Archive", @"Shared with me", @"Trash"];
    for (NSUInteger i = 0; i < items.count; i++) {
        if (i == 2) fill(c, 0x0a6cff, CGRectMake(12 * u, (80 + i * 40) * u, 0.2 * w - 24 * u, 32 * u));
        write_text(items[i], 28 * u, (85 + i * 40) * u, 17 * u, i == 2 ? 0xffffff : 0x1d1d1f, NSFontWeightRegular);
    }
    double x = 0.2 * w + 48 * u;
    write_text(@"Recording studio sample", x, 90 * u, 36 * u, 0x111113, NSFontWeightBold);
    write_text([NSString stringWithFormat:@"Frame %04ld   %.2f s", number, t], x, 150 * u, 28 * u, 0x0a6cff, NSFontWeightMedium);
    NSArray *lines = @[@"The quick brown fox jumps over the lazy dog, 0123456789.",
        @"Small text must stay sharp when the card shrinks or the camera zooms in.",
        @"Il1| O0 rn m {}[]() <> @#$%& fi fl — “quotes” and ‘apostrophes’.",
        @"const total = items.reduce((sum, item) => sum + item.price, 0);",
        @"Every frame carries its number, so a test can say which one it sees."];
    for (NSUInteger i = 0; i < 12; i++) write_text(lines[i % lines.count], x, (205 + i * 30) * u, (i % 3 == 0 ? 17 : 14) * u, 0x1d1d1f, NSFontWeightRegular);
    for (int i = 0; i < 6; i++) {
        CGRect r = patch_rect(i);
        fill(c, patch_rgb[i], CGRectMake(r.origin.x * w, r.origin.y * h, r.size.width * w, r.size.height * h));
    }
    double phase = fmod(t * 0.35, 1.0);
    CGContextSetFillColorWithColor(c, NSColor.systemPinkColor.CGColor);
    CGContextFillEllipseInRect(c, CGRectMake(x + phase * (w - x - 80 * u), 580 * u, 36 * u, 36 * u));
    // A flash with every beep.
    fill(c, t >= 1 && fmod(t + 1e-6, 1.0) < 0.1 ? 0xffffff : 0x101012,
         CGRectMake(flash_rect.origin.x * w, flash_rect.origin.y * h, flash_rect.size.width * w, flash_rect.size.height * h));
    // Four corners of their own colors, for the tests that look for the edges.
    fill(c, 0xff00ff, CGRectMake(0, 0, 14 * u, 14 * u));
    fill(c, 0x00c000, CGRectMake(w - 14 * u, h - 14 * u, 14 * u, 14 * u));
    NSGraphicsContext.currentContext = nil;
    CGContextRestoreGState(c);
}

static void paint_camera(CGContextRef c, double w, double h, double t) {
    fill(c, 0xd06030, CGRectMake(0, 0, w / 2, h)); // Left half warm, right half cool, so mirroring shows
    fill(c, 0x3060d0, CGRectMake(w / 2, 0, w / 2, h));
    CGContextSetFillColorWithColor(c, [NSColor colorWithSRGBRed:0.95 green:0.82 blue:0.70 alpha:1].CGColor);
    double bob = sin(t * 3) * h * 0.02;
    CGContextFillEllipseInRect(c, CGRectMake(w * 0.38, h * 0.36 + bob, w * 0.24, h * 0.38));
    CGContextFillEllipseInRect(c, CGRectMake(w * 0.22, -h * 0.3 + bob, w * 0.56, h * 0.6));
}

static void wait_ready(AVAssetWriterInput *input) {
    for (int i = 0; !input.readyForMoreMediaData; i++) {
        CHECK(i < 20000);
        usleep(500);
    }
}

static void finish_writer(AVAssetWriter *writer, NSString *path, BOOL crashed, NSString *real) {
    if (crashed) { // What is on the disk now is what a crash would leave.
        usleep(400000);
        CHECK(clonefile(path.fileSystemRepresentation, real.fileSystemRepresentation, 0) == 0);
        [writer cancelWriting];
        return;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    CHECK(writer.status == AVAssetWriterStatusCompleted);
}

static void write_video(NSString *real, size_t w, size_t h, NSArray<NSNumber *> *times, double seconds, BOOL camera, BOOL crashed) {
    NSString *path = crashed ? [real stringByAppendingString:@".writing.mov"] : real;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeQuickTimeMovie error:nil];
    writer.movieFragmentInterval = CMTimeMake(1, 1);
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
        AVVideoCodecKey: AVVideoCodecTypeHEVC, AVVideoWidthKey: @(w), AVVideoHeightKey: @(h),
        AVVideoColorPropertiesKey: @{AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: (__bridge NSString *)kCVImageBufferTransferFunction_sRGB,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2},
        AVVideoCompressionPropertiesKey: @{AVVideoAverageBitRateKey: @(MAX(3e6, w * h * 4.0)), AVVideoMaxKeyFrameIntervalDurationKey: @2,
                                           AVVideoAllowFrameReorderingKey: @NO}}];
    input.expectsMediaDataInRealTime = NO;
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input sourcePixelBufferAttributes:nil];
    [writer addInput:input];
    CHECK([writer startWriting]);
    [writer startSessionAtSourceTime:kCMTimeZero];
    CVPixelBufferPoolRef pool = new_pool(w, h);
    for (NSUInteger i = 0; i < times.count; i++) @autoreleasepool {
        CVPixelBufferRef b = new_buffer(pool);
        CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVPixelBufferLockBaseAddress(b, 0);
        CGContextRef c = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(b), w, h, 8, CVPixelBufferGetBytesPerRow(b), srgb(),
                                               (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        double t = times[i].doubleValue;
        if (camera) paint_camera(c, w, h, t);
        else paint_screen(c, w, h, t, (long)i);
        CGContextRelease(c);
        CVPixelBufferUnlockBaseAddress(b, 0);
        wait_ready(input);
        CHECK([adaptor appendPixelBuffer:b withPresentationTime:CMTimeMake((int64_t)llround(t * 60000), 60000)]);
        CVPixelBufferRelease(b);
    }
    CVPixelBufferPoolRelease(pool);
    [writer endSessionAtSourceTime:CMTimeMake((int64_t)llround(seconds * 60000), 60000)];
    [input markAsFinished];
    finish_writer(writer, path, crashed, real);
    if (crashed) unlink(path.fileSystemRepresentation);
}

// Silence with a short 1 kHz beep at every whole second from 1 (the microphone), or a quiet hum (the system sound).
static void write_sound(NSString *real, double seconds, BOOL hum, BOOL crashed) {
    NSString *path = crashed ? [real stringByAppendingString:@".writing.mov"] : real;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeQuickTimeMovie error:nil];
    writer.movieFragmentInterval = CMTimeMake(1, 1);
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @128000}];
    [writer addInput:input];
    CHECK([writer startWriting]);
    [writer startSessionAtSourceTime:kCMTimeZero];
    AudioStreamBasicDescription f = {48000, kAudioFormatLinearPCM, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
    CMAudioFormatDescriptionRef format = NULL;
    CHECK(CMAudioFormatDescriptionCreate(NULL, &f, 0, NULL, 0, NULL, NULL, &format) == noErr);
    size_t total = (size_t)llround(seconds * 48000);
    for (size_t start = 0; start < total; start += 4800) @autoreleasepool {
        size_t n = MIN((size_t)4800, total - start);
        int16_t samples[9600];
        for (size_t i = 0; i < n; i++) {
            size_t at = start + i;
            double t = at / 48000.0;
            double v = hum ? 0.05 * sin(2 * M_PI * 220 * t) : (t >= 1 && at % 48000 < 4800 ? 0.6 * sin(2 * M_PI * 1000 * t) : 0);
            samples[i * 2] = samples[i * 2 + 1] = (int16_t)(v * 32767);
        }
        CMBlockBufferRef block = NULL;
        CHECK(CMBlockBufferCreateWithMemoryBlock(NULL, NULL, n * 4, NULL, NULL, 0, n * 4, kCMBlockBufferAssureMemoryNowFlag, &block) == noErr);
        CMBlockBufferReplaceDataBytes(samples, block, 0, n * 4);
        CMSampleBufferRef s = NULL;
        CHECK(CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, format, n, CMTimeMake((int64_t)start, 48000), NULL, &s) == noErr);
        wait_ready(input);
        CHECK([input appendSampleBuffer:s]);
        CFRelease(s);
        CFRelease(block);
    }
    CFRelease(format);
    [input markAsFinished];
    finish_writer(writer, path, crashed, real);
    if (crashed) unlink(path.fileSystemRepresentation);
}

static void write_fixture(NSString *folder, double seconds, size_t w, size_t h, double fps, BOOL crashed) {
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil]);
    NSString *(^in)(NSString *) = ^(NSString *name) { return [folder stringByAppendingPathComponent:name]; };
    // Uneven frames like a real screen: mostly 30 a second, some missed, a still second, and always one at each flash.
    NSMutableArray<NSNumber *> *times = [NSMutableArray array];
    NSMutableIndexSet *ticks = [NSMutableIndexSet indexSet];
    long total = (long)llround(seconds * fps);
    long per = (long)llround(fps);
    for (long i = 0; i < total; i++) {
        BOOL still = seconds > 3 && i > per * 2 + per / 5 && i < per * 3; // Nothing changes on screen
        if (!still && (i % 7 != 3)) [ticks addIndex:(NSUInteger)i];
        if (i % per == 0 || i % per == llround(fps / 10)) [ticks addIndex:(NSUInteger)i];
    }
    [ticks enumerateIndexesUsingBlock:^(NSUInteger i, __unused BOOL *stop) { [times addObject:@(i / fps)]; }];
    write_video(in(@"screen.mov"), w, h, times, seconds, NO, crashed);
    NSMutableArray *camera = [NSMutableArray array];
    for (long i = 0; i < (long)(seconds * MIN(fps, 30)); i++) [camera addObject:@(i / MIN(fps, 30))];
    write_video(in(@"camera.mov"), 640, 480, camera, seconds, YES, crashed);
    write_sound(in(@"mic.mov"), seconds, NO, crashed);
    write_sound(in(@"system.mov"), seconds, YES, crashed);

    NSDictionary *info = @{@"version": @1, @"w": @(w), @"h": @(h), @"scale": @2, @"fps": @((long)fps), @"seconds": @(crashed ? 0 : seconds),
                           @"camera": @YES, @"mic": @YES, @"system": @YES, @"name": folder.lastPathComponent.stringByDeletingPathExtension};
    [[NSJSONSerialization dataWithJSONObject:info options:0 error:nil] writeToFile:in(@"info.json") atomically:YES];
    NSMutableArray *moves = [NSMutableArray array], *clicks = [NSMutableArray array], *shapes = [NSMutableArray array];
    for (long i = 0; i < (long)(seconds * 60); i++) {
        double t = i / 60.0;
        [moves addObject:@[@(t), @(0.5 + 0.3 * sin(t * 1.3)), @(0.45 + 0.25 * sin(t * 0.9 + 1))]];
    }
    for (double t = 1.5; t < seconds; t += 2) [clicks addObject:@[@(t), @(0.5 + 0.3 * sin(t * 1.3)), @(0.45 + 0.25 * sin(t * 0.9 + 1)), @0]];
    NSArray *names = @[@"arrow", @"text", @"hand", @"arrow"];
    for (long i = 0; i * 1.5 < seconds; i++) [shapes addObject:@[@(i * 1.5), names[i % names.count]]];
    if (crashed) {
        NSMutableString *log = [NSMutableString string];
        for (NSArray *m in moves) [log appendFormat:@"m %.3f %.5f %.5f\n", [m[0] doubleValue], [m[1] doubleValue], [m[2] doubleValue]];
        for (NSArray *c in clicks) [log appendFormat:@"c %.3f %.5f %.5f 0\n", [c[0] doubleValue], [c[1] doubleValue], [c[2] doubleValue]];
        for (NSArray *s in shapes) [log appendFormat:@"s %.3f %@\n", [s[0] doubleValue], s[1]];
        [log appendString:@"m 99.0 0.5"]; // Cut off by the crash
        [log writeToFile:in(@"pointer.log") atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else {
        NSDictionary *pointer = @{@"moves": moves, @"clicks": clicks, @"shapes": shapes};
        [[NSJSONSerialization dataWithJSONObject:pointer options:0 error:nil] writeToFile:in(@"pointer.json") atomically:YES];
    }
}

#pragma mark - Helpers

static NSDictionary *next_result(double timeout) {
    CFTimeInterval end = CACurrentMediaTime() + timeout;
    while (!cbw_studio_result_len()) {
        if (CACurrentMediaTime() > end) return nil;
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.002]];
    }
    NSMutableData *data = [NSMutableData dataWithLength:cbw_studio_result_len()];
    CHECK(cbw_studio_take_result(data.mutableBytes, data.length) == data.length);
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
}

static NSDictionary *wait_for(NSString *kind, double timeout) {
    CFTimeInterval end = CACurrentMediaTime() + timeout;
    for (;;) {
        NSDictionary *r = next_result(end - CACurrentMediaTime());
        if (!r) fprintf(stderr, "no %s in time\n", kind.UTF8String);
        CHECK(r);
        if ([r[@"kind"] isEqual:kind]) return r;
        if ([r[@"kind"] isEqual:@"failed"]) {
            fprintf(stderr, "failed: %s (waiting for %s)\n", [r[@"why"] UTF8String], kind.UTF8String);
            exit(1);
        }
    }
}

static void pump(double seconds) {
    CFTimeInterval end = CACurrentMediaTime() + seconds;
    while (CACurrentMediaTime() < end) [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    cbw_shell_next_event();
}

static void open_folder(NSString *folder) { cbw_studio_open((const uint8_t *)folder.UTF8String, strlen(folder.UTF8String)); }

static void export_to(NSString *path, uint32_t kind) { cbw_studio_export((const uint8_t *)path.UTF8String, strlen(path.UTF8String), kind); }

static NSMutableDictionary *plain_look(size_t w, size_t h, double fps, NSArray *cuts) {
    return [@{@"w": @(w), @"h": @(h), @"fps": @(fps), @"back": @[@0xff0000, @0x0000ff], @"wallpaper": @"", @"pad": @0.1, @"corner": @0.05,
              @"shadow": @0, @"crop": @[@0, @0, @1, @1], @"click_color": @0xffcc00, @"mirror_camera": @NO, @"mic": @1, @"system": @0,
              @"cuts": cuts} mutableCopy];
}

static void plain_row(float *row, double t) {
    memset(row, 0, CBW_STUDIO_ROW * sizeof(float));
    row[0] = (float)t;
    row[1] = 1;
    row[2] = row[3] = row[4] = row[5] = 0.5f;
    row[8] = -1;
    row[11] = 1;
}

static NSMutableData *plain_rows(NSArray *cuts, double fps) {
    NSMutableData *rows = [NSMutableData data];
    for (NSArray *cut in cuts) {
        double from = [cut[0] doubleValue], to = [cut[1] doubleValue];
        long n = lround((to - from) * fps);
        for (long i = 0; i < n; i++) {
            float row[CBW_STUDIO_ROW];
            plain_row(row, from + i / fps);
            [rows appendBytes:row length:sizeof row];
        }
    }
    return rows;
}

static uint32_t set(NSDictionary *look, const float *frames, uint64_t floats) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:look options:0 error:nil];
    return cbw_studio_set(json.bytes, json.length, frames, floats);
}

// A decoded picture as plain sRGB bytes, top row first.
typedef struct { size_t w, h; uint8_t *p; } Shot;

static Shot shot_of(CGImageRef image) {
    Shot pic = {CGImageGetWidth(image), CGImageGetHeight(image), NULL};
    pic.p = malloc(pic.w * pic.h * 4);
    CGContextRef c = CGBitmapContextCreate(pic.p, pic.w, pic.h, 8, pic.w * 4, srgb(), (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGContextDrawImage(c, CGRectMake(0, 0, pic.w, pic.h), image);
    CGContextRelease(c);
    return pic;
}

static Shot shot_of_buffer(CVPixelBufferRef b) {
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CGContextRef c = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(b), CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), 8,
        CVPixelBufferGetBytesPerRow(b), srgb(), (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGImageRef image = CGBitmapContextCreateImage(c);
    Shot pic = shot_of(image);
    CGImageRelease(image);
    CGContextRelease(c);
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    return pic;
}

static void save_png(Shot pic, NSString *path) {
    CGContextRef c = CGBitmapContextCreate(pic.p, pic.w, pic.h, 8, pic.w * 4, srgb(), (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGImageDestinationRef to = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(to, image, NULL);
    CHECK(CGImageDestinationFinalize(to));
    CFRelease(to);
    CGImageRelease(image);
    CGContextRelease(c);
}

static uint32_t at(Shot p, double x, double y) {
    CHECK(x >= 0 && y >= 0 && x < p.w && y < p.h);
    uint8_t *q = p.p + ((size_t)y * p.w + (size_t)x) * 4;
    return (uint32_t)q[0] << 16 | (uint32_t)q[1] << 8 | q[2];
}

static int off(uint32_t a, uint32_t b) {
    int most = 0;
    for (int s = 0; s < 24; s += 8) most = MAX(most, abs((int)(a >> s & 255) - (int)(b >> s & 255)));
    return most;
}

#define NEAR(got, want, by) do { uint32_t g_ = (got), w_ = (want); if (off(g_, w_) > (by)) { \
    fprintf(stderr, "failed: color %06x, wanted %06x within %d (line %d)\n", g_, w_, (by), __LINE__); exit(1); } } while (0)

static double difference(Shot a, Shot b) {
    CHECK(a.w == b.w && a.h == b.h);
    double sum = 0;
    for (size_t i = 0; i < a.w * a.h * 4; i++) if (i % 4 != 3) sum += abs((int)a.p[i] - (int)b.p[i]);
    return sum / (a.w * a.h * 3);
}

static Shot still(uint64_t frame, uint64_t max_h) {
    cbw_studio_show(frame, max_h);
    wait_for(@"frame", 10);
    CHECK(cbw_studio_position() == frame);
    CVPixelBufferRef b = (CVPixelBufferRef)(uintptr_t)cbw_studio_frame();
    CHECK(b);
    return shot_of_buffer(b);
}

static Shot draw_row(NSDictionary *look, const float *row) {
    CHECK(set(look, row, CBW_STUDIO_ROW) == 1);
    return still(0, 0);
}

static Shot film_frame(NSString *path, double t) {
    AVAssetImageGenerator *g = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset_at([NSURL fileURLWithPath:path])];
    g.requestedTimeToleranceBefore = g.requestedTimeToleranceAfter = kCMTimeZero;
    CGImageRef image = new_picture_at(g, t);
    CHECK(image);
    Shot p = shot_of(image);
    CGImageRelease(image);
    return p;
}

static double seconds_of(NSString *path) {
    AVAssetTrack *video = first_track(asset_at([NSURL fileURLWithPath:path]), AVMediaTypeVideo);
    return CMTimeGetSeconds(video.timeRange.duration);
}

static NSArray *files_in(NSString *dir) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil])
        [names addObject:name.precomposedStringWithCanonicalMapping];
    return [names sortedArrayUsingSelector:@selector(compare:)];
}

// The bounding box of where two pictures differ.
static CGRect changed(Shot a, Shot b) {
    size_t x0 = a.w, y0 = a.h, x1 = 0, y1 = 0;
    for (size_t y = 0; y < a.h; y++) for (size_t x = 0; x < a.w; x++) {
        if (off(at(a, x, y), at(b, x, y)) > 40) {
            x0 = MIN(x0, x), y0 = MIN(y0, y), x1 = MAX(x1, x + 1), y1 = MAX(y1, y + 1);
        }
    }
    CHECK(x1 > x0 && y1 > y0);
    return CGRectMake(x0, y0, x1 - x0, y1 - y0);
}

static uint64_t footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    CHECK(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS);
    return info.phys_footprint;
}

static uint64_t g_peak;

static dispatch_source_t watch_memory(void) {
    g_peak = footprint();
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                 dispatch_queue_create("memory", DISPATCH_QUEUE_SERIAL)); // One writer of g_peak
    dispatch_source_set_timer(t, DISPATCH_TIME_NOW, NSEC_PER_SEC / 20, 0);
    dispatch_source_set_event_handler(t, ^{ g_peak = MAX(g_peak, footprint()); });
    dispatch_resume(t);
    return t;
}

#pragma mark - Tests

static NSString *g_dir, *g_fixture;

static NSString *in_dir(NSString *name) { return [g_dir stringByAppendingPathComponent:name]; }

// The sample screen is 1280x800. In a 1280x720 film with 10% padding (72 px) the card is 922x576 at (179, 72).
static const double CX = 179, CY = 72, CW = 922, CH = 576, FIT = 0.72;

static void test_open(void) {
    open_folder(g_fixture);
    NSDictionary *opened = wait_for(@"opened", 20);
    CHECK([opened[@"folder"] isEqual:g_fixture] && [opened[@"info"][@"w"] intValue] == 1280);
    CHECK([opened[@"pointer"][@"moves"] count] > 100);
    // Uneven frames are all found: six seconds at 30 a second, less the missed ones and the still stretch.
    const double *times = g_rec.screenTimes.bytes;
    size_t n = g_rec.screenTimes.length / sizeof(double);
    CHECK(n > 120 && n < 170 && times[0] == 0 && fabs(times[n - 1] - 179 / 30.0) < 0.001);
    double gap = 0;
    for (size_t i = 1; i < n; i++) gap = MAX(gap, times[i] - times[i - 1]);
    CHECK(gap > 0.7); // Nothing was drawn during the still second
    float peaks[600];
    CHECK(cbw_studio_peaks(peaks, 600) == 600);
    // Beeps of 0.6 at whole seconds.
    CHECK(fabsf(peaks[105] - 0.6f) < 0.1f && fabsf(peaks[505] - 0.6f) < 0.1f && fabsf(peaks[150] - 0.05f) < 0.02f);

    cbw_studio_make_strip(8, 40);
    NSDictionary *strip = wait_for(@"strip", 20);
    CHECK([strip[@"w"] intValue] == 8 * 64 && [strip[@"h"] intValue] == 40);
    NSMutableData *pixels = [NSMutableData dataWithLength:8 * 64 * 40 * 4];
    CHECK(cbw_studio_take_strip(pixels.mutableBytes, pixels.length) == pixels.length);
    const uint8_t *p = (const uint8_t *)pixels.bytes + (20 * 512 + 40) * 4;
    CHECK(p[0] > 180 && p[3] == 255);
}

static void test_frame_at_or_before(void) {
    CBWVideo *video = [[CBWVideo alloc] initWithURL:g_rec.screen times:g_rec.screenTimes];
    const double *times = g_rec.screenTimes.bytes;
    size_t n = g_rec.screenTimes.length / sizeof(double);
    CBWVideo *fresh = [[CBWVideo alloc] initWithURL:g_rec.screen times:g_rec.screenTimes];
    // Jumping back and forth gives the same picture as reading it afresh.
    double asked[] = {0, 0.5, 0.51, 2.9, 1.01, 5.9, 2.5, 2.55, 0.2, 7};
    for (int i = 0; i < 10; i++) {
        size_t k = 0;
        while (k + 1 < n && times[k + 1] <= asked[i] + 0.0005) k++;
        CVPixelBufferRef got = [video frameAt:asked[i]];
        CVPixelBufferRetain(got);
        fresh = [[CBWVideo alloc] initWithURL:g_rec.screen times:g_rec.screenTimes];
        CVPixelBufferRef want = [fresh frameAt:times[k]];
        CHECK(got && want);
        CIImage *a = [CIImage imageWithCVPixelBuffer:got], *b = [CIImage imageWithCVPixelBuffer:want];
        CGImageRef ia = [ci_context() createCGImage:a fromRect:a.extent], ib = [ci_context() createCGImage:b fromRect:b.extent];
        Shot pa = shot_of(ia), pb = shot_of(ib);
        CHECK(difference(pa, pb) < 0.05);
        free(pa.p);
        free(pb.p);
        CGImageRelease(ia);
        CGImageRelease(ib);
        CVPixelBufferRelease(got);
    }
}

static void test_bad_input(void) {
    float row[CBW_STUDIO_ROW];
    plain_row(row, 0);
    NSMutableDictionary *look = plain_look(1280, 720, 30, @[@[@0, @1]]);
    CHECK(set(look, row, CBW_STUDIO_ROW) == 1);
    CHECK(set(look, row, CBW_STUDIO_ROW - 1) == 0 && set(look, row, 0) == 0);
    row[1] = NAN;
    CHECK(set(look, row, CBW_STUDIO_ROW) == 0);
    row[1] = 1;
    look[@"w"] = @1281;
    CHECK(set(look, row, CBW_STUDIO_ROW) == 0);
    look[@"w"] = @1280;
    look[@"cuts"] = @[@[@2, @1]];
    CHECK(set(look, row, CBW_STUDIO_ROW) == 0);
    CHECK(cbw_studio_set((const uint8_t *)"{", 1, row, CBW_STUDIO_ROW) == 0);
    look[@"cuts"] = @[@[@0, @1]];
    for (id bad in @[@"x", @[@"x"], @[@{@"from": @0, @"to": @1}], @[@{@"from": @1, @"to": @1, @"text": @"a"}],
                     @[@{@"from": @2, @"to": @3, @"text": @"a"}, @{@"from": @1, @"to": @2, @"text": @"b"}]]) {
        look[@"captions"] = bad;
        CHECK(set(look, row, CBW_STUDIO_ROW) == 0);
    }
    look[@"captions"] = @[];
    CHECK(set(look, row, CBW_STUDIO_ROW) == 1);

    open_folder(in_dir(@"nowhere.cbwrec"));
    CHECK([next_result(10)[@"why"] containsString:@"not there"]);
    NSString *bad = in_dir(@"bad.cbwrec");
    [NSFileManager.defaultManager createDirectoryAtPath:bad withIntermediateDirectories:NO attributes:nil error:nil];
    open_folder(bad);
    CHECK([next_result(10)[@"why"] containsString:@"description"]);
    [@"{\"version\":1,\"w\":1280,\"h\":800,\"scale\":2,\"seconds\":3}" writeToFile:[bad stringByAppendingPathComponent:@"info.json"]
        atomically:YES encoding:NSUTF8StringEncoding error:nil];
    open_folder(bad);
    CHECK([next_result(10)[@"why"] containsString:@"screen video"]);
    [@"not a movie at all" writeToFile:[bad stringByAppendingPathComponent:@"screen.mov"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    open_folder(bad);
    CHECK([next_result(10)[@"why"] containsString:@"screen video"]);
    export_to(in_dir(@"none.mp4"), 0);
    CHECK([next_result(10)[@"why"] containsString:@"nothing to export"]);
}

static void test_drawing(void) {
    float row[CBW_STUDIO_ROW];
    plain_row(row, 0.5);
    NSMutableDictionary *look = plain_look(1280, 720, 30, @[@[@0, @6]]);
    Shot p = draw_row(look, row);
    CHECK(p.w == 1280 && p.h == 720);
    // Gradient from the top left to the bottom right, the two other corners in between.
    NEAR(at(p, 1, 1), 0xff0000, 6);
    NEAR(at(p, 1278, 718), 0x0000ff, 6);
    NEAR(at(p, 1278, 1), 0x800080, 6);
    NEAR(at(p, 1, 718), 0x800080, 6);
    // The card starts exactly where the padding says, with rounded corners.
    uint32_t left = at(p, CX - 2, 360), inside = at(p, CX + 2, 360);
    CHECK(off(left, 0xececf0) > 60);
    NEAR(inside, 0xececf0, 5);
    CHECK(off(at(p, 640, CY - 2), 0xe4e4e9) > 60);
    NEAR(at(p, 640, CY + 2), 0xe4e4e9, 5);
    CHECK(off(at(p, CX + 2, CY + 2), 0xff00ff) > 60);            // Rounded away
    CHECK(off(at(p, CX + CW - 3, CY + CH - 3), 0x00c000) > 60);
    for (int i = 0; i < 6; i++) { // Colors come through as recorded
        CGRect r = patch_rect(i);
        NEAR(at(p, CX + CGRectGetMidX(r) * CW, CY + CGRectGetMidY(r) * CH), patch_rgb[i], 4);
    }
    save_png(p, in_dir(@"plain.png"));
    free(p.p);

    // A smaller preview is the same picture, smaller.
    CHECK(set(look, row, CBW_STUDIO_ROW) == 1);
    Shot small = still(0, 360);
    CHECK(small.w == 640 && small.h == 360);
    NEAR(at(small, 1, 1), 0xff0000, 8);
    CGRect r = patch_rect(2);
    NEAR(at(small, (CX + CGRectGetMidX(r) * CW) / 2, (CY + CGRectGetMidY(r) * CH) / 2), patch_rgb[2], 6);
    free(small.p);

    // Shadow darkens under the card only.
    look[@"shadow"] = @1;
    Shot shaded = draw_row(look, row);
    look[@"shadow"] = @0;
    p = draw_row(look, row);
    uint32_t with_shadow = at(shaded, 640, CY + CH + 12), without_shadow = at(p, 640, CY + CH + 12);
    CHECK((with_shadow >> 16) + (with_shadow & 255) + 30 < (without_shadow >> 16) + (without_shadow & 255));
    NEAR(at(shaded, 2, 2), 0xff0000, 8);
    free(shaded.p);
    free(p.p);
    look[@"corner"] = @0;

    // Zoom 4 on the third patch puts it in the middle of the card.
    row[1] = 4;
    row[2] = (float)CGRectGetMidX(r);
    row[3] = (float)CGRectGetMidY(r) - 0.1f; // Still inside the screen after zooming: 0.75
    p = draw_row(look, row);
    // The patch's middle is 0.1 of the screen lower, which is 0.4 of the card at zoom 4.
    NEAR(at(p, CX + CW / 2, CY + CH / 2 + 0.4 * CH), patch_rgb[2], 4);
    free(p.p);
    // Near an edge the picture stops at the edge: nothing from outside ever shows.
    row[2] = row[3] = 0;
    p = draw_row(look, row);
    NEAR(at(p, CX + 3, CY + 3), 0xff00ff, 12);
    NEAR(at(p, CX + 14 * FIT * 4 - 6, CY + 3), 0xff00ff, 12);
    NEAR(at(p, CX + 14 * FIT * 4 + 6, CY + 3), 0xe4e4e9, 8);
    free(p.p);
    row[2] = row[3] = 1;
    p = draw_row(look, row);
    NEAR(at(p, CX + CW - 3, CY + CH - 3), 0x00c000, 12);
    free(p.p);

    // Cropping to the bottom right quarter: 640x400 screen pixels, scaled 1.44 into the same card.
    row[1] = 1;
    row[2] = row[3] = 0.5f;
    look[@"crop"] = @[@0.5, @0.5, @0.5, @0.5];
    p = draw_row(look, row);
    NEAR(at(p, CX + CW - 3, CY + CH - 3), 0x00c000, 12);
    NEAR(at(p, CX + (CGRectGetMidX(flash_rect) - 0.5) / 0.5 * CW, CY + (CGRectGetMidY(flash_rect) - 0.5) / 0.5 * CH), 0x101012, 5);
    free(p.p);

    // Every system pointer has its hot spot on or beside its own ink.
    for (NSUInteger i = 0; i < 7; i++) {
        CBWCursor *c = g_rec.cursors[i];
        CGImageRef image = [ci_context() createCGImage:c.image fromRect:c.image.extent];
        Shot ink = shot_of(image);
        CHECK(c.hot.x >= 0 && c.hot.y >= 0 && c.hot.x < ink.w && c.hot.y < ink.h && c.perPoint >= 2);
        double closest = 1e9;
        for (size_t y = 0; y < ink.h; y++) for (size_t x = 0; x < ink.w; x++) // Drawn on black, so look for the white rim
            if ((at(ink, x, y) & 255) > 180) closest = MIN(closest, hypot(x - c.hot.x, y - c.hot.y) / c.perPoint);
        CHECK(closest < 7);
        free(ink.p);
        CGImageRelease(image);
    }
    // The hot spot lands on its point, also with zoom and crop: a stand-in pointer with a black square around it.
    NSArray<CBWCursor *> *real = g_rec.cursors;
    CBWCursor *dot = [CBWCursor new];
    dot.perPoint = 10;
    dot.hot = CGPointMake(60, 40);
    CIImage *square = [[CIImage imageWithColor:ci_color(0x000000, 1)] imageByCroppingToRect:CGRectMake(20, 200 - 80, 80, 80)];
    dot.image = [square imageByCompositingOverImage:[[CIImage imageWithColor:CIColor.clearColor] imageByCroppingToRect:CGRectMake(0, 0, 200, 200)]];
    g_rec.cursors = @[dot, dot, dot, dot, dot, dot, dot];
    double cases[3][4] = {{1, 0.5, 0.5, 0}, {2.5, 0.3, 0.4, 0}, {2, 0.75, 0.75, 0.5}};
    for (int i = 0; i < 3; i++) {
        double z = cases[i][0], crop = cases[i][3];
        look[@"crop"] = @[@(crop), @(crop), @(1 - crop), @(1 - crop)];
        plain_row(row, 0.5);
        row[1] = (float)z;
        row[2] = (float)cases[i][1];
        row[3] = (float)cases[i][2];
        double px = cases[i][1] + 0.03, py = cases[i][2] + 0.02;
        row[4] = (float)px;
        row[5] = (float)py;
        Shot without = draw_row(look, row);
        row[6] = 2;
        Shot with = draw_row(look, row);
        CGRect box = changed(without, with);
        // Output x of a screen share: the middle of the card plus its offset from the middle of the view.
        double ex = CX + CW / 2 + (px - cases[i][1]) / (1 - crop) * z * CW;
        double ey = CY + CH / 2 + (py - cases[i][2]) / (1 - crop) * z * CH;
        CHECK(hypot(CGRectGetMidX(box) - ex, CGRectGetMidY(box) - ey) <= 1.5);
        // Its size follows the card's scale and, more gently, the zoom.
        double side = 80 / 10.0 * 2 * 2 * FIT / (1 - crop) * sqrt(z);
        CHECK(fabs(box.size.width - side) <= 3 && fabs(box.size.height - side) <= 3);
        free(without.p);
        free(with.p);
    }
    g_rec.cursors = real;
    look[@"crop"] = @[@0, @0, @1, @1];

    // A click draws a ring in the click color around its place.
    plain_row(row, 0.5);
    row[8] = 0.3f;
    row[9] = 0.5f;
    row[10] = 0.5f;
    p = draw_row(look, row);
    row[8] = -1;
    Shot calm = draw_row(look, row);
    CGRect ring = changed(calm, p);
    CHECK(fabs(CGRectGetMidX(ring) - 640) < 3 && fabs(CGRectGetMidY(ring) - 360) < 3 && ring.size.width > 30);
    free(p.p);
    free(calm.p);

    // The camera: a circle of 0.3 of the height in the bottom right, mirrored or not.
    plain_row(row, 0.5);
    row[12] = 0.85f;
    row[13] = 0.8f;
    row[14] = 0.3f;
    row[15] = 1;
    row[16] = 1;
    row[17] = 1;
    double mx = 0.85 * 1280, my = 0.8 * 720, radius = 108;
    Shot without = draw_row(look, (float[CBW_STUDIO_ROW]){0.5f, 1, 0.5f, 0.5f, 0, 0, 0, 0, -1, 0, 0, 1});
    p = draw_row(look, row);
    NEAR(at(p, mx - radius + 8, my), 0xd06030, 8);
    NEAR(at(p, mx + radius - 8, my), 0x3060d0, 8);
    NEAR(at(p, mx - radius * 0.85, my - radius * 0.85), at(without, mx - radius * 0.85, my - radius * 0.85), 30); // Outside the circle
    save_png(p, in_dir(@"camera.png"));
    free(p.p);
    look[@"mirror_camera"] = @YES;
    row[16] = 0;
    p = draw_row(look, row);
    NEAR(at(p, mx - radius + 8, my), 0x3060d0, 8);
    NEAR(at(p, mx - radius + 6, my - radius + 6), 0x3060d0, 8); // Square now
    free(p.p);
    // A half faded card is halfway to the background.
    row[11] = 0.5f;
    p = draw_row(look, row);
    uint32_t behind = at(without, CX - 4, 360), middle = at(p, CX + 2, 360);
    CHECK(abs((int)(middle >> 8 & 255) - (int)(0xec + (behind >> 8 & 255)) / 2) < 12);
    free(p.p);
    // A hidden card leaves the background and the camera.
    row[11] = 0;
    p = draw_row(look, row);
    NEAR(at(p, 640, 100), at(without, CX - 4, 100), 80);
    CHECK(off(at(p, 640, CY + 2), 0xe4e4e9) > 60);
    free(p.p);
    free(without.p);

    // A wallpaper fills the output.
    look = plain_look(1280, 720, 30, @[@[@0, @6]]);
    NSString *paper = in_dir(@"paper.png");
    Shot green = {100, 300, calloc(100 * 300, 4)};
    for (int i = 0; i < 100 * 300; i++) green.p[i * 4 + 1] = 200;
    save_png(green, paper);
    free(green.p);
    look[@"wallpaper"] = paper;
    plain_row(row, 0.5);
    p = draw_row(look, row);
    NEAR(at(p, 2, 2), 0x00c800, 4);
    NEAR(at(p, 1277, 717), 0x00c800, 4);
    free(p.p);

    // Motion blur softens a fast move and leaves a still camera alone.
    look = plain_look(1280, 720, 30, @[@[@0, @6]]);
    float three[3 * CBW_STUDIO_ROW];
    for (int i = 0; i < 3; i++) {
        plain_row(three + i * CBW_STUDIO_ROW, 0.5);
        three[i * CBW_STUDIO_ROW + 1] = 2;
        three[i * CBW_STUDIO_ROW + 2] = 0.35f + i * 0.05f;
    }
    CHECK(set(look, three, 3 * CBW_STUDIO_ROW) == 1);
    Shot sharp = still(1, 0);
    for (int i = 0; i < 3; i++) three[i * CBW_STUDIO_ROW + 18] = 1;
    CHECK(set(look, three, 3 * CBW_STUDIO_ROW) == 1);
    Shot soft = still(1, 0);
    CHECK(difference(sharp, soft) > 0.5);
    NEAR(at(soft, CX + 1, CY + CH / 2), at(sharp, CX + 1, CY + CH / 2), 80); // Still filled to the edge
    save_png(soft, in_dir(@"blur.png"));
    for (int i = 0; i < 3; i++) three[i * CBW_STUDIO_ROW + 2] = 0.4f;
    CHECK(set(look, three, 3 * CBW_STUDIO_ROW) == 1);
    Shot stillBlur = still(1, 0);
    for (int i = 0; i < 3; i++) three[i * CBW_STUDIO_ROW + 18] = 0;
    CHECK(set(look, three, 3 * CBW_STUDIO_ROW) == 1);
    Shot stillSharp = still(1, 0);
    CHECK(difference(stillBlur, stillSharp) < 0.01);
    free(sharp.p);
    free(soft.p);
    free(stillBlur.p);
    free(stillSharp.p);
}

static int count_near(Shot p, CGRect r, uint32_t color, int within) {
    int n = 0;
    for (size_t y = CGRectGetMinY(r); y < CGRectGetMaxY(r); y++)
        for (size_t x = CGRectGetMinX(r); x < CGRectGetMaxX(r); x++) n += off(at(p, x, y), color) <= within;
    return n;
}

// Where a caption lands on an otherwise identical picture.
static CGRect caption_box(NSDictionary *look, NSString *text, const float *row, Shot *out) {
    NSMutableDictionary *with = [look mutableCopy];
    with[@"captions"] = @[];
    Shot without = draw_row(with, row);
    with[@"captions"] = @[@{@"from": @0, @"to": @6, @"text": text}];
    Shot p = draw_row(with, row);
    CGRect r = changed(without, p);
    free(without.p);
    if (out) *out = p;
    else free(p.p);
    return r;
}

static NSString *const LONG_CAPTION = @"Small captions must stay easy to read on light and dark pictures, and clear of the camera.";

static void test_captions(void) {
    float row[CBW_STUDIO_ROW];
    plain_row(row, 0.5);
    NSMutableDictionary *look = plain_look(1280, 720, 30, @[@[@0, @6]]);
    Shot p;
    CGRect r = caption_box(look, @"Hello there", row, &p);
    CHECK(fabs(CGRectGetMidX(r) - 640) < 3 && fabs(CGRectGetMaxY(r) - (720 - 32)) < 4 && r.size.height < 70 && r.size.width < 320);
    CHECK(count_near(p, r, 0xffffff, 30) > 100);
    save_png(p, in_dir(@"caption.png"));
    free(p.p);

    // Only during its time: before the first, between two, and during one.
    NSArray *two = @[@{@"from": @1, @"to": @2, @"text": @"Later"}, @{@"from": @3, @"to": @4, @"text": @"Latest"}];
    double times[] = {0.5, 1.5, 2.5, 3.5, 4.5};
    for (int i = 0; i < 5; i++) {
        row[0] = (float)times[i];
        look[@"captions"] = @[];
        Shot bare = draw_row(look, row);
        look[@"captions"] = two;
        Shot worded = draw_row(look, row);
        CHECK(i == 1 || i == 3 ? difference(bare, worded) > 0.2 : difference(bare, worded) < 0.01);
        free(bare.p);
        free(worded.p);
    }
    row[0] = 0.5f;

    look[@"caption_top"] = @YES;
    r = caption_box(look, @"Hello there", row, NULL);
    CHECK(fabs(CGRectGetMinY(r) - 32) < 4);
    look[@"caption_top"] = @NO;

    // Larger letters, and no box: white letters with a dark edge, on a white and on a black picture.
    CGRect medium = caption_box(look, @"Hello there", row, NULL);
    look[@"caption_size"] = @0.06;
    CHECK(caption_box(look, @"Hello there", row, NULL).size.height > medium.size.height + 8);
    look[@"caption_size"] = @0.046;
    look[@"caption_back"] = @NO;
    for (NSNumber *back in @[@0xffffff, @0x000000]) {
        look[@"back"] = @[back, back];
        float hidden[CBW_STUDIO_ROW];
        memcpy(hidden, row, sizeof row);
        hidden[11] = 0; // Only the background
        look[@"captions"] = @[@{@"from": @0, @"to": @6, @"text": @"Outlined"}];
        p = draw_row(look, hidden);
        CGRect where = CGRectMake(500, 630, 280, 70);
        CHECK(count_near(p, where, 0xffffff, 20) > 80 && count_near(p, where, 0x000000, 40) > 80);
        save_png(p, in_dir(back.intValue ? @"caption-white.png" : @"caption-black.png"));
        free(p.p);
    }
    look[@"caption_back"] = @YES;
    look[@"back"] = @[@0xff0000, @0x0000ff];

    // The same lines whatever size the picture is drawn at.
    look[@"captions"] = @[];
    Shot none = draw_row(look, row), small_none = still(0, 360);
    look[@"captions"] = @[@{@"from": @0, @"to": @6, @"text": LONG_CAPTION}];
    p = draw_row(look, row);
    Shot small = still(0, 360);
    CGRect full = changed(none, p), half = changed(small_none, small);
    CHECK(small.h == 360 && fabs(half.size.width * 2 - full.size.width) < 8 && fabs(half.size.height * 2 - full.size.height) < 8);
    free(none.p);
    free(small_none.p);
    free(small.p);
    free(p.p);

    // Clear of the camera bubble: beside it, in a wide and a tall film, on either side.
    struct { size_t w, h; float x, y, size; } cams[] = {
        {1280, 720, 0.88f, 0.84f, 0.24f}, {1280, 720, 0.12f, 0.84f, 0.24f}, {720, 1280, 0.82f, 0.9f, 0.135f}, {1280, 720, 0.8f, 0.75f, 0.45f}};
    for (int i = 0; i < 4; i++) {
        NSMutableDictionary *film = plain_look(cams[i].w, cams[i].h, 30, @[@[@0, @6]]);
        float with[CBW_STUDIO_ROW];
        plain_row(with, 0.5);
        with[12] = cams[i].x;
        with[13] = cams[i].y;
        with[14] = cams[i].size;
        with[15] = with[16] = with[17] = 1;
        r = caption_box(film, LONG_CAPTION, with, &p);
        double side = cams[i].size * cams[i].h;
        CGRect bubble = CGRectMake(cams[i].x * cams[i].w - side / 2, cams[i].y * cams[i].h - side / 2, side, side);
        CHECK(!CGRectIntersectsRect(r, bubble));
        CHECK(CGRectGetMinX(r) >= 0 && CGRectGetMaxX(r) <= cams[i].w && CGRectGetMaxY(r) <= cams[i].h);
        save_png(p, in_dir([NSString stringWithFormat:@"caption-camera%d.png", i]));
        free(p.p);
    }
    // A camera too large to stand beside: the caption goes above it.
    float large[CBW_STUDIO_ROW];
    plain_row(large, 0.5);
    large[12] = 0.5f, large[13] = 0.75f, large[14] = 0.45f, large[15] = large[16] = large[17] = 1;
    r = caption_box(plain_look(720, 720, 30, @[@[@0, @6]]), @"Above the camera", large, NULL);
    CHECK(CGRectGetMaxY(r) <= 720 * (0.75 - 0.225));
    // A wall of text shrinks and still fits.
    NSString *wall = [@"" stringByPaddingToLength:600 withString:@"many words " startingAtIndex:0];
    r = caption_box(plain_look(720, 1280, 30, @[@[@0, @6]]), wall, row, NULL);
    CHECK(CGRectGetMinX(r) >= 0 && CGRectGetMaxX(r) <= 720 && r.size.height < 500);
}

// A look with everything on, and rows that move, for export and for looking at.
static NSMutableDictionary *rich_look(size_t w, size_t h, double fps, NSArray *cuts) {
    NSMutableDictionary *look = plain_look(w, h, fps, cuts);
    look[@"back"] = @[@0x5b4bd6, @0xe0668a];
    look[@"pad"] = @0.07;
    look[@"corner"] = @0.025;
    look[@"shadow"] = @0.7;
    look[@"system"] = @1;
    return look;
}

static NSMutableData *rich_rows(NSArray *cuts, double fps) {
    NSMutableData *rows = plain_rows(cuts, fps);
    float *r = rows.mutableBytes;
    size_t n = rows.length / (CBW_STUDIO_ROW * sizeof(float));
    for (size_t i = 0; i < n; i++, r += CBW_STUDIO_ROW) {
        double t = i / fps, total = n / fps;
        double z = MIN(MAX((t - total * 0.3) * 1.6, 0), 1) * MIN(MAX((total * 0.85 - t) * 1.6, 0), 1);
        z = z * z * (3 - 2 * z);
        r[1] = (float)(1 + z);
        r[2] = 0.45f;
        r[3] = 0.35f;
        r[4] = (float)(0.45 + 0.12 * sin(t * 1.4));
        r[5] = (float)(0.38 + 0.1 * cos(t * 1.1));
        r[6] = 1.6f;
        r[7] = (float)(t > total * 0.6 ? 2 : t > total * 0.4 ? 1 : 0);
        double since = fmod(t, 1.7);
        if (since < 0.45) {
            r[8] = (float)(since / 0.45);
            r[9] = r[4];
            r[10] = r[5];
        }
        r[12] = 0.88f;
        r[13] = 0.82f;
        r[14] = 0.24f;
        r[15] = 1;
        r[16] = 1;
        r[17] = 1;
    }
    return rows;
}

static void test_export(void) {
    open_folder(g_fixture);
    wait_for(@"opened", 20);
    NSArray *cuts = @[@[@0.5, @2.5], @[@3.2, @5.0]];
    double fps = 30;
    NSMutableDictionary *look = rich_look(1280, 720, fps, cuts);
    look[@"system"] = @0; // Only the beeps, so their starts can be found
    look[@"captions"] = @[@{@"from": @0, @"to": @6, @"text": @"The same in the preview and the film"}];
    look[@"caption_top"] = @YES;
    NSMutableData *rows = rich_rows(cuts, fps);
    size_t n = rows.length / (CBW_STUDIO_ROW * sizeof(float));
    float *r = rows.mutableBytes;
    for (size_t i = 0; i < n; i++) r[i * CBW_STUDIO_ROW + 1] = 1; // No zoom: the flash stays where it is
    CHECK(set(look, r, n * CBW_STUDIO_ROW) == 1 && n == 114);

    NSString *out = in_dir(@"film");
    [NSFileManager.defaultManager createDirectoryAtPath:out withIntermediateDirectories:NO attributes:nil error:nil];
    NSString *mp4 = [out stringByAppendingPathComponent:@"Film é.mp4"];
    export_to(mp4, 0);
    export_to(mp4, 0);
    CHECK([next_result(10)[@"why"] containsString:@"still running"]);
    NSDictionary *done = wait_for(@"exported", 30);
    CHECK([done[@"path"] isEqual:mp4] && [done[@"bytes"] longValue] > 100000);
    CHECK([files_in(out) isEqual:@[@"Film é.mp4"]]);

    CHECK(fabs(seconds_of(mp4) - 3.8) < 0.001);
    CHECK(frame_times([NSURL fileURLWithPath:mp4], NULL).length / sizeof(double) == 114);
    // Fast start: what describes the film comes before the film itself.
    NSData *bytes = [NSData dataWithContentsOfFile:mp4];
    NSRange moov = [bytes rangeOfData:[@"moov" dataUsingEncoding:NSASCIIStringEncoding] options:0 range:NSMakeRange(0, bytes.length)];
    NSRange mdat = [bytes rangeOfData:[@"mdat" dataUsingEncoding:NSASCIIStringEncoding] options:0 range:NSMakeRange(0, bytes.length)];
    CHECK(moov.location < mdat.location);

    // What was shown is what was written.
    CHECK(set(look, r, n * CBW_STUDIO_ROW) == 1);
    for (int i = 0; i < 3; i++) {
        uint64_t frame = (uint64_t[]){4, 61, 100}[i];
        Shot shown = still(frame, 0), written = film_frame(mp4, frame / fps);
        double d = difference(shown, written);
        printf("frame %llu: preview and film differ by %.2f of 255\n", frame, d);
        CHECK(d < 2.5);
        for (int k = 0; k < 6; k++) { // Pixels inside flat patches
            CGRect q = patch_rect(k);
            double pad = 0.07 * 720, fit = MIN((1280 - 2 * pad) / 1280, (720 - 2 * pad) / 800);
            double x = (1280 - 1280 * fit) / 2 + CGRectGetMidX(q) * 1280 * fit, y = (720 - 800 * fit) / 2 + CGRectGetMidY(q) * 800 * fit;
            NEAR(at(written, x, y), patch_rgb[k], 6);
            NEAR(at(shown, x, y), patch_rgb[k], 4);
        }
        if (i == 1) {
            save_png(shown, in_dir(@"shown.png"));
            save_png(written, in_dir(@"written.png"));
        }
        free(shown.p);
        free(written.p);
    }

    // Flashes and beeps after the cuts: seconds 1, 2, 4 of the recording are 0.5, 1.5 and 2.8 of the film.
    NSMutableArray *flashes = [NSMutableArray array];
    double pad = 0.07 * 720, fit = MIN((1280 - 2 * pad) / 1280, (720 - 2 * pad) / 800);
    double fx = (1280 - 1280 * fit) / 2 + CGRectGetMidX(flash_rect) * 1280 * fit, fy = (720 - 800 * fit) / 2 + 0.79 * 800 * fit;
    for (size_t i = 0; i < n; i++) r[i * CBW_STUDIO_ROW + 17] = 0;
    CHECK(set(look, r, n * CBW_STUDIO_ROW) == 1);
    NSString *sync = [out stringByAppendingPathComponent:@"sync.mp4"];
    export_to(sync, 1);
    wait_for(@"exported", 30);
    for (int i = 0; i < 4; i++) {
        uint64_t frame = (uint64_t[]){4, 59, 61, 113}[i];
        Shot shown = still(frame, 0), written = film_frame(sync, (frame + 0.1) / fps);
        double d = difference(shown, written);
        printf("frame %llu: preview and HEVC film differ by %.2f of 255\n", frame, d);
        CHECK(d < 2.5);
        free(shown.p);
        free(written.p);
    }
    BOOL lit = NO;
    for (size_t i = 0; i < n; i++) @autoreleasepool {
        Shot p = film_frame(sync, (i + 0.5) / fps);
        BOOL now = (at(p, fx, fy) & 255) > 180;
        if (now && !lit) [flashes addObject:@(i / fps)];
        lit = now;
        free(p.p);
    }
    NSMutableArray *beeps = [NSMutableArray array];
    __block double quiet_until = 0;
    read_samples([NSURL fileURLWithPath:sync], 48000, ^(const float *s, size_t count, size_t start) {
        for (size_t i = 0; i < count; i++) {
            double t = (start + i) / 48000.0;
            if (fabsf(s[i * 2]) > 0.2f && t > quiet_until) {
                [beeps addObject:@(t)];
                quiet_until = t + 0.3;
            }
        }
    });
    CHECK(flashes.count == 3 && beeps.count == 3);
    for (int i = 0; i < 3; i++) {
        double want = (double[]){0.5, 1.5, 2.8}[i];
        printf("flash %.3f beep %.3f (wanted %.1f)\n", [flashes[i] doubleValue], [beeps[i] doubleValue], want);
        CHECK(fabs([flashes[i] doubleValue] - want) <= 1.01 / fps && fabs([beeps[i] doubleValue] - [flashes[i] doubleValue]) <= 2 / fps);
    }

    // Nothing is replaced.
    NSData *before = [NSData dataWithContentsOfFile:mp4];
    export_to(mp4, 0);
    done = wait_for(@"exported", 30);
    CHECK([[done[@"path"] lastPathComponent] isEqual:@"Film é 2.mp4"]);
    CHECK([[NSData dataWithContentsOfFile:mp4] isEqual:before]);

    // Cancelling leaves nothing behind.
    NSArray *had = files_in(out);
    for (uint32_t kind = 0; kind < 3; kind++) {
        export_to([out stringByAppendingPathComponent:kind == 2 ? @"no.gif" : @"no.mp4"], kind);
        pump(0.12);
        cbw_studio_cancel_export();
        CHECK([wait_for(@"cancelled", 20)[@"kind"] isEqual:@"cancelled"]);
        CHECK([files_in(out) isEqual:had]);
    }

    // GIF: right length, no more than 960 wide, loops.
    NSString *gif = [out stringByAppendingPathComponent:@"Film.gif"];
    export_to(gif, 2);
    done = wait_for(@"exported", 40);
    CGImageSourceRef g = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:gif], NULL);
    double length = 0;
    for (size_t i = 0; i < CGImageSourceGetCount(g); i++) {
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(g, i, NULL));
        length += [props[(id)kCGImagePropertyGIFDictionary][(id)kCGImagePropertyGIFUnclampedDelayTime] doubleValue];
        CHECK([props[(id)kCGImagePropertyPixelWidth] intValue] == 960 && [props[(id)kCGImagePropertyPixelHeight] intValue] == 540);
    }
    printf("gif: %zu pictures, %.2f s, %.0f KB\n", CGImageSourceGetCount(g), length, [done[@"bytes"] doubleValue] / 1024);
    CHECK(fabs(length - 3.8) < 0.07);
    // Pictures that only store what changed still add up to the whole.
    CGImageRef first = CGImageSourceCreateImageAtIndex(g, 20, NULL);
    Shot frame = shot_of(first);
    save_png(frame, in_dir(@"gif.png"));
    CHECK(set(look, r, n * CBW_STUDIO_ROW) == 1);
    Shot drawn = still(40, 540);
    double d = difference(frame, drawn);
    printf("gif picture 20 differs from the preview by %.2f of 255\n", d);
    CHECK(d < 5);
    free(drawn.p);
    free(frame.p);
    CGImageRelease(first);
    CFRelease(g);

    // A folder that cannot be written to.
    NSString *locked = in_dir(@"locked");
    [NSFileManager.defaultManager createDirectoryAtPath:locked withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions: @0555} error:nil];
    export_to([locked stringByAppendingPathComponent:@"x.mp4"], 0);
    CHECK([next_result(10)[@"why"] containsString:@"cannot save"]);

    // Closing during an export is safe and the export still finishes.
    export_to([out stringByAppendingPathComponent:@"closed.mp4"], 0);
    cbw_studio_close();
    wait_for(@"exported", 30);
    open_folder(g_fixture);
    wait_for(@"opened", 20);
    // So is opening another one.
    CHECK(set(look, r, n * CBW_STUDIO_ROW) == 1);
    export_to([out stringByAppendingPathComponent:@"reopened.mp4"], 1);
    open_folder(g_fixture);
    BOOL opened = NO, exported = NO;
    while (!opened || !exported) {
        NSDictionary *result = next_result(30);
        CHECK(result && ![result[@"kind"] isEqual:@"failed"]);
        opened = opened || [result[@"kind"] isEqual:@"opened"];
        exported = exported || [result[@"kind"] isEqual:@"exported"];
    }
    CHECK(fabs(seconds_of([out stringByAppendingPathComponent:@"reopened.mp4"]) - 3.8) < 0.001);
}

// The loudest step between two neighboring samples, and the loudest sample.
static void loudness(NSString *path, double *step, double *peak) {
    __block float last = 0, s_max = 0, p_max = 0;
    read_samples([NSURL fileURLWithPath:path], 48000, ^(const float *s, size_t n, __unused size_t start) {
        for (size_t i = 0; i < n; i++) {
            s_max = MAX(s_max, fabsf(s[i * 2] - last));
            p_max = MAX(p_max, MAX(fabsf(s[i * 2]), fabsf(s[i * 2 + 1])));
            last = s[i * 2];
        }
    });
    *step = s_max;
    *peak = p_max;
}

static void test_sound(void) {
    // Only the hum, cut into many uneven pieces, one of them past the end.
    NSMutableArray *cuts = [NSMutableArray array];
    for (int i = 0; i < 40; i++) [cuts addObject:@[@(i / 7.0 + 0.0013), @(i / 7.0 + 0.0891)]];
    [cuts addObject:@[@5.9, @6.4]];
    NSMutableData *rows = plain_rows(cuts, 30);
    NSMutableDictionary *look = plain_look(320, 180, 30, cuts);
    look[@"mic"] = @0;
    for (int volume = 1; volume <= 2; volume++) {
        look[@"system"] = @(volume);
        CHECK(set(look, rows.bytes, rows.length / sizeof(float)) == 1);
        NSString *out = in_dir([NSString stringWithFormat:@"hum%d.mp4", volume]);
        export_to(out, 0);
        wait_for(@"exported", 30);
        double step, peak;
        loudness(out, &step, &peak);
        printf("volume %d: peak %.3f, largest step %.4f\n", volume, peak, step);
        // A 220 Hz hum at 0.05 moves 0.0014 a sample at most; a hard cut would jump by up to 0.1.
        CHECK(fabs(peak - 0.05 * volume) < 0.006 * volume && step < 0.004 * volume);
    }
}

// Sound handed over in two separate pieces of memory, with one sample pair across the join.
static void test_fade_pieces(void) {
    enum { N = 1000, SPLIT = 8 * 500 + 3 };
    static float all[N * 2];
    for (int i = 0; i < N * 2; i++) all[i] = 0.5f;
    CMBlockBufferRef block = NULL;
    CHECK(CMBlockBufferCreateEmpty(NULL, 2, 0, &block) == noErr);
    size_t sizes[2] = {SPLIT, sizeof all - SPLIT};
    char *memory[2];
    for (int i = 0; i < 2; i++) {
        memory[i] = malloc(sizes[i]);
        memcpy(memory[i], (char *)all + (i ? SPLIT : 0), sizes[i]);
        CHECK(CMBlockBufferAppendMemoryBlock(block, memory[i], sizes[i], kCFAllocatorNull, NULL, 0, sizes[i], 0) == noErr);
    }
    CHECK(!CMBlockBufferIsRangeContiguous(block, 0, sizeof all));
    AudioStreamBasicDescription f = {48000, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 8, 1, 8, 2, 32, 0};
    CMAudioFormatDescriptionRef format = NULL;
    CHECK(CMAudioFormatDescriptionCreate(NULL, &f, 0, NULL, 0, NULL, NULL, &format) == noErr);
    CMSampleBufferRef s = NULL;
    CHECK(CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, format, N, CMTimeMake(0, 48000), NULL, &s) == noErr);
    int64_t ends[2] = {500, 1000};
    size_t cut = 0;
    CMSampleBufferRef faded_copy = new_faded(s, ends, 2, &cut);
    CHECK(faded_copy && CMSampleBufferGetNumSamples(faded_copy) == N);
    static float got[N * 2];
    CHECK(CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(faded_copy), 0, sizeof got, got) == noErr);
    CHECK(got[0] < 0.01f && got[499 * 2] < 0.01f && got[500 * 2] < 0.01f && got[999 * 2 + 1] < 0.01f);
    CHECK(got[250 * 2] > 0.1f && got[250 * 2 + 1] == got[250 * 2]);
    for (int i = 0; i < 2; i++) CHECK(!memcmp(memory[i], (char *)all + (i ? SPLIT : 0), sizes[i])); // The source is left alone
    CFRelease(faded_copy);
    CFRelease(s);
    CFRelease(format);
    // Anything but stereo floats is refused.
    f = (AudioStreamBasicDescription){48000, kAudioFormatLinearPCM, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 4, 1, 4, 2, 16, 0};
    CHECK(CMAudioFormatDescriptionCreate(NULL, &f, 0, NULL, 0, NULL, NULL, &format) == noErr);
    CHECK(CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, format, N, CMTimeMake(0, 48000), NULL, &s) == noErr);
    CHECK(!new_faded(s, ends, 2, &cut));
    CFRelease(s);
    CFRelease(format);
    CFRelease(block);
    free(memory[0]);
    free(memory[1]);
}

// Wrong types, impossible numbers and junk in the files of a recording.
static void test_damaged(void) {
    NSString *folder = in_dir(@"damaged.cbwrec");
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:nil];
    NSString *(^in)(NSString *) = ^(NSString *name) { return [folder stringByAppendingPathComponent:name]; };
    CHECK([NSFileManager.defaultManager copyItemAtPath:[g_fixture stringByAppendingPathComponent:@"screen.mov"] toPath:in(@"screen.mov") error:nil]);
    void (^put)(NSString *, NSString *) = ^(NSString *name, NSString *content) {
        [content writeToFile:in(name) atomically:YES encoding:NSUTF8StringEncoding error:nil];
    };
    for (NSString *info in @[@"[1,2]", @"{\"w\":\"wide\",\"h\":800}", @"{\"w\":1e300,\"h\":800}", @"{\"w\":NaN}"]) {
        put(@"info.json", info);
        open_folder(folder);
        CHECK([next_result(10)[@"kind"] isEqual:@"failed"]);
    }
    put(@"info.json", @"{\"version\":\"x\",\"w\":1280,\"h\":800,\"scale\":\"two\",\"seconds\":1e300}");
    put(@"mic.mov", @"junk");
    put(@"camera.mov", @"junk");
    put(@"pointer.json", @"{\"moves\":[[0,0.5,0.5],[1,\"a\",2],7,[1,2]],\"clicks\":\"no\",\"shapes\":[[0,\"hand\"],[1,5]]}");
    open_folder(folder);
    NSDictionary *opened = wait_for(@"opened", 20);
    CHECK([opened[@"pointer"][@"moves"] count] == 1 && [opened[@"pointer"][@"clicks"] count] == 0 && [opened[@"pointer"][@"shapes"] count] == 1);
    CHECK([opened[@"info"][@"seconds"] doubleValue] < 10);
    CHECK([NSFileManager.defaultManager removeItemAtPath:in(@"pointer.json") error:nil]);
    NSMutableData *log = [[@"m nan 1 1\nm 1 0.5 0.5\nc 1 inf 0 0\nc 1 0.5 0.5 1\ns 1 " dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    static const char junk[] = "\xff\xfe\n\0\0\ns 2 grab\nm 3 0.1";
    [log appendBytes:junk length:sizeof junk - 1];
    [log writeToFile:in(@"pointer.log") atomically:YES];
    open_folder(folder);
    opened = wait_for(@"opened", 20);
    NSDictionary *pointer = opened[@"pointer"];
    CHECK([pointer[@"moves"] count] == 1 && [pointer[@"clicks"] count] == 1);
    CHECK([pointer[@"shapes"] isEqual:(@[@[@1, @"other"], @[@2, @"grab"]])]);
    float row[CBW_STUDIO_ROW];
    plain_row(row, 1);
    NSMutableDictionary *look = plain_look(640, 360, 30, @[@[@0, @1]]);
    look[@"back"] = @[@-5, @1e12];
    look[@"wallpaper"] = in(@"mic.mov");
    row[6] = 1;
    row[7] = 1e30f;
    Shot p = draw_row(look, row);
    CHECK(p.w == 640);
    free(p.p);
    look[@"cuts"] = @[@[@0, @1e300]];
    CHECK(set(look, row, CBW_STUDIO_ROW) == 0);
}

static void run(NSString *tool, NSArray *args) {
    NSTask *task = [NSTask launchedTaskWithExecutableURL:[NSURL fileURLWithPath:tool] arguments:args error:nil terminationHandler:nil];
    [task waitUntilExit];
    CHECK(task.terminationStatus == 0);
}

static void test_disk_full(void) {
    NSString *image = in_dir(@"small.dmg"), *mount = in_dir(@"small");
    run(@"/usr/bin/hdiutil", @[@"create", @"-quiet", @"-size", @"3m", @"-fs", @"HFS+", @"-volname", @"cbwtest", image]);
    run(@"/usr/bin/hdiutil", @[@"attach", @"-quiet", @"-nobrowse", @"-mountpoint", mount, image]);
    NSArray *cuts = @[@[@0, @6]];
    NSMutableData *rows = rich_rows(cuts, 60);
    CHECK(set(rich_look(2560, 1440, 60, cuts), rows.bytes, rows.length / sizeof(float)) == 1);
    NSArray *had = files_in(mount);
    for (uint32_t kind = 0; kind < 3; kind++) {
        export_to([mount stringByAppendingPathComponent:kind == 2 ? @"full.gif" : @"full.mp4"], kind);
        NSDictionary *r = next_result(40);
        while ([r[@"kind"] isEqual:@"progress"]) r = next_result(40);
        printf("full disk, kind %u: %s %s\n", kind, [r[@"kind"] UTF8String], [r[@"why"] UTF8String] ?: "");
        CHECK([r[@"kind"] isEqual:@"failed"] && [r[@"why"] isEqual:@"The disk is full."]);
        CHECK([files_in(mount) isEqual:had]);
    }
    run(@"/usr/bin/hdiutil", @[@"detach", @"-quiet", mount]);
}

static void test_play_and_scrub(void) {
    open_folder(g_fixture);
    wait_for(@"opened", 20);
    dispatch_source_t memory = watch_memory();
    NSArray *cuts = @[@[@0.5, @1.5], @[@3.2, @4.2]];
    NSMutableData *rows = rich_rows(cuts, 30);
    NSDictionary *look = rich_look(1280, 720, 30, cuts);
    CHECK(set(look, rows.bytes, rows.length / sizeof(float)) == 1);
    cbw_studio_play(0, 360);
    CFTimeInterval start = CACurrentMediaTime();
    uint64_t last = 0, seen = 0;
    BOOL changed_look = NO;
    for (;;) {
        NSDictionary *r = next_result(5);
        CHECK(r);
        if ([r[@"kind"] isEqual:@"ended"]) break;
        CHECK([r[@"kind"] isEqual:@"frame"] && cbw_studio_position() >= last && cbw_studio_frame());
        if (cbw_studio_position() > last || !seen) seen++;
        last = cbw_studio_position();
        if (last > 30 && !changed_look) { // A new look while playing
            changed_look = YES;
            NSMutableDictionary *other = [look mutableCopy];
            other[@"pad"] = @0.2;
            CHECK(set(other, rows.bytes, rows.length / sizeof(float)) == 1);
        }
    }
    double took = CACurrentMediaTime() - start;
    printf("played 2 s of film in %.2f s: %llu of 60 pictures, last %llu\n", took, seen, last);
    CHECK(last == 59 && seen > 50 && took > 1.9 && took < 3.2);
    // Pause stops it, and playing from the middle starts there.
    cbw_studio_play(40, 360);
    wait_for(@"frame", 5);
    CHECK(cbw_studio_position() >= 40);
    cbw_studio_pause();
    pump(0.2);
    while (next_result(0.05)) {}
    CHECK(!next_result(0.3));

    // Without any sound it plays by the Mac's clock.
    NSMutableDictionary *silent = [look mutableCopy];
    silent[@"mic"] = silent[@"system"] = @0;
    CHECK(set(silent, rows.bytes, rows.length / sizeof(float)) == 1);
    start = CACurrentMediaTime();
    cbw_studio_play(30, 360);
    wait_for(@"ended", 5);
    CHECK(CACurrentMediaTime() - start > 0.9 && CACurrentMediaTime() - start < 2);

    // Scrubbing hard: only the newest request matters.
    CHECK(set(look, rows.bytes, rows.length / sizeof(float)) == 1);
    srand(7);
    start = CACurrentMediaTime();
    for (int i = 0; i < 600; i++) {
        cbw_studio_show((uint64_t)(rand() % 70), i % 3 ? 360 : 0);
        if (i % 20 == 0) pump(0.004);
        if (i % 200 == 199) cbw_studio_play((uint64_t)(rand() % 60), 360);
    }
    cbw_studio_show(59, 360);
    CFTimeInterval asked = CACurrentMediaTime();
    do {
        wait_for(@"frame", 10);
    } while (cbw_studio_position() != 59);
    printf("600 requests in %.2f s, the last one shown %.0f ms after asking\n", asked - start, (CACurrentMediaTime() - asked) * 1000);
    CHECK(CACurrentMediaTime() - asked < 1);
    // Open and close in a hurry.
    for (int i = 0; i < 6; i++) {
        open_folder(g_fixture);
        if (i % 2) cbw_studio_close();
    }
    open_folder(g_fixture);
    wait_for(@"opened", 20);
    CHECK(set(look, rows.bytes, rows.length / sizeof(float)) == 1);
    cbw_studio_show(3, 360);
    cbw_studio_close();
    pump(0.3);
    CHECK(!cbw_studio_frame() && !next_result(0.1));
    dispatch_source_cancel(memory);
    printf("peak memory while playing and scrubbing %.0f MB\n", g_peak / 1e6);
#if !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer) // Their own bookkeeping counts too
    CHECK(g_peak < 700e6);
#endif
}

static void test_crash_repair(void) {
    NSString *folder = in_dir(@"crashed.cbwrec");
    write_fixture(folder, 4, 1280, 800, 30, YES);
    open_folder(folder);
    NSDictionary *opened = wait_for(@"opened", 20);
    double seconds = [opened[@"info"][@"seconds"] doubleValue];
    printf("repaired recording: %.2f of 4 s, %lu moves\n", seconds, [opened[@"pointer"][@"moves"] count]);
    CHECK(seconds > 2.5 && seconds <= 4.1);
    CHECK([opened[@"pointer"][@"moves"] count] == 240 && [opened[@"pointer"][@"clicks"] count] == 2 && [opened[@"pointer"][@"shapes"] count] == 3);
    CHECK([read_json([folder stringByAppendingPathComponent:@"info.json"])[@"seconds"] doubleValue] == seconds);
    CHECK([read_json([folder stringByAppendingPathComponent:@"pointer.json"])[@"moves"] count] == 240);
    float row[CBW_STUDIO_ROW];
    plain_row(row, 1.5);
    Shot p = draw_row(plain_look(1280, 720, 30, @[@[@0, @2]]), row);
    NEAR(at(p, CX + 2, 360), 0xececf0, 5);
    free(p.p);

    // Without the camera and the sound files it still works.
    for (NSString *name in @[@"camera.mov", @"mic.mov", @"system.mov", @"pointer.log", @"pointer.json"])
        [NSFileManager.defaultManager removeItemAtPath:[folder stringByAppendingPathComponent:name] error:nil];
    open_folder(folder);
    opened = wait_for(@"opened", 20);
    CHECK([opened[@"pointer"][@"moves"] count] == 0);
    CHECK(set(plain_look(640, 360, 30, @[@[@0, @1]]), plain_rows(@[@[@0, @1]], 30).bytes, 30 * CBW_STUDIO_ROW) == 1);
    export_to(in_dir(@"silent.mp4"), 0);
    wait_for(@"exported", 30);
    CHECK(fabs(seconds_of(in_dir(@"silent.mp4")) - 1) < 0.001);
}

#pragma mark - Measuring

// Ten minutes of 4K film from the big sample, over and over, to see whether memory grows.
static void endurance(NSString *dir) {
    open_folder([dir stringByAppendingPathComponent:@"big60.cbwrec"]);
    wait_for(@"opened", 60);
    NSArray *cuts = @[@[@0, @600]];
    NSMutableData *rows = rich_rows(cuts, 60);
    float *r = rows.mutableBytes;
    for (size_t i = 0; i < rows.length / (CBW_STUDIO_ROW * sizeof(float)); i++) r[i * CBW_STUDIO_ROW] = (float)fmod(i / 60.0, 20);
    CHECK(set(rich_look(3840, 2160, 60, cuts), r, rows.length / sizeof(float)) == 1);
    NSString *out = [dir stringByAppendingPathComponent:@"endurance.mp4"];
    unlink(out.fileSystemRepresentation);
    printf("pid %d\n", getpid());
    export_to(out, 1);
    CFTimeInterval start = CACurrentMediaTime(), told = start;
    double high = 0;
    for (;;) {
        NSDictionary *result = next_result(1);
        high = MAX(high, footprint() / 1e6);
        if ([result[@"kind"] isEqual:@"exported"]) break;
        CHECK(![result[@"kind"] isEqual:@"failed"]);
        if (CACurrentMediaTime() - told > 20) {
            told = CACurrentMediaTime();
            printf("%3.0f s: %.0f MB, highest %.0f MB\n", told - start, footprint() / 1e6, high);
        }
    }
    printf("done in %.0f s, highest %.0f MB\n", CACurrentMediaTime() - start, high);
    unlink(out.fileSystemRepresentation);
}

// A sample export and some of its frames, to look at.
static void samples(NSString *dir) {
    NSString *folder = [dir stringByAppendingPathComponent:@"look.cbwrec"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    if (![NSFileManager.defaultManager fileExistsAtPath:folder]) write_fixture(folder, 8, 2880, 1800, 30, NO);
    open_folder(folder);
    wait_for(@"opened", 60);
    NSArray *cuts = @[@[@0, @8]];
    NSMutableDictionary *look = rich_look(1920, 1080, 60, cuts);
    NSMutableData *rows = rich_rows(cuts, 60);
    CHECK(set(look, rows.bytes, rows.length / sizeof(float)) == 1);
    NSString *out = [dir stringByAppendingPathComponent:@"sample.mp4"];
    export_to(out, 0);
    NSDictionary *done = wait_for(@"exported", 60);
    printf("%s\n", [done[@"path"] UTF8String]);
    double at_times[] = {1.0, 4.45, 5.3};
    for (int i = 0; i < 3; i++) {
        Shot p = film_frame(done[@"path"], at_times[i]);
        save_png(p, [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"frame%d.png", i + 1]]);
        free(p.p);
    }
    // Pieces at full size: the same text unzoomed and zoomed, a corner with its shadow, and the pointer.
    struct { size_t w, h; } sizes[] = {{1920, 1080}, {3840, 2160}};
    for (int k = 0; k < 2; k++) {
        size_t w = sizes[k].w, h = sizes[k].h;
        look = rich_look(w, h, 30, cuts);
        for (int zoom = 1; zoom <= 2; zoom++) {
            float one[CBW_STUDIO_ROW];
            plain_row(one, 1);
            one[1] = (float)zoom;
            one[2] = 0.42f;
            one[3] = 0.33f;
            one[4] = 0.47f;
            one[5] = 0.36f;
            one[6] = 1.6f;
            CHECK(set(look, one, CBW_STUDIO_ROW) == 1);
            NSString *film = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%zu zoom %d.mp4", h, zoom]];
            unlink(film.fileSystemRepresentation);
            export_to(film, 1);
            wait_for(@"exported", 60);
            Shot p = film_frame(film, 0);
            CGContextRef c = CGBitmapContextCreate(p.p, p.w, p.h, 8, p.w * 4, srgb(), (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
            CGImageRef whole = CGBitmapContextCreateImage(c);
            CGRect pieces[] = {CGRectMake(w / 2 - 450, h / 2 - 250, 900, 500), CGRectMake(0, 0, 500, 300)};
            for (int j = 0; j < (zoom == 1 ? 2 : 1); j++) {
                CGImageRef part = CGImageCreateWithImageInRect(whole, pieces[j]);
                Shot s = shot_of(part);
                save_png(s, [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ %zu zoom %d.png", j ? @"corner" : @"text", h, zoom]]);
                free(s.p);
                CGImageRelease(part);
            }
            CGImageRelease(whole);
            CGContextRelease(c);
            free(p.p);
        }
    }
    look = rich_look(1080, 1920, 30, cuts);
    // Every pointer shape, large, on a tall film with a plain wide card.
    float row[CBW_STUDIO_ROW];
    plain_row(row, 1);
    row[1] = 3;
    row[12] = 0.5f;
    row[13] = 0.82f;
    row[14] = 0.22f;
    row[15] = 0.8f;
    row[16] = 0.25f;
    row[17] = 1;
    Shot tall = draw_row(look, row);
    save_png(tall, [dir stringByAppendingPathComponent:@"tall.png"]);
    free(tall.p);
    CIImage *sheet = [[CIImage imageWithColor:ci_color(0xd8d8de, 1)] imageByCroppingToRect:CGRectMake(0, 0, 700, 100)];
    for (NSUInteger i = 0; i < 7; i++) {
        CBWCursor *c = g_rec.cursors[i];
        double k = 2.0 / c.perPoint * 1.6;
        CIImage *p = resampled(c.image, k, k);
        sheet = over(moved(p, 30 + i * 100.0, 50 - p.extent.size.height / 2), sheet);
    }
    CGImageRef image = [ci_context() createCGImage:sheet fromRect:CGRectMake(0, 0, 700, 100)];
    Shot s = shot_of(image);
    save_png(s, [dir stringByAppendingPathComponent:@"pointers.png"]);
    free(s.p);
    CGImageRelease(image);
}

// "speed": 1080p, 1440p and 4K from a 2880x1800 screen. "long": an hour, for memory and opening time. "look": samples.
static void bench(NSString *dir, NSString *what) {
    if ([what isEqual:@"look"]) return samples(dir);
    if ([what isEqual:@"endurance"]) return endurance(dir);
    BOOL hour = [what isEqual:@"long"];
    NSString *folder = [dir stringByAppendingPathComponent:hour ? @"hour.cbwrec" : @"big60.cbwrec"];
    double seconds = hour ? 3600 : 20;
    if (![NSFileManager.defaultManager fileExistsAtPath:folder]) {
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        CFTimeInterval a = CACurrentMediaTime();
        write_fixture(folder, seconds, hour ? 640 : 2880, hour ? 400 : 1800, hour ? 5 : 60, NO);
        printf("made the sample in %.0f s\n", CACurrentMediaTime() - a);
    }
    dispatch_source_t timer = watch_memory();
    printf("memory at the start %.0f MB\n", footprint() / 1e6);
    CFTimeInterval a = CACurrentMediaTime();
    open_folder(folder);
    wait_for(@"opened", 120);
    printf("opened in %.2f s, %.0f MB\n", CACurrentMediaTime() - a, footprint() / 1e6);
    NSArray *cuts = @[@[@0, @(seconds)]];
    struct { size_t w, h; } sizes[] = {{1920, 1080}, {2560, 1440}, {3840, 2160}};
    if (hour) {
        NSDictionary *look = rich_look(1920, 1080, 60, cuts);
        NSMutableData *rows = rich_rows(cuts, 60);
        CHECK(set(look, rows.bytes, rows.length / sizeof(float)) == 1);
        a = CACurrentMediaTime();
        cbw_studio_make_strip(40, 60);
        wait_for(@"strip", 120);
        printf("strip in %.2f s\n", CACurrentMediaTime() - a);
        a = CACurrentMediaTime();
        for (int i = 0; i < 20; i++) free(still((uint64_t)(i * 9973 % 216000), 720).p);
        printf("20 jumps, %.0f ms each, %.0f MB\n", (CACurrentMediaTime() - a) * 50, footprint() / 1e6);
        cbw_studio_play(100000, 720);
        pump(20);
        cbw_studio_pause();
        printf("after 20 s of playing %.0f MB, at frame %llu\n", footprint() / 1e6, cbw_studio_position());
        NSString *out = [dir stringByAppendingPathComponent:@"hour.mp4"];
        export_to(out, 1);
        a = CACurrentMediaTime();
        pump(0.1);
        while (CACurrentMediaTime() - a < 60) next_result(1);
        cbw_studio_cancel_export();
        wait_for(@"cancelled", 30);
        printf("60 s into exporting the hour: peak %.0f MB\n", g_peak / 1e6);
        dispatch_source_cancel(timer);
        return;
    }
    if ([what isEqual:@"captions"]) {
        // The same export without and with a caption on screen all the time, in turns, since other work shares the Mac.
        NSMutableArray *lines = [NSMutableArray array];
        for (int i = 0; i * 2 < seconds; i++)
            [lines addObject:@{@"from": @(i * 2), @"to": @(i * 2 + 2), @"text": [NSString stringWithFormat:@"%d. %@", i, LONG_CAPTION]}];
        double took[3][2] = {{0}};
        for (int k = 0; k < 3; k++) for (int round = 0; round < 6; round++) {
            int on = (round + round / 2) % 2;
            NSMutableDictionary *look = rich_look(sizes[k].w, sizes[k].h, 60, cuts);
            if (on) look[@"captions"] = lines;
            NSMutableData *rows = rich_rows(cuts, 60);
            CHECK(set(look, rows.bytes, rows.length / sizeof(float)) == 1);
            NSString *out = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"c%d-%d.mp4", k, round]];
            unlink(out.fileSystemRepresentation);
            a = CACurrentMediaTime();
            export_to(out, 0);
            wait_for(@"exported", 600);
            took[k][on] += CACurrentMediaTime() - a;
            unlink(out.fileSystemRepresentation);
            if (round == 5) printf("%zup60 H.264, %.0f s of film: %.2f s without captions, %.2f s with (%+.1f%%)\n", sizes[k].h, seconds,
                                   took[k][0] / 3, took[k][1] / 3, (took[k][1] / took[k][0] - 1) * 100);
        }
        dispatch_source_cancel(timer);
        return;
    }
    for (int k = 0; k < 3; k++) {
        NSDictionary *look = rich_look(sizes[k].w, sizes[k].h, 60, cuts);
        NSMutableData *rows = rich_rows(cuts, 60);
        CHECK(set(look, rows.bytes, rows.length / sizeof(float)) == 1);
        for (uint32_t kind = 0; kind < 2; kind++) {
            NSString *out = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%zu %@.mp4", sizes[k].h, kind ? @"hevc" : @"h264"]];
            g_peak = footprint();
            a = CACurrentMediaTime();
            unlink(out.fileSystemRepresentation);
            export_to(out, kind);
            NSDictionary *done = wait_for(@"exported", 600);
            double took = CACurrentMediaTime() - a;
            printf("%zup60 %s: %.1f s of film in %.1f s = %.2f x real time, %.1f MB, peak %.0f MB\n", sizes[k].h, kind ? "HEVC" : "H.264",
                   seconds, took, seconds / took, [done[@"bytes"] doubleValue] / 1e6, g_peak / 1e6);
        }
        // Motion blur all through, which costs the most while the camera zooms.
        float *r = rows.mutableBytes;
        for (size_t i = 0; i < rows.length / (CBW_STUDIO_ROW * sizeof(float)); i++) r[i * CBW_STUDIO_ROW + 18] = 1;
        CHECK(set(look, r, rows.length / sizeof(float)) == 1);
        NSString *blurry = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%zu blur.mp4", sizes[k].h]];
        unlink(blurry.fileSystemRepresentation);
        a = CACurrentMediaTime();
        export_to(blurry, 1);
        wait_for(@"exported", 600);
        printf("%zup60 HEVC with motion blur: %.2f x real time\n", sizes[k].h, seconds / (CACurrentMediaTime() - a));
        // Playing at the size of the preview and at full size.
        for (int full = 0; full < 2; full++) {
            pump(3); // Lets the export's memory go first
            g_peak = footprint();
            cbw_studio_play(0, full ? 0 : 720);
            wait_for(@"frame", 10);
            uint64_t first = cbw_studio_position(), shown = 0, last = first;
            a = CACurrentMediaTime();
            while (CACurrentMediaTime() - a < 8) {
                NSDictionary *r = next_result(1);
                if ([r[@"kind"] isEqual:@"frame"] && cbw_studio_position() != last) shown++, last = cbw_studio_position();
            }
            double took = CACurrentMediaTime() - a;
            cbw_studio_pause();
            printf("playing %zup at %s: %.1f pictures a second, clock moved %.1f a second, peak %.0f MB\n", sizes[k].h,
                   full ? "full size" : "720", shown / took, (last - first) / took, g_peak / 1e6);
            pump(0.2);
            while (next_result(0.05)) {}
        }
    }
    pump(3);
    g_peak = footprint();
    a = CACurrentMediaTime();
    unlink([dir stringByAppendingPathComponent:@"film.gif"].fileSystemRepresentation);
    export_to([dir stringByAppendingPathComponent:@"film.gif"], 2);
    NSDictionary *done = wait_for(@"exported", 600);
    printf("GIF of %.0f s: %.1f s, %.1f MB, peak %.0f MB\n", seconds, CACurrentMediaTime() - a, [done[@"bytes"] doubleValue] / 1e6, g_peak / 1e6);
    dispatch_source_cancel(timer);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        [NSApplication sharedApplication];
        g_muted = YES;
        NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
        (void)argv;
        if (argc >= 3 && [args[1] isEqual:@"--fixture"]) {
            NSMutableArray<NSString *> *rest = [[args subarrayWithRange:NSMakeRange(2, args.count - 2)] mutableCopy];
            BOOL crashed = [rest containsObject:@"--crashed"];
            [rest removeObject:@"--crashed"];
            double seconds = rest.count > 1 ? rest[1].doubleValue : 10;
            size_t w = rest.count > 3 ? (size_t)rest[2].integerValue : 2880, h = rest.count > 3 ? (size_t)rest[3].integerValue : 1800;
            write_fixture(rest[0], seconds, w, h, 30, crashed);
            return 0;
        }
        if (argc >= 3 && [args[1] isEqual:@"--bench"]) {
            bench(args[2], args.count > 3 ? args[3] : @"speed");
            return 0;
        }
        CHECK(argc == 2);
        // A folder of its own each time, since nothing may be replaced.
        g_dir = [args[1] stringByAppendingPathComponent:[NSString stringWithFormat:@"studio-%d", getpid()]];
        CHECK([NSFileManager.defaultManager createDirectoryAtPath:g_dir withIntermediateDirectories:YES attributes:nil error:nil]);
        g_fixture = in_dir(@"Sample é.cbwrec");
        CFTimeInterval start = CACurrentMediaTime();
        write_fixture(g_fixture, 6, 1280, 800, 30, NO);
        printf("fixture %.1f s\n", CACurrentMediaTime() - start);
        struct { const char *name; void (*test)(void); } tests[] = {
            {"open", test_open}, {"frame at or before", test_frame_at_or_before}, {"bad input", test_bad_input}, {"drawing", test_drawing}, {"captions", test_captions}, {"export", test_export}, {"sound", test_sound}, {"sound in pieces", test_fade_pieces}, {"damaged files", test_damaged},
            {"disk full", test_disk_full}, {"play and scrub", test_play_and_scrub}, {"crash repair", test_crash_repair}};
        // Drawing and the rest need the good recording open again after the failures.
        for (size_t i = 0; i < sizeof tests / sizeof *tests; i++) {
            if (i == 3) {
                open_folder(g_fixture);
                wait_for(@"opened", 20);
            }
            start = CACurrentMediaTime();
            tests[i].test();
            printf("ok: %s (%.1f s)\n", tests[i].name, CACurrentMediaTime() - start);
        }
        puts("ok");
    }
    return 0;
}
