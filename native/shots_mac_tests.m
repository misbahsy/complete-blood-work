// Run: clang -fobjc-arc -framework AppKit -framework IOKit -framework ScreenCaptureKit -framework Vision -framework CoreImage -framework CoreVideo -framework UniformTypeIdentifiers native/shots_mac_tests.m -o build/shots_tests && build/shots_tests
#include "shell_mac.m"
#include "shots_mac.m"

#define CHECK(ok) do { if (!(ok)) { fprintf(stderr, "failed: %s (line %d)\n", #ok, __LINE__); exit(1); } } while (0)

static NSString *g_dir;

static NSString *write_sample(void) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:1200 pixelsHigh:800 bitsPerSample:8
        samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSColor.whiteColor set];
    NSRectFill(NSMakeRect(0, 0, 1200, 800));
    NSDictionary *style = @{NSFontAttributeName: [NSFont systemFontOfSize:44], NSForegroundColorAttributeName: NSColor.blackColor};
    [@"Complete Blood Work" drawAtPoint:NSMakePoint(80, 680) withAttributes:style];
    [@"Secret code 4815162342" drawAtPoint:NSMakePoint(80, 560) withAttributes:style];
    [NSGraphicsContext.currentContext flushGraphics];
    NSString *path = [g_dir stringByAppendingPathComponent:@"Sample é.png"];
    [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
    return path;
}

static uint32_t use(NSString *path) { return cbw_shots_use_file((const uint8_t *)path.UTF8String, strlen(path.UTF8String)); }

static uint32_t save(NSString *doc, NSString *path) {
    return cbw_shots_save((const uint8_t *)doc.UTF8String, strlen(doc.UTF8String), (const uint8_t *)path.UTF8String, strlen(path.UTF8String));
}

static uint32_t pixel(CVPixelBufferRef f, size_t x, size_t y) {
    CVPixelBufferLockBaseAddress(f, kCVPixelBufferLock_ReadOnly);
    uint32_t p = *(uint32_t *)((uint8_t *)CVPixelBufferGetBaseAddress(f) + y * CVPixelBufferGetBytesPerRow(f) + x * 4);
    CVPixelBufferUnlockBaseAddress(f, kCVPixelBufferLock_ReadOnly);
    return p;
}

static CVPixelBufferRef render(NSString *doc) {
    return (CVPixelBufferRef)cbw_shots_render((const uint8_t *)doc.UTF8String, strlen(doc.UTF8String));
}

static uint32_t wait_event(void) {
    for (int i = 0; i < 300; i++) {
        uint32_t e = cbw_shell_next_event();
        if (e) return e;
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    return 0;
}

static NSString *words_in_picture(void) {
    CHECK(cbw_shots_read_text() == 1);
    CHECK(wait_event() == CBW_EV_TEXT);
    NSMutableData *out = [NSMutableData dataWithLength:cbw_shots_result_len()];
    CHECK(cbw_shots_take_result(out.mutableBytes, out.length) == out.length && cbw_shots_result_len() == 0);
    return [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        CHECK(cbw_shell_start() >= 0);
        g_dir = argc > 1 ? @(argv[1]) : NSTemporaryDirectory();
        CHECK(cbw_shots_size() == 0 && cbw_shots_read_text() == 0 && cbw_shots_read_area(0, 0, 0, 9, 9) == 0 && render(@"{}") == NULL);
        CHECK(use(@"/nowhere.png") == 0);
        NSString *sample = write_sample();
        CHECK(use(sample) == 1 && cbw_shots_size() == ((uint64_t)1200 << 32 | 800));

        // No marks and no background: the picture itself, the right way up.
        CVPixelBufferRef f = render(@"{\"marks\":[]}");
        CHECK(CVPixelBufferGetWidth(f) == 1200 && CVPixelBufferGetHeight(f) == 800 && pixel(f, 5, 5) == 0xffffffff);
        CHECK([words_in_picture() containsString:@"Complete Blood Work"]);

        // Marks use pixels from the top left of the whole picture, also when it is cropped.
        f = render(@"{\"marks\":[{\"kind\":\"cover\",\"color\":16711680,\"size\":4,\"x0\":300,\"y0\":320,\"x1\":100,\"y1\":300}]}");
        CHECK(pixel(f, 200, 310) == 0xffff0000 && pixel(f, 200, 330) == 0xffffffff && pixel(f, 200, 490) == 0xffffffff);
        f = render(@"{\"cx\":100,\"cy\":200,\"cw\":400,\"ch\":300,\"padding\":50,\"background\":[255,255],\"corner\":0,\"shadow\":0,"
                    "\"marks\":[{\"kind\":\"cover\",\"color\":16711680,\"size\":4,\"x0\":100,\"y0\":300,\"x1\":300,\"y1\":320}]}");
        CHECK(CVPixelBufferGetWidth(f) == 500 && CVPixelBufferGetHeight(f) == 400);
        CHECK(pixel(f, 10, 10) == 0xff0000ff && pixel(f, 60, 160) == 0xffff0000 && pixel(f, 60, 200) == 0xffffffff);

        f = render(@"{\"scale\":0.5,\"padding\":50,\"background\":[255,255],\"marks\":[{\"kind\":\"cover\",\"color\":16711680,\"size\":4,\"x0\":100,\"y0\":300,\"x1\":300,\"y1\":340}]}");
        CHECK(CVPixelBufferGetWidth(f) == 650 && pixel(f, 100, 185) == 0xffff0000 && pixel(f, 10, 10) == 0xff0000ff);

        // Moving a hidden area has to show what it covered before.
        render(@"{\"marks\":[{\"kind\":\"blur\",\"x0\":60,\"y0\":60,\"x1\":620,\"y1\":130}]}");
        f = render(@"{\"marks\":[]}");
        uint32_t darkest = 0xff;
        for (size_t x = 80; x < 500; x++) darkest = MIN(darkest, pixel(f, x, 100) & 0xff);
        CHECK(darkest < 40);

        NSString *all = @"{\"padding\":80,\"corner\":20,\"shadow\":50,\"background\":[8141549,2282478],\"marks\":["
            "{\"kind\":\"blur\",\"color\":0,\"size\":6,\"x0\":60,\"y0\":170,\"x1\":620,\"y1\":250},"
            "{\"kind\":\"arrow\",\"color\":16007990,\"size\":8,\"x0\":900,\"y0\":500,\"x1\":560,\"y1\":110},"
            "{\"kind\":\"box\",\"color\":16007990,\"size\":6,\"x0\":70,\"y0\":60,\"x1\":540,\"y1\":130},"
            "{\"kind\":\"oval\",\"color\":3900150,\"size\":6,\"x0\":80,\"y0\":320,\"x1\":380,\"y1\":460},"
            "{\"kind\":\"line\",\"color\":1483594,\"size\":6,\"x0\":80,\"y0\":520,\"x1\":380,\"y1\":560},"
            "{\"kind\":\"pen\",\"color\":1483594,\"size\":6,\"points\":[450,350,500,300,550,400,600,320,650,400]},"
            "{\"kind\":\"marker\",\"color\":16436245,\"size\":10,\"points\":[80,95,300,95,520,95]},"
            "{\"kind\":\"number\",\"color\":16007990,\"size\":8,\"x0\":960,\"y0\":540,\"text\":\"1\"},"
            "{\"kind\":\"text\",\"color\":16007990,\"size\":7,\"x0\":700,\"y0\":600,\"text\":\"Look here\"}]}";
        CHECK(render(all) != NULL);
        NSString *png = [g_dir stringByAppendingPathComponent:@"all.png"], *jpg = [g_dir stringByAppendingPathComponent:@"all.jpg"];
        CHECK(save(all, png) == 1 && save(all, jpg) == 1 && save(all, @"/nowhere/x.png") == 0);
        CHECK([[NSData dataWithContentsOfFile:jpg] subdataWithRange:NSMakeRange(0, 2)].bytes && ((const uint8_t *)[NSData dataWithContentsOfFile:jpg].bytes)[0] == 0xff);

        // The original is never replaced, however its path is written.
        NSData *before = [NSData dataWithContentsOfFile:sample];
        NSString *link = [g_dir stringByAppendingPathComponent:@"link.png"];
        [NSFileManager.defaultManager removeItemAtPath:link error:nil];
        CHECK([NSFileManager.defaultManager createSymbolicLinkAtPath:link withDestinationPath:sample error:nil]);
        CHECK(save(all, sample) == 2 && save(all, link) == 2 && [[NSData dataWithContentsOfFile:sample] isEqual:before]);

        // Hidden words must not be readable in what is saved, and the original file stays as it was.
        CHECK(use(png) == 1 && cbw_shots_size() == ((uint64_t)1360 << 32 | 960));
        NSString *words = words_in_picture();
        CHECK([words containsString:@"Look here"] && ![words containsString:@"4815"] && ![words containsString:@"Secret"]);
        CHECK(use(sample) == 1 && [words_in_picture() containsString:@"4815162342"]);

        NSDate *start = NSDate.date;
        for (int i = 0; i < 30; i++) render(all);
        printf("draws in %.1f ms\n", -start.timeIntervalSinceNow / 30 * 1000);
        // A 5K screen, shown at the size of a window.
        NSString *big = [g_dir stringByAppendingPathComponent:@"big.png"];
        CHECK(save([all stringByReplacingOccurrencesOfString:@"{\"padding\"" withString:@"{\"scale\":3.76,\"padding\""], big) == 1 && use(big) == 1);
        NSString *small = [all stringByReplacingOccurrencesOfString:@"{\"padding\"" withString:@"{\"scale\":0.3,\"padding\""];
        start = NSDate.date;
        for (int i = 0; i < 30; i++) render(small);
        printf("draws a 5K picture in %.1f ms\n", -start.timeIntervalSinceNow / 30 * 1000);
        puts("ok");
    }
    return 0;
}
