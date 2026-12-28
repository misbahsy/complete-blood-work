// clang -fobjc-arc -Wall -Wextra -framework AppKit -framework CoreImage -framework ImageIO -framework UniformTypeIdentifiers -framework Vision
//     -I native native/kit_images_mac_tests.m -o build/kit_images_tests && build/kit_images_tests SCRATCH_DIR
#include "kit_images_mac.m"
#include <stdio.h>

// The app's own file helpers, without the app.
NSString *cbw_kit_temp(NSString *folder, NSString *ending) {
    return [folder stringByAppendingPathComponent:[NSString stringWithFormat:@".cbw-%@.%@", NSUUID.UUID.UUIDString, ending]];
}
NSString *cbw_kit_place(NSString *temp, NSString *folder, NSString *name, NSString *ending) {
    for (int n = 1; n < 100; n++) {
        NSString *leaf = n == 1 ? name : [NSString stringWithFormat:@"%@ %d", name, n];
        NSString *path = [folder stringByAppendingPathComponent:ending.length ? [leaf stringByAppendingPathExtension:ending] : leaf];
        if (renamex_np(temp.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_EXCL) == 0) return path;
    }
    return nil;
}
void cbw_kit_progress(double done) { (void)done; }

static int failures;
#define CHECK(cond, what) do { if (!(cond)) { failures++; printf("FAIL %s (line %d)\n", what, __LINE__); } } while (0)

// Red left half, blue right half.
static CGImageRef halves(size_t w, size_t h) {
    CGContextRef c = canvas(w, h);
    fill_color(c, (Rgba){1, 0, 0, 1});
    CGContextFillRect(c, CGRectMake(0, 0, w / 2, h));
    fill_color(c, (Rgba){0, 0, 1, 1});
    CGContextFillRect(c, CGRectMake(w / 2, 0, w - w / 2, h));
    return finished(c);
}

static void pixel(CGImageRef image, size_t x, size_t y, uint8_t out[4]) {
    Pixels p = pixels_of(image);
    memcpy(out, p.b + (y * p.w + x) * 4, 4);
    free(p.b);
}

static NSDictionary *job(NSString *name, NSDictionary *args) {
    NSString *why = nil;
    NSDictionary *out = cbw_kit_images(name, args, &why);
    return out ?: @{@"error": why ?: @"?"};
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        NSString *dir = [NSString stringWithUTF8String:argv[1]];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

        // Hiding a face changes what is inside its oval and nothing far from it.
        CGImageRef plain = halves(400, 300);
        for (int blocks = 0; blocks < 2; blocks++) {
            // A place across the middle edge, near the top (places count from the bottom).
            CGImageRef hidden = hidden_at(plain, @[[NSValue valueWithRect:NSMakeRect(0.36, 0.64, 0.25, 0.25)]], blocks);
            uint8_t inside[4], far[4], below[4];
            pixel(hidden, 195, 70, inside);
            pixel(hidden, 20, 280, far);
            pixel(hidden, 195, 270, below);
            CHECK(inside[0] < 250 && inside[2] > 5, "face is mixed");
            CHECK(far[0] == 255 && far[2] == 0, "far corner untouched");
            CHECK(below[0] == 255 && below[2] == 0, "the oval is at the top, not the bottom");
            CGImageRelease(hidden);
        }

        // A see-through picture keeps its holes when saved as PNG and gets white when saved as JPG.
        CGContextRef c = canvas(20, 20);
        fill_color(c, (Rgba){0, 1, 0, 1});
        CGContextFillRect(c, CGRectMake(0, 0, 10, 20));
        CGImageRef holed = finished(c);
        NSString *png = [dir stringByAppendingPathComponent:@"holed.png"];
        [encode(holed, @"public.png", 1, nil) writeToFile:png atomically:YES];
        NSDictionary *made = job(@"convert", @{@"files": png, @"format": @"JPG", @"quality": @"100"});
        NSString *why = nil;
        CbwImage *jpg = load([made[@"files"] firstObject], 0, &why);
        uint8_t at[4];
        pixel(jpg->image, 18, 10, at);
        CHECK(at[0] > 250 && at[1] > 250 && at[2] > 250, "hole became white");
        CGImageRelease(holed);

        // A file that is cut short is refused, not half read.
        NSData *whole = [NSData dataWithContentsOfFile:png];
        NSString *cut = [dir stringByAppendingPathComponent:@"cut.png"];
        [[whole subdataWithRange:NSMakeRange(0, whole.length - 20)] writeToFile:cut atomically:YES];
        CHECK([job(@"convert", @{@"files": cut, @"format": @"JPG"})[@"error"] containsString:@"damaged"], "cut short");

        // Originals stay, and a second run makes a second file.
        NSDictionary *first = job(@"transform", @{@"files": png, @"rotate": @"Right", @"flip": @"None", @"ratio": @"Keep", @"angle": @"0"});
        NSDictionary *second = job(@"transform", @{@"files": png, @"rotate": @"Right", @"flip": @"None", @"ratio": @"Keep", @"angle": @"0"});
        CHECK(![[first[@"files"] firstObject] isEqual:[second[@"files"] firstObject]], "never replaces");
        CHECK([[NSData dataWithContentsOfFile:png] isEqual:whole], "original unchanged");

        // Cleaning a JPEG leaves the picture data byte for byte and drops what follows it.
        NSData *bytes = encode(plain, @"public.jpeg", 0.9, @{(id)kCGImagePropertyTIFFDictionary: @{(id)kCGImagePropertyTIFFArtist: @"Somebody"}});
        NSMutableData *tail = [bytes mutableCopy];
        [tail appendBytes:"HIDDEN" length:6];
        NSData *clean = clean_jpeg(tail, 1);
        CHECK(clean && !memmem(clean.bytes, clean.length, "Somebody", 8) && !memmem(clean.bytes, clean.length, "HIDDEN", 6), "details gone");
        CHECK(clean_jpeg([NSData dataWithBytes:"\xff\xd8\xff\xe1\xff" length:5], 1) == nil, "broken JPEG refused");
        CHECK(clean_png([NSData dataWithBytes:"nonsense" length:8], 1) == nil, "not a PNG");
        CHECK(crc((const uint8_t *)"123456789", 9) == 0xCBF43926u, "CRC-32 check value");
        CGImageRelease(plain);

        Rgba k;
        CHECK(read_color(@"#f80", &k) && k.r == 1 && fabs(k.g - 136 / 255.0) < 1e-9 && k.b == 0, "short color");
        CHECK(!read_color(@"#12345g", &k) && !read_color(@"", &k) && !read_color(@"blurple", &k), "bad colors");
    }
    printf("%d failures\n", failures);
    return failures != 0;
}
