// Run: clang -fobjc-arc -Wall -Wextra -framework AppKit -framework IOKit -framework ImageIO -framework CoreImage -framework Vision -framework CoreVideo native/pictures_mac_tests.m -o build/pictures_tests && build/pictures_tests EMPTY_DIR
#include "shell_mac.m"
#include "pictures_mac.m"
#include <mach/mach.h>
#include <sys/stat.h>

#define CHECK(ok) do { if (!(ok)) { fprintf(stderr, "failed: %s (line %d)\n", #ok, __LINE__); exit(1); } } while (0)

static NSString *g_dir;
static NSFileManager *g_files;

static NSString *in_dir(NSString *name) { return [g_dir stringByAppendingPathComponent:name]; }

static NSString *folder(NSString *name) {
    NSString *path = in_dir(name);
    CHECK([g_files createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]);
    return path;
}

// Fixtures

// Four quadrants: red top left, green top right, blue bottom left, white bottom right, in `space`.
static CGImageRef quadrants(size_t w, size_t h, CFStringRef name, BOOL alpha) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(name);
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, 0, space, (CGBitmapInfo)(alpha ? kCGImageAlphaPremultipliedLast : kCGImageAlphaNoneSkipLast));
    CHECK(c);
    CGFloat colors[4][4] = {{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1}, {1, 1, 1, 1}};
    CGRect at[4] = {CGRectMake(0, h / 2, w / 2, h / 2), CGRectMake(w / 2, h / 2, w / 2, h / 2), CGRectMake(0, 0, w / 2, h / 2), CGRectMake(w / 2, 0, w / 2, h / 2)};
    for (int i = 0; i < 4; i++) {
        if (alpha && i == 3) continue; // Bottom right stays see-through
        CGColorRef color = CGColorCreate(space, colors[i]);
        CGContextSetFillColorWithColor(c, color);
        CGContextFillRect(c, at[i]);
        CGColorRelease(color);
    }
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    CGColorSpaceRelease(space);
    return image;
}

// Detail that does not compress away, so that quality and size matter.
static CGImageRef noise(size_t w, size_t h) CF_RETURNS_RETAINED {
    NSMutableData *data = [NSMutableData dataWithLength:w * h * 4];
    uint32_t *p = data.mutableBytes, seed = 7;
    for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++) {
        seed = seed * 1664525 + 1013904223;
        uint32_t grain = seed >> 27;
        p[y * w + x] = 0xff000000 | ((x * 200 / w + grain) & 255) | (((y * 200 / h + grain) & 255) << 8) | ((((x + y) / 7) % 200 + grain) << 16);
    }
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(data.mutableBytes, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    CGColorSpaceRelease(space);
    return image;
}

static NSString *write_image(NSString *path, CGImageRef image, NSString *type, NSDictionary *properties, CGImageMetadataRef xmp) {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef out = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)type, 1, NULL);
    CHECK(out);
    if (xmp) {
        // Metadata and properties are added in two passes, or one of them is ignored.
        NSMutableData *first = [NSMutableData data];
        CGImageDestinationRef plain = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)first, (__bridge CFStringRef)type, 1, NULL);
        CGImageDestinationAddImage(plain, image, (__bridge CFDictionaryRef)properties);
        CHECK(CGImageDestinationFinalize(plain));
        CFRelease(plain);
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)first, NULL);
        NSDictionary *options = @{(id)kCGImageDestinationMetadata: (__bridge id)xmp, (id)kCGImageDestinationMergeMetadata: @YES};
        CHECK(CGImageDestinationCopyImageSource(out, source, (__bridge CFDictionaryRef)options, NULL));
        CFRelease(source);
    } else {
        CGImageDestinationAddImage(out, image, (__bridge CFDictionaryRef)(properties ?: @{}));
        CHECK(CGImageDestinationFinalize(out));
    }
    CFRelease(out);
    CHECK([data writeToFile:path atomically:NO]);
    return path;
}

static NSString *write_plain(NSString *path, CGImageRef image, NSString *type) {
    write_image(path, image, type, nil, NULL);
    CGImageRelease(image);
    return path;
}

static NSDictionary *private_details(int orientation) {
    return @{
        (id)kCGImagePropertyOrientation: @(orientation),
        (id)kCGImagePropertyGPSDictionary: @{(id)kCGImagePropertyGPSLatitude: @52.5, (id)kCGImagePropertyGPSLatitudeRef: @"N",
                                             (id)kCGImagePropertyGPSLongitude: @13.4, (id)kCGImagePropertyGPSLongitudeRef: @"E"},
        (id)kCGImagePropertyExifDictionary: @{(id)kCGImagePropertyExifUserComment: @"SECRETCOMMENT", (id)kCGImagePropertyExifDateTimeOriginal: @"2020:01:02 03:04:05",
                                              (id)kCGImagePropertyExifLensModel: @"SECRETLENS", (id)kCGImagePropertyExifBodySerialNumber: @"SECRETSERIAL"},
        (id)kCGImagePropertyTIFFDictionary: @{(id)kCGImagePropertyTIFFMake: @"SECRETMAKE", (id)kCGImagePropertyTIFFModel: @"SECRETMODEL",
                                              (id)kCGImagePropertyTIFFArtist: @"SECRETARTIST", (id)kCGImagePropertyTIFFOrientation: @(orientation)},
        (id)kCGImagePropertyIPTCDictionary: @{(id)kCGImagePropertyIPTCCity: @"SECRETCITY", (id)kCGImagePropertyIPTCKeywords: @[@"SECRETWORD"]},
        (id)kCGImagePropertyMakerAppleDictionary: @{@"17": @"SECRETMAKERNOTE-0000-0000-0000"},
    };
}

static CGImageMetadataRef private_xmp(void) CF_RETURNS_RETAINED {
    CGMutableImageMetadataRef m = CGImageMetadataCreateMutable();
    CHECK(CGImageMetadataRegisterNamespaceForPrefix(m, CFSTR("http://example.com/cbw/"), CFSTR("cbw"), NULL));
    CHECK(CGImageMetadataSetValueWithPath(m, NULL, CFSTR("cbw:note"), CFSTR("SECRETXMP")));
    return m;
}

static NSDictionary *properties_of(NSString *path) {
    CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    CHECK(s);
    NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(s, 0, NULL));
    CFRelease(s);
    CHECK(p);
    return p;
}

static NSString *xmp_note(NSString *path) {
    CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    CGImageMetadataRef m = CGImageSourceCopyMetadataAtIndex(s, 0, NULL);
    NSString *value = nil;
    if (m) {
        value = CFBridgingRelease(CGImageMetadataCopyStringValueWithPath(m, NULL, CFSTR("cbw:note")));
        CFRelease(m);
    }
    CFRelease(s);
    return value;
}

static BOOL contains(NSString *path, const char *word) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    return memmem(data.bytes, data.length, word, strlen(word)) != NULL;
}

static CGImageRef load(NSString *path) CF_RETURNS_RETAINED {
    CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    CHECK(s);
    CGImageRef image = CGImageSourceCreateImageAtIndex(s, 0, NULL);
    CFRelease(s);
    CHECK(image);
    return image;
}

// The color at a place given as fractions from the top left, read back in `space`.
static void color_at(NSString *path, double fx, double fy, CFStringRef name, int out[4]) {
    CGImageRef image = load(path);
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(name);
    uint8_t px[4] = {0};
    CGContextRef c = CGBitmapContextCreate(px, 1, 1, 8, 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(c, CGRectMake(-floor(fx * w), -(h - 1 - floor(fy * h)), w, h), image);
    for (int i = 0; i < 4; i++) out[i] = px[i];
    CGContextRelease(c);
    CGColorSpaceRelease(space);
    CGImageRelease(image);
}

static BOOL near_color(NSString *path, double fx, double fy, CFStringRef space, int r, int g, int b, int tolerance) {
    int c[4];
    color_at(path, fx, fy, space, c);
    BOOL ok = abs(c[0] - r) <= tolerance && abs(c[1] - g) <= tolerance && abs(c[2] - b) <= tolerance;
    if (!ok) fprintf(stderr, "%s at %.2f %.2f is %d %d %d %d\n", path.lastPathComponent.UTF8String, fx, fy, c[0], c[1], c[2], c[3]);
    return ok;
}

// Talking to the shim

static NSDictionary *next_result(double seconds) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!cbw_pictures_result_len()) {
        if (end.timeIntervalSinceNow < 0) return nil;
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        while (cbw_shell_next_event()) {}
    }
    NSMutableData *data = [NSMutableData dataWithLength:cbw_pictures_result_len()];
    CHECK(cbw_pictures_take_result(data.mutableBytes, data.length) == data.length);
    NSDictionary *result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    // The app reads these as true or false, never as 1 or 0.
    for (NSString *key in @[@"small", @"ok", @"capped", @"avif"]) {
        for (NSDictionary *d in [@[result] arrayByAddingObjectsFromArray:result[@"items"] ?: @[]]) {
            CHECK(!d[key] || CFGetTypeID((__bridge CFTypeRef)d[key]) == CFBooleanGetTypeID());
        }
    }
    return result;
}

static NSDictionary *added(NSArray<NSString *> *paths) {
    NSData *joined = [[paths componentsJoinedByString:@"\0"] dataUsingEncoding:NSUTF8StringEncoding];
    cbw_pictures_add(joined.bytes, joined.length);
    NSDictionary *r = next_result(120);
    CHECK([r[@"kind"] isEqual:@"added"]);
    return r;
}

static NSData *job(NSString *path, NSDictionary *changes) {
    NSMutableDictionary *j = [@{@"id": @1, @"batch": @1, @"seq": @1, @"path": path, @"dir": @"", @"format": @"same", @"quality": @0.75, @"longest": @0,
                                @"strip": @YES, @"limit": @0, @"cutout": @NO, @"turns": @0, @"view": @600} mutableCopy];
    [j addEntriesFromDictionary:changes ?: @{}];
    return [NSJSONSerialization dataWithJSONObject:j options:0 error:nil];
}

static void start_make(NSString *path, NSDictionary *changes) {
    NSData *j = job(path, changes);
    cbw_pictures_make(j.bytes, j.length);
}

static NSDictionary *made_result(void) {
    for (;;) {
        NSDictionary *r = next_result(120);
        CHECK(r);
        if ([r[@"kind"] isEqual:@"made"]) return r;
        CHECK([r[@"kind"] isEqual:@"started"]);
    }
}

static NSDictionary *make_one(NSString *path, NSDictionary *changes) {
    start_make(path, changes);
    return made_result();
}

static NSString *saved(NSString *path, NSDictionary *changes) {
    NSDictionary *r = make_one(path, changes);
    if (![r[@"path"] length]) fprintf(stderr, "%s: %s small=%d\n", path.lastPathComponent.UTF8String, [r[@"problem"] UTF8String], [r[@"small"] intValue]);
    CHECK([r[@"path"] length]);
    return r[@"path"];
}

static NSDictionary *snapshot(NSString *dir) {
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    for (NSString *name in [g_files enumeratorAtPath:dir]) {
        NSData *data = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:name]];
        if (data) all[name] = data;
    }
    return all;
}

static BOOL no_temps(NSString *dir) {
    for (NSString *name in [g_files enumeratorAtPath:dir]) if ([name containsString:@".cbw-"]) return NO;
    return YES;
}

static void check_clean(NSString *path) {
    NSDictionary *p = properties_of(path);
    CHECK(!p[(id)kCGImagePropertyGPSDictionary] && !p[(id)kCGImagePropertyIPTCDictionary] && !p[(id)kCGImagePropertyMakerAppleDictionary]);
    NSDictionary *exif = p[(id)kCGImagePropertyExifDictionary], *tiff = p[(id)kCGImagePropertyTIFFDictionary];
    CHECK(!exif[(id)kCGImagePropertyExifUserComment] && !exif[(id)kCGImagePropertyExifDateTimeOriginal] && !exif[(id)kCGImagePropertyExifLensModel]
          && !exif[(id)kCGImagePropertyExifBodySerialNumber]);
    CHECK(!tiff[(id)kCGImagePropertyTIFFMake] && !tiff[(id)kCGImagePropertyTIFFModel] && !tiff[(id)kCGImagePropertyTIFFArtist]);
    CHECK(!xmp_note(path));
    for (NSString *word in @[@"SECRET"]) CHECK(!contains(path, word.UTF8String));
}

static double footprint_mb(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    CHECK(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS);
    return info.phys_footprint / 1048576.0;
}

static void write_many(NSString *dir, NSString *name, CGImageRef image, int count, int orientation) {
    for (int i = 0; i < count; i++) {
        NSString *path = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@%02d.jpg", name, i]];
        write_image(path, image, @"public.jpeg", @{(id)kCGImagePropertyOrientation: @(orientation)}, NULL);
    }
}

// Run in its own process, so that making the pictures does not count towards the memory used.
static void write_big(NSString *dir) {
    NSString *camera = [dir stringByAppendingPathComponent:@"camera"], *stress = [dir stringByAppendingPathComponent:@"stress"];
    for (NSString *d in @[camera, stress]) [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    // Orientation 6 is how a camera held upright stores its pictures.
    CGImageRef twelve = noise(4032, 3024), fortyEight = noise(8064, 6048), huge = quadrants(12000, 9000, kCGColorSpaceSRGB, NO);
    write_many(camera, @"twelve-turned", twelve, 12, 6);
    write_many(camera, @"twelve", twelve, 8, 1);
    write_many(camera, @"big-turned", fortyEight, 4, 6);
    write_many(stress, @"huge", huge, 2, 1);
    write_many(stress, @"huge-turned", huge, 2, 6);
    write_many(stress, @"photo", twelve, 8, 1);
    CGImageRelease(twelve);
    CGImageRelease(fortyEight);
    CGImageRelease(huge);
}

static void test_adding(void) {
    NSString *dir = folder(@"add"), *sub = folder(@"add/Sub"), *pkg = folder(@"add/Library.photoslibrary");
    write_plain([dir stringByAppendingPathComponent:@"b.png"], quadrants(40, 20, kCGColorSpaceSRGB, NO), @"public.png");
    write_plain([dir stringByAppendingPathComponent:@"a.jpg"], quadrants(40, 20, kCGColorSpaceSRGB, NO), @"public.jpeg");
    write_plain([sub stringByAppendingPathComponent:@"c é.heic"], quadrants(40, 20, kCGColorSpaceSRGB, NO), @"public.heic");
    write_plain([dir stringByAppendingPathComponent:@".hidden.jpg"], quadrants(40, 20, kCGColorSpaceSRGB, NO), @"public.jpeg");
    write_plain([pkg stringByAppendingPathComponent:@"inside.jpg"], quadrants(40, 20, kCGColorSpaceSRGB, NO), @"public.jpeg");
    [@"words" writeToFile:[dir stringByAppendingPathComponent:@"notes.txt"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
    [NSData.data writeToFile:[dir stringByAppendingPathComponent:@"empty.jpg"] atomically:NO];
    [[@"not a picture at all" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[dir stringByAppendingPathComponent:@"corrupt.png"] atomically:NO];
    NSString *locked = write_plain([dir stringByAppendingPathComponent:@"locked.jpg"], quadrants(40, 20, kCGColorSpaceSRGB, NO), @"public.jpeg");
    chmod(locked.fileSystemRepresentation, 0);

    NSDictionary *r = added(@[dir, [dir stringByAppendingPathComponent:@"a.jpg"], [dir stringByAppendingPathComponent:@"notes.txt"], in_dir(@"missing.jpg")]);
    NSArray *items = r[@"items"];
    NSArray *names = [items valueForKey:@"name"];
    CHECK([names isEqual:(@[@"a.jpg", @"b.png", @"corrupt.png", @"empty.jpg", @"locked.jpg", @"c é.heic"])]);
    CHECK([r[@"skipped"] intValue] == 2 && ![r[@"capped"] boolValue]);
    for (NSDictionary *item in items) {
        BOOL bad = [@[@"corrupt.png", @"empty.jpg", @"locked.jpg"] containsObject:item[@"name"]];
        CHECK(([item[@"problem"] length] > 0) == bad);
        if (!bad) CHECK([item[@"w"] intValue] == 40 && [item[@"h"] intValue] == 20 && [item[@"bytes"] intValue] > 0);
    }
    for (NSString *name in @[@"corrupt.png", @"empty.jpg", @"locked.jpg"]) {
        NSDictionary *made = make_one([dir stringByAppendingPathComponent:name], nil);
        CHECK([made[@"problem"] length] && ![made[@"path"] length]);
    }
    chmod(locked.fileSystemRepresentation, 0644);

    // A file cut off part way, as by an unfinished download.
    for (NSString *type in @[@"public.jpeg", @"public.png", @"public.heic", @"public.avif", @"public.tiff", @"com.compuserve.gif", @"com.microsoft.bmp"]) {
        NSString *ext = @{@"public.jpeg": @"jpg", @"public.png": @"png", @"public.heic": @"heic", @"public.avif": @"avif", @"public.tiff": @"tiff",
                          @"com.compuserve.gif": @"gif", @"com.microsoft.bmp": @"bmp"}[type];
        NSString *cut = write_plain(in_dir([@"cut." stringByAppendingString:ext]), noise(800, 600), type);
        NSData *all = [NSData dataWithContentsOfFile:cut];
        for (NSNumber *part in @[@0.5, @0.97]) {
            [[all subdataWithRange:NSMakeRange(0, (NSUInteger)(all.length * part.doubleValue))] writeToFile:cut atomically:NO];
            NSDictionary *made = make_one(cut, @{@"format": @"jpeg"});
            if (![made[@"problem"] length]) fprintf(stderr, "cut off %s at %.2f was accepted\n", ext.UTF8String, part.doubleValue);
            CHECK([made[@"problem"] length] && ![made[@"path"] length]);
        }
    }

    NSString *many = folder(@"many");
    NSData *small = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"a.jpg"]];
    for (int i = 0; i < CBW_MOST_PICTURES + 5; i++) [small writeToFile:[many stringByAppendingPathComponent:[NSString stringWithFormat:@"%04d.jpg", i]] atomically:NO];
    NSDate *start = NSDate.date;
    r = added(@[many]);
    CHECK([r[@"items"] count] == CBW_MOST_PICTURES && [r[@"capped"] boolValue]);
    printf("lists %d pictures in %.2f s\n", CBW_MOST_PICTURES, -start.timeIntervalSinceNow);
    CHECK([g_files removeItemAtPath:many error:nil]);
}

static void test_privacy_and_orientation(void) {
    NSString *dir = folder(@"meta");
    CGImageRef image = quadrants(400, 200, kCGColorSpaceDisplayP3, NO);
    CGImageMetadataRef xmp = private_xmp();
    for (NSString *type in @[@"public.jpeg", @"public.heic"]) {
        NSString *path = [dir stringByAppendingPathComponent:[type isEqualToString:@"public.jpeg"] ? @"Beach.jpg" : @"Hill.heic"];
        write_image(path, image, type, private_details(6), xmp);
        // The fixture really holds everything that has to disappear.
        NSDictionary *p = properties_of(path);
        CHECK(p[(id)kCGImagePropertyGPSDictionary] && p[(id)kCGImagePropertyIPTCDictionary] && [p[(id)kCGImagePropertyOrientation] intValue] == 6);
        CHECK(p[(id)kCGImagePropertyExifDictionary][(id)kCGImagePropertyExifUserComment] && p[(id)kCGImagePropertyTIFFDictionary][(id)kCGImagePropertyTIFFMake]);
        CHECK([xmp_note(path) isEqual:@"SECRETXMP"] && contains(path, "SECRET"));
        CHECK([p[(id)kCGImagePropertyProfileName] containsString:@"P3"]);
        printf("%s fixture has maker notes: %s\n", type.UTF8String, p[(id)kCGImagePropertyMakerAppleDictionary] ? "yes" : "no");
        NSDictionary *info = added(@[path])[@"items"][0];
        CHECK([info[@"w"] intValue] == 200 && [info[@"h"] intValue] == 400);

        for (NSString *format in @[@"same", @"jpeg", @"png", @"heic", @"avif"]) {
            NSString *out = saved(path, @{@"format": format, @"quality": @0.92});
            check_clean(out);
            NSDictionary *q = properties_of(out);
            CHECK([q[(id)kCGImagePropertyPixelWidth] intValue] == 200 && [q[(id)kCGImagePropertyPixelHeight] intValue] == 400);
            CHECK(!q[(id)kCGImagePropertyOrientation] || [q[(id)kCGImagePropertyOrientation] intValue] == 1);
            CHECK([q[(id)kCGImagePropertyProfileName] containsString:@"P3"]);
            // Turned clockwise: blue top left, red top right, white bottom left, green bottom right.
            // Pure P3 colors stay pure; going through sRGB would give about 234 51 35.
            CHECK(near_color(out, 0.25, 0.25, kCGColorSpaceDisplayP3, 0, 0, 255, 8) && near_color(out, 0.75, 0.25, kCGColorSpaceDisplayP3, 255, 0, 0, 8));
            CHECK(near_color(out, 0.25, 0.75, kCGColorSpaceDisplayP3, 255, 255, 255, 8) && near_color(out, 0.75, 0.75, kCGColorSpaceDisplayP3, 0, 255, 0, 8));
        }
        // With the switch off, the details stay, and the rotation is not applied twice.
        NSString *kept = saved(path, @{@"strip": @NO, @"quality": @0.92});
        NSDictionary *q = properties_of(kept);
        CHECK(q[(id)kCGImagePropertyGPSDictionary] && [q[(id)kCGImagePropertyExifDictionary][(id)kCGImagePropertyExifUserComment] isEqual:@"SECRETCOMMENT"]);
        CHECK([q[(id)kCGImagePropertyOrientation] intValue] == 1 && [q[(id)kCGImagePropertyPixelWidth] intValue] == 200);
        CHECK(near_color(kept, 0.25, 0.25, kCGColorSpaceDisplayP3, 0, 0, 255, 8));
        // Rotate left, on top of the rotation from the camera: back to the stored picture.
        NSString *left = saved(path, @{@"turns": @3, @"quality": @0.92});
        CHECK([properties_of(left)[(id)kCGImagePropertyPixelWidth] intValue] == 400 && near_color(left, 0.25, 0.25, kCGColorSpaceDisplayP3, 255, 0, 0, 8));
    }
    // Upright pictures at full size are read another way; the details must not ride along.
    for (NSString *type in @[@"public.jpeg", @"public.heic", @"public.png", @"public.tiff"]) {
        NSString *path = write_image([dir stringByAppendingPathComponent:[@"upright-" stringByAppendingString:type]], image, type, private_details(1), xmp);
        CHECK(contains(path, "SECRET"));
        for (NSString *format in @[@"same", @"jpeg", @"png", @"heic", @"avif"]) {
            NSString *out = saved(path, @{@"format": format, @"quality": @0.92});
            check_clean(out);
            CHECK(near_color(out, 0.25, 0.25, kCGColorSpaceDisplayP3, 255, 0, 0, 8) && [properties_of(out)[(id)kCGImagePropertyProfileName] containsString:@"P3"]);
        }
    }
    CFRelease(xmp);
    CGImageRelease(image);
    CHECK(no_temps(dir));
}

static void test_alpha_and_frames(void) {
    NSString *dir = folder(@"alpha");
    NSString *png = write_plain([dir stringByAppendingPathComponent:@"logo.png"], quadrants(200, 200, kCGColorSpaceDisplayP3, YES), @"public.png");
    int c[4];
    color_at(png, 0.75, 0.75, kCGColorSpaceSRGB, c);
    CHECK(c[3] == 0);
    NSString *jpg = saved(png, @{@"format": @"jpeg", @"quality": @0.92});
    CHECK(near_color(jpg, 0.75, 0.75, kCGColorSpaceDisplayP3, 255, 255, 255, 4) && near_color(jpg, 0.25, 0.25, kCGColorSpaceDisplayP3, 255, 0, 0, 8));
    for (NSString *format in @[@"png", @"heic", @"avif"]) {
        NSString *out = saved(png, @{@"format": format, @"quality": @0.92, @"longest": @100});
        color_at(out, 0.75, 0.75, kCGColorSpaceSRGB, c);
        CHECK(c[3] == 0 && [properties_of(out)[(id)kCGImagePropertyPixelWidth] intValue] == 100);
        CHECK(near_color(out, 0.25, 0.25, kCGColorSpaceDisplayP3, 255, 0, 0, 8));
    }

    NSString *gif = [dir stringByAppendingPathComponent:@"spin.gif"];
    CGImageDestinationRef out = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:gif], CFSTR("com.compuserve.gif"), 2, NULL);
    CGImageRef a = quadrants(40, 40, kCGColorSpaceSRGB, NO), b = noise(40, 40);
    CGImageDestinationAddImage(out, a, NULL);
    CGImageDestinationAddImage(out, b, NULL);
    CHECK(CGImageDestinationFinalize(out));
    CFRelease(out);
    CGImageRelease(a);
    CGImageRelease(b);
    CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:gif], NULL);
    CHECK(CGImageSourceGetCount(s) == 2);
    CFRelease(s);
    NSDictionary *item = added(@[gif])[@"items"][0];
    CHECK([item[@"problem"] containsString:@"animation"] && [item[@"w"] intValue] == 40);
    for (NSString *format in @[@"same", @"jpeg"]) {
        NSDictionary *r = make_one(gif, @{@"format": format});
        CHECK([r[@"problem"] containsString:@"animation"] && ![r[@"path"] length]);
    }
    // Still pictures of other kinds keep their type, or say what they became.
    for (NSString *type in @[@"com.compuserve.gif", @"public.tiff", @"com.microsoft.bmp", @"public.avif"]) {
        NSString *ext = @{@"com.compuserve.gif": @"gif", @"public.tiff": @"tiff", @"com.microsoft.bmp": @"bmp", @"public.avif": @"avif"}[type];
        NSString *still = write_plain([dir stringByAppendingPathComponent:[@"still." stringByAppendingString:ext]], quadrants(200, 100, kCGColorSpaceSRGB, NO), type);
        NSString *small = saved(still, @{@"longest": @100});
        CHECK([small.pathExtension isEqual:ext] && [properties_of(small)[(id)kCGImagePropertyPixelWidth] intValue] == 100);
        CHECK(near_color(small, 0.25, 0.25, kCGColorSpaceSRGB, 255, 0, 0, 10));
    }
}

static void test_names_and_sizes(void) {
    NSString *dir = folder(@"names");
    NSString *jpg = write_plain([dir stringByAppendingPathComponent:@"Beach.jpg"], noise(2000, 1500), @"public.jpeg");
    NSString *png = write_plain([dir stringByAppendingPathComponent:@"Beach.png"], noise(2000, 1500), @"public.png");
    NSData *sentinel = [@"mine, do not touch" dataUsingEncoding:NSUTF8StringEncoding];
    NSString *taken = [dir stringByAppendingPathComponent:@"Beach-small.jpg"];
    [sentinel writeToFile:taken atomically:NO];
    NSDictionary *originals = snapshot(dir);
    // Two at once that want the same name.
    start_make(jpg, @{@"format": @"jpeg", @"quality": @0.5});
    start_make(png, @{@"format": @"jpeg", @"quality": @0.5});
    NSMutableSet *names = [NSMutableSet set];
    [names addObject:[made_result()[@"path"] lastPathComponent]];
    [names addObject:[made_result()[@"path"] lastPathComponent]];
    CHECK([names isEqual:([NSSet setWithObjects:@"Beach-small 2.jpg", @"Beach-small 3.jpg", nil])]);
    for (int i = 0; i < 6; i++) start_make(jpg, @{@"quality": @0.5});
    for (int i = 0; i < 6; i++) [names addObject:[made_result()[@"path"] lastPathComponent]];
    CHECK(names.count == 8);
    for (NSString *name in originals) CHECK([[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:name]] isEqual:originals[name]]);

    // Already small: nothing is written.
    NSString *tiny = write_plain([dir stringByAppendingPathComponent:@"tiny.jpg"], noise(600, 400), @"public.jpeg");
    NSString *low = saved(tiny, @{@"quality": @0.5});
    NSUInteger before = [g_files contentsOfDirectoryAtPath:dir error:nil].count;
    NSDictionary *r = make_one(low, @{@"quality": @0.75});
    CHECK([r[@"small"] boolValue] && ![r[@"path"] length] && ![r[@"problem"] length]);
    r = make_one(low, @{@"quality": @0.75, @"longest": @4000}); // Never enlarges, so this is the same size
    CHECK([r[@"small"] boolValue]);
    CHECK([g_files contentsOfDirectoryAtPath:dir error:nil].count == before && no_temps(dir));
    // Private details that were to go must not quietly stay because the file is small already.
    for (NSDictionary *details in @[private_details(1), @{(id)kCGImagePropertyTIFFDictionary: @{(id)kCGImagePropertyTIFFModel: @"SECRETMODEL"}}]) {
        NSMutableDictionary *poor = [details mutableCopy];
        poor[(id)kCGImageDestinationLossyCompressionQuality] = @0.3;
        CGImageRef picture = noise(600, 400);
        NSString *told = write_image([dir stringByAppendingPathComponent:@"told.jpg"], picture, @"public.jpeg", poor, NULL);
        CGImageRelease(picture);
        r = make_one(told, @{@"quality": @0.75, @"strip": @YES});
        CHECK(![r[@"small"] boolValue] && [r[@"path"] length]);
        NSData *clean = [NSData dataWithContentsOfFile:r[@"path"]];
        CHECK([clean rangeOfData:[@"SECRET" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, clean.length)].location == NSNotFound);
        CHECK([make_one(told, @{@"quality": @0.75, @"strip": @NO})[@"small"] boolValue]);
        CHECK([g_files removeItemAtPath:told error:nil]);
    }
    // Best is not asking for smaller, so it writes; so does a change of type or size.
    CHECK([saved(low, @{@"quality": @0.92}) hasSuffix:@"-copy.jpg"]);
    CHECK([saved(low, @{@"format": @"png"}) hasSuffix:@"-copy.png"]);
    r = make_one(jpg, @{@"longest": @800});
    CHECK([r[@"w"] intValue] == 800 && [r[@"h"] intValue] == 600 && [r[@"made"] intValue] < [r[@"bytes"] intValue] && [r[@"path"] containsString:@"-small"]);

    // Quality counts at full size too, also when the type stays the same.
    NSString *fine = write_image(in_dir(@"fine.jpg"), noise(1200, 900), @"public.jpeg", @{(id)kCGImageDestinationLossyCompressionQuality: @1.0}, NULL);
    CHECK(file_size(saved(fine, @{@"quality": @0.5})) * 2 < file_size(fine));
    // Smaller quality, smaller file.
    uint64_t sizes[3];
    double qualities[3] = {0.5, 0.75, 0.92};
    for (int i = 0; i < 3; i++) sizes[i] = file_size(saved(jpg, @{@"quality": @(qualities[i]), @"longest": @1000}));
    CHECK(sizes[0] < sizes[1] && sizes[1] < sizes[2]);

    // Under a size.
    for (NSString *format in @[@"jpeg", @"heic", @"png", @"avif"]) {
        for (NSNumber *limit in @[@400000, @60000]) {
            r = make_one(png, @{@"format": format, @"quality": @0.92, @"limit": limit});
            if (![r[@"path"] length]) fprintf(stderr, "limit %s %d: %s\n", format.UTF8String, limit.intValue, [r[@"problem"] UTF8String]);
            CHECK([r[@"path"] length] && file_size(r[@"path"]) <= limit.unsignedLongLongValue);
            CHECK(abs([r[@"w"] intValue] * 3 - [r[@"h"] intValue] * 4) <= 8);
        }
    }
    r = make_one(png, @{@"format": @"png", @"limit": @100});
    CHECK([r[@"problem"] containsString:@"that small"] && ![r[@"path"] length]);

    // A chosen folder, and folders that cannot take a file.
    NSString *chosen = folder(@"chosen"), *readonly = folder(@"readonly");
    CHECK([saved(jpg, @{@"dir": chosen}) isEqual:[chosen stringByAppendingPathComponent:@"Beach-small.jpg"]]);
    chmod(readonly.fileSystemRepresentation, 0500);
    r = make_one(jpg, @{@"dir": readonly});
    CHECK([r[@"problem"] containsString:@"Can’t save there"] && ![r[@"path"] length]);
    chmod(readonly.fileSystemRepresentation, 0700);
    CHECK([g_files contentsOfDirectoryAtPath:readonly error:nil].count == 0);
    r = make_one(jpg, @{@"dir": in_dir(@"gone")});
    CHECK([r[@"problem"] containsString:@"is gone"]);
    NSString *longName = [@"" stringByPaddingToLength:250 withString:@"n" startingAtIndex:0];
    NSString *lng = [dir stringByAppendingPathComponent:[longName stringByAppendingString:@".jpg"]];
    CHECK([g_files copyItemAtPath:jpg toPath:lng error:nil]);
    CHECK([g_files fileExistsAtPath:saved(lng, nil)]);
    CHECK(no_temps(g_dir));
}

static void test_cutout(void) {
    NSString *dir = folder(@"cutout");
    NSString *plain = write_plain([dir stringByAppendingPathComponent:@"flat.jpg"], quadrants(600, 400, kCGColorSpaceSRGB, NO), @"public.jpeg");
    NSDictionary *r = make_one(plain, @{@"cutout": @YES});
    printf("flat picture: %s\n", [r[@"problem"] UTF8String]);
    // A red disc on a plain background.
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
    CGContextRef c = CGBitmapContextCreate(NULL, 800, 800, 8, 0, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGFloat back[4] = {0.82, 0.84, 0.86, 1}, red[4] = {0.9, 0.1, 0.05, 1};
    CGColorRef k = CGColorCreate(space, back), f = CGColorCreate(space, red);
    CGContextSetFillColorWithColor(c, k);
    CGContextFillRect(c, CGRectMake(0, 0, 800, 800));
    CGContextSetShadowWithColor(c, CGSizeMake(0, -20), 30, NULL);
    CGContextSetFillColorWithColor(c, f);
    CGContextFillEllipseInRect(c, CGRectMake(200, 200, 400, 400));
    CGImageRef disc = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    CGColorRelease(k);
    CGColorRelease(f);
    CGColorSpaceRelease(space);
    NSString *path = write_plain([dir stringByAppendingPathComponent:@"ball.jpg"], disc, @"public.jpeg");
    r = make_one(path, @{@"cutout": @YES});
    if ([r[@"path"] length]) {
        NSString *out = r[@"path"];
        CHECK([out hasSuffix:@"ball-cutout.png"]);
        int corner[4], middle[4];
        color_at(out, 0.03, 0.03, kCGColorSpaceSRGB, corner);
        color_at(out, 0.5, 0.5, kCGColorSpaceSRGB, middle);
        CHECK(corner[3] == 0 && middle[3] == 255);
        CHECK(near_color(out, 0.5, 0.5, kCGColorSpaceDisplayP3, 230, 26, 13, 10));
        CHECK([properties_of(out)[(id)kCGImagePropertyProfileName] containsString:@"P3"]);
        printf("background removed from a drawn ball\n");
    } else {
        printf("NOT TESTED: cutout of a subject (%s)\n", [r[@"problem"] UTF8String]);
    }
}

static void test_preview_and_thumbs(void) {
    NSString *path = write_plain(in_dir(@"view.png"), quadrants(1200, 800, kCGColorSpaceSRGB, YES), @"public.png");
    NSData *j = job(path, @{@"seq": @41, @"format": @"jpeg", @"view": @300, @"longest": @600});
    NSData *newer = job(path, @{@"seq": @42, @"format": @"jpeg", @"view": @300, @"longest": @600, @"turns": @1});
    cbw_pictures_preview(j.bytes, j.length);
    cbw_pictures_preview(newer.bytes, newer.length);
    NSDictionary *r = next_result(60);
    CHECK([r[@"kind"] isEqual:@"preview"] && [r[@"seq"] intValue] == 42); // The older one says nothing
    CHECK(!next_result(1.0));
    CHECK([r[@"w"] intValue] == 400 && [r[@"h"] intValue] == 600 && [r[@"made"] intValue] > 0);
    CHECK(cbw_pictures_pixels_size(1) == ((uint64_t)200 << 32 | 300) && cbw_pictures_pixels_size(2) == cbw_pictures_pixels_size(1));
    NSMutableData *px = [NSMutableData dataWithLength:200 * 300 * 4];
    CHECK(cbw_pictures_take_pixels(1, px.mutableBytes, 4) == 0 && cbw_pictures_take_pixels(1, px.mutableBytes, px.length) == px.length);
    CHECK(cbw_pictures_pixels_size(1) == 0 && cbw_pictures_take_pixels(2, px.mutableBytes, px.length) == px.length);
    // The estimate is the size of the file that gets made.
    NSDictionary *made = make_one(path, @{@"format": @"jpeg", @"longest": @600, @"turns": @1});
    CHECK([made[@"made"] isEqual:r[@"made"]]);

    j = job(path, @{@"id": @7});
    cbw_pictures_thumb(j.bytes, j.length);
    r = next_result(60);
    CHECK([r[@"kind"] isEqual:@"thumb"] && [r[@"ok"] boolValue] && cbw_pictures_pixels_size(28) == ((uint64_t)96 << 32 | 64));
    CHECK(cbw_pictures_take_pixels(28, px.mutableBytes, px.length) == 96 * 64 * 4);
}

// Makes a copy of every picture in `dir` and returns how far memory rose while doing it.
static double memory_for(NSString *dir, NSDictionary *changes, NSString *what) {
    NSArray *names = [g_files contentsOfDirectoryAtPath:dir error:nil];
    __block double peak = 0;
    double start_mb = footprint_mb();
    atomic_bool *running = calloc(1, sizeof(atomic_bool));
    atomic_store(running, true);
    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        while (atomic_load(running)) { peak = MAX(peak, footprint_mb()); usleep(3000); }
        dispatch_semaphore_signal(stopped);
    });
    NSMutableDictionary *job_changes = [changes mutableCopy];
    job_changes[@"dir"] = folder([@"out-" stringByAppendingString:what]);
    NSDate *start = NSDate.date;
    for (NSString *name in names) start_make([dir stringByAppendingPathComponent:name], job_changes);
    for (NSUInteger i = 0; i < names.count; i++) CHECK([made_result()[@"path"] length]);
    double seconds = -start.timeIntervalSinceNow;
    atomic_store(running, false);
    dispatch_semaphore_wait(stopped, DISPATCH_TIME_FOREVER);
    free(running);
    printf("%s: %lu pictures in %.1f s, memory rose by %.0f MB (from %.0f to %.0f)\n", what.UTF8String, names.count, seconds, peak - start_mb, start_mb, peak);
    return peak - start_mb;
}

static void test_batch_and_cancel(void) {
    NSString *dir = folder(@"big");
    NSTask *generator = [NSTask new];
    generator.executableURL = [NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments[0]];
    generator.arguments = @[dir, @"big"];
    CHECK([generator launchAndReturnError:nil]);
    [generator waitUntilExit];
    CHECK(generator.terminationStatus == 0);
    NSDictionary *originals = snapshot(dir);
    CHECK(originals.count == 36);
    NSString *camera = [dir stringByAppendingPathComponent:@"camera"], *stress = [dir stringByAppendingPathComponent:@"stress"];
    NSDate *listing = NSDate.date;
    CHECK([added(@[dir])[@"items"] count] == 36);
    printf("lists 36 big pictures in %.2f s\n", -listing.timeIntervalSinceNow);

    CHECK(memory_for(camera, @{@"format": @"heic"}, @"12 and 48 MP camera pictures") < 1200);
    CHECK(memory_for(camera, @{@"longest": @1920}, @"the same at 1920") < 800);
    CHECK(memory_for(stress, @{@"format": @"heic"}, @"108 MP pictures") < 2200);

    NSString *cancelled = folder(@"cancelled");
    NSArray *names = [g_files contentsOfDirectoryAtPath:camera error:nil];
    for (NSString *name in names) start_make([camera stringByAppendingPathComponent:name], @{@"dir": cancelled, @"batch": @2});
    NSDictionary *r = next_result(60); // Cancel once some copies exist and others are being made
    while (r && ![r[@"path"] length]) r = next_result(60);
    CHECK(r);
    cbw_pictures_cancel();
    // A copy that was being written has a hidden temporary file for a moment longer.
    NSArray *right_after = [[g_files contentsOfDirectoryAtPath:cancelled error:nil]
        filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"NOT SELF BEGINSWITH '.'"]];
    NSMutableSet *reported = [NSMutableSet set];
    while (r) {
        if ([r[@"path"] length]) [reported addObject:[r[@"path"] lastPathComponent]];
        r = next_result(0.1);
    }
    [make_queue() waitUntilAllOperationsAreFinished];
    for (r = next_result(1); r; r = next_result(0.2)) if ([r[@"path"] length]) [reported addObject:[r[@"path"] lastPathComponent]];
    NSArray *left = [g_files contentsOfDirectoryAtPath:cancelled error:nil];
    printf("cancel: %lu of %lu copies existed at cancel, %lu after the work drained\n", right_after.count, names.count, left.count);
    CHECK(left.count == right_after.count && left.count < names.count && [reported isEqual:[NSSet setWithArray:left]]);
    CHECK(no_temps(g_dir));
    for (NSString *name in originals) CHECK([[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:name]] isEqual:originals[name]]);
    // Work started after a cancel runs as usual.
    CHECK([make_one([camera stringByAppendingPathComponent:@"twelve00.jpg"], @{@"dir": cancelled})[@"path"] length]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        g_files = NSFileManager.defaultManager;
        CHECK(argc > 1);
        g_dir = canonical(@(argv[1]));
        if (argc > 2) { write_big(g_dir); return 0; }
        [NSApplication sharedApplication];
        CHECK(cbw_shell_start() >= 0);
        CHECK(can_write(@"public.avif") && can_write(@"public.heic"));
        test_adding();
        test_privacy_and_orientation();
        test_alpha_and_frames();
        test_names_and_sizes();
        test_cutout();
        test_preview_and_thumbs();
        test_batch_and_cancel();
        puts("ok");
    }
    return 0;
}
