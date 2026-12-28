#include "pictures_mac.h"
#include "shell_mac.h"

#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <Vision/Vision.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <unistd.h>

#define CBW_MOST_PICTURES 2000
// Megapixels that may be decoded at once by copies being made; a bigger picture runs alone.
#define CBW_PIXEL_ROOM 100

static NSMutableArray<NSData *> *g_results; // Oldest first; used on the main thread only
static NSMutableDictionary<NSNumber *, NSArray *> *g_pixels; // key -> @[data, w, h]; main thread only

static atomic_ullong g_generation; // Bumped by cancel
static atomic_ullong g_preview_seq;

static void keep_pixels(uint64_t key, NSArray *pixels) {
    if (!g_pixels) g_pixels = [NSMutableDictionary dictionary];
    g_pixels[@(key)] = pixels;
}

// Work runs off the main thread, so results hop back before the app reads them.
static void finish(NSDictionary *result, NSDictionary<NSNumber *, NSArray *> *pixels) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSNumber *key in pixels) keep_pixels(key.unsignedLongLongValue, pixels[key]);
        if (!g_results) g_results = [NSMutableArray array];
        [g_results addObject:json];
        cbw_shell_send_event(CBW_EV_IMAGES);
    });
}

uint64_t cbw_pictures_result_len(void) { return g_results.firstObject.length; }

uint64_t cbw_pictures_take_result(uint8_t *out, uint64_t cap) {
    NSData *first = g_results.firstObject;
    if (!first || first.length > cap) return 0;
    [first getBytes:out length:first.length];
    [g_results removeObjectAtIndex:0];
    return first.length;
}

uint64_t cbw_pictures_pixels_size(uint64_t key) {
    NSArray *p = g_pixels[@(key)];
    return p ? [p[1] unsignedLongLongValue] << 32 | [p[2] unsignedLongLongValue] : 0;
}

uint64_t cbw_pictures_take_pixels(uint64_t key, uint8_t *out, uint64_t cap) {
    NSData *data = g_pixels[@(key)].firstObject;
    if (!data || data.length > cap) return 0;
    [data getBytes:out length:data.length];
    [g_pixels removeObjectForKey:@(key)];
    return data.length;
}

static NSString *text_of(const uint8_t *bytes, uint64_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

static NSDictionary *job_of(const uint8_t *bytes, uint64_t len) {
    id job = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:len] options:0 error:nil];
    return [job isKindOfClass:NSDictionary.class] ? job : @{};
}

// Reading pictures

static BOOL picture_extension(NSString *ext) {
    static NSSet *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ known = [NSSet setWithArray:@[@"png", @"jpg", @"jpeg", @"heic", @"heif", @"tiff", @"tif", @"gif", @"bmp", @"webp", @"avif"]]; });
    return [known containsObject:ext.lowercaseString];
}

// One spelling for each file, so that the same picture is not listed twice.
static NSString *canonical(NSString *path) {
    char real[PATH_MAX];
    if (realpath(path.fileSystemRepresentation, real)) path = [NSFileManager.defaultManager stringWithFileSystemRepresentation:real length:strlen(real)];
    return path.precomposedStringWithCanonicalMapping;
}

static uint64_t file_size(NSString *path) {
    return [[NSFileManager.defaultManager attributesOfItemAtPath:path error:nil] fileSize];
}

// What a picture is, without decoding it. `problem` says why it cannot be used.
@interface CbwPicture : NSObject {
@public
    CGImageSourceRef source;
    size_t index, width, height; // As it is shown, with its rotation applied
    NSDictionary *properties;
    NSString *type, *problem;
}
@end

@implementation CbwPicture
- (void)dealloc { if (source) CFRelease(source); }
@end

static NSString *const kDamaged = @"Damaged, or not fully downloaded.";

// A JPEG is whole when its picture data has an end marker. Markers inside the headers, such as an
// embedded thumbnail's, do not count.
static BOOL jpeg_cut_short(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    const uint8_t *b = data.bytes;
    size_t n = data.length, at = 2;
    while (at + 4 <= n && b[at] == 0xff) {
        uint8_t marker = b[at + 1];
        if (marker == 0xff) { at++; continue; }
        if (marker == 0x01 || (marker >= 0xd0 && marker <= 0xd8)) { at += 2; continue; }
        size_t length = (size_t)b[at + 2] << 8 | b[at + 3];
        if (marker == 0xda) {
            size_t scan = at + 2 + length;
            if (scan >= n) return YES;
            // The end is almost always near the end, so the whole file is rarely read.
            size_t tail = MAX(scan, n > 65536 ? n - 65536 : 0);
            return !memmem(b + tail, n - tail, "\xff\xd9", 2) && !memmem(b + scan, n - scan, "\xff\xd9", 2);
        }
        at += 2 + length;
    }
    return NO; // Anything unusual is for ImageIO to judge
}

// ImageIO reads half a picture without complaint, so the file's own lengths are checked.
static BOOL cut_short(NSString *path, NSString *type) {
    if ([type isEqualToString:@"public.jpeg"]) return jpeg_cut_short(path);
    if ([type isEqualToString:@"com.microsoft.bmp"]) {
        NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
        return data.length >= 6 && OSReadLittleInt32(data.bytes, 2) > data.length;
    }
    BOOL png = [type isEqualToString:@"public.png"];
    BOOL boxes = [@[@"public.heic", @"public.heif", @"public.avif"] containsObject:type];
    if (!png && !boxes) return NO;
    FILE *f = fopen(path.fileSystemRepresentation, "rb");
    if (!f) return NO;
    fseeko(f, 0, SEEK_END);
    uint64_t size = (uint64_t)ftello(f), at = png ? 8 : 0;
    BOOL cut = png;
    uint8_t head[16];
    while (at + 8 <= size) {
        fseeko(f, (off_t)at, SEEK_SET);
        size_t got = fread(head, 1, sizeof head, f);
        if (got < 8) { cut = YES; break; }
        uint64_t length = (uint64_t)head[0] << 24 | head[1] << 16 | head[2] << 8 | head[3];
        if (png) {
            if (length + 12 > size - at) break;
            if (!memcmp(head + 4, "IEND", 4)) { cut = NO; break; }
            at += length + 12;
        } else {
            if (length == 0) break; // Runs to the end of the file
            if (length == 1 && got == 16) length = (uint64_t)OSReadBigInt64(head, 8);
            if (length < 8 || length > size - at) { cut = YES; break; }
            at += length;
        }
    }
    fclose(f);
    return cut;
}

static CbwPicture *open_picture(NSString *path) {
    CbwPicture *p = [CbwPicture new];
    if (access(path.fileSystemRepresentation, R_OK) != 0) {
        p->problem = errno == ENOENT ? @"This picture is no longer there." : @"This app isn’t allowed to open it.";
        return p;
    }
    p->source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCache: @NO});
    size_t count = p->source ? CGImageSourceGetCount(p->source) : 0;
    if (count > 0) {
        p->type = (__bridge NSString *)CGImageSourceGetType(p->source);
        p->index = CGImageSourceGetPrimaryImageIndex(p->source);
        p->properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(p->source, p->index, NULL));
    }
    size_t w = [p->properties[(id)kCGImagePropertyPixelWidth] unsignedLongValue], h = [p->properties[(id)kCGImagePropertyPixelHeight] unsignedLongValue];
    int orientation = [p->properties[(id)kCGImagePropertyOrientation] intValue];
    p->width = orientation >= 5 ? h : w;
    p->height = orientation >= 5 ? w : h;
    if (!w || !h) p->problem = kDamaged;
    else if (CGImageSourceGetStatusAtIndex(p->source, p->index) != kCGImageStatusComplete || cut_short(path, p->type)) p->problem = kDamaged;
    else if (count > 1) p->problem = [p->type isEqualToString:@"public.tiff"] ? @"Has several pages, so it was left alone." : @"An animation, so it was left alone.";
    return p;
}

// Upright pixels whose longest side is at most `longest`, in the picture's own colors.
static CGImageRef decode(CbwPicture *p, size_t longest) CF_RETURNS_RETAINED {
    size_t side = MAX(p->width, p->height);
    // At full size and already upright, the pixels can be read as they are written, which needs a
    // fraction of the memory.
    if ((!longest || longest >= side) && [p->properties[(id)kCGImagePropertyOrientation] intValue] <= 1) {
        return CGImageSourceCreateImageAtIndex(p->source, p->index, NULL);
    }
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceShouldCacheImmediately: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(longest && longest < side ? longest : side),
    };
    return CGImageSourceCreateThumbnailAtIndex(p->source, p->index, (__bridge CFDictionaryRef)options);
}

static BOOL has_alpha(CGImageRef image) {
    CGImageAlphaInfo a = CGImageGetAlphaInfo(image);
    return a != kCGImageAlphaNone && a != kCGImageAlphaNoneSkipFirst && a != kCGImageAlphaNoneSkipLast;
}

// The image's own color space when it can be drawn into, so that wide colors stay as they are.
static CGColorSpaceRef space_for(CGImageRef image) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = CGImageGetColorSpace(image);
    if (space && CGColorSpaceGetModel(space) == kCGColorSpaceModelIndexed) space = CGColorSpaceGetBaseColorSpace(space);
    CGColorSpaceModel model = space ? CGColorSpaceGetModel(space) : kCGColorSpaceModelUnknown;
    if ((model == kCGColorSpaceModelRGB || model == kCGColorSpaceModelMonochrome) && CGColorSpaceSupportsOutput(space)) return CGColorSpaceRetain(space);
    return CGColorSpaceCreateWithName(model == kCGColorSpaceModelMonochrome ? kCGColorSpaceGenericGrayGamma2_2 : kCGColorSpaceSRGB);
}

static CGContextRef canvas(size_t w, size_t h, CGColorSpaceRef space, BOOL alpha) CF_RETURNS_RETAINED {
    BOOL gray = CGColorSpaceGetModel(space) == kCGColorSpaceModelMonochrome;
    // Gray has no alpha channel in Core Graphics bitmaps.
    if (gray && alpha) {
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, 0, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(srgb);
        return c;
    }
    CGImageAlphaInfo info = alpha ? kCGImageAlphaPremultipliedLast : gray ? kCGImageAlphaNone : kCGImageAlphaNoneSkipLast;
    return CGBitmapContextCreate(NULL, w, h, 8, 0, space, (CGBitmapInfo)info);
}

// A copy without an alpha channel, on white.
static CGImageRef flatten(CGImageRef image) CF_RETURNS_RETAINED {
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    CGColorSpaceRef space = space_for(image);
    CGContextRef c = canvas(w, h, space, NO);
    CGColorSpaceRelease(space);
    if (!c) return NULL;
    CGColorRef white = CGColorCreateSRGB(1, 1, 1, 1);
    CGContextSetFillColorWithColor(c, white);
    CGColorRelease(white);
    CGContextFillRect(c, CGRectMake(0, 0, w, h));
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
    CGImageRef out = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return out;
}

// Quarter turns clockwise.
static CGImageRef turned(CGImageRef image, int turns) CF_RETURNS_RETAINED {
    turns &= 3;
    if (!turns) return CGImageRetain(image);
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    size_t tw = turns & 1 ? h : w, th = turns & 1 ? w : h;
    CGColorSpaceRef space = space_for(image);
    CGContextRef c = canvas(tw, th, space, has_alpha(image));
    CGColorSpaceRelease(space);
    if (!c) return NULL;
    CGContextTranslateCTM(c, tw / 2.0, th / 2.0);
    CGContextRotateCTM(c, -turns * M_PI_2);
    CGContextDrawImage(c, CGRectMake(-(w / 2.0), -(h / 2.0), w, h), image);
    CGImageRef out = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return out;
}

// The subject on a clear background, or NULL when there is none to find.
static CGImageRef cut_out(CGImageRef image, NSString **problem) CF_RETURNS_RETAINED {
    VNGenerateForegroundInstanceMaskRequest *request = [VNGenerateForegroundInstanceMaskRequest new];
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    NSError *error = nil;
    if (![handler performRequests:@[request] error:&error]) {
        *problem = @"The background could not be removed on this Mac.";
        return NULL;
    }
    VNInstanceMaskObservation *found = request.results.firstObject;
    // Only the mask is taken from Vision: its own cut-out picture clips wide colors.
    CVPixelBufferRef mask = found.allInstances.count ? [found generateScaledMaskForImageForInstances:found.allInstances fromRequestHandler:handler error:&error] : NULL;
    if (!mask) {
        *problem = @"No clear subject to cut out.";
        return NULL;
    }
    CGColorSpaceRef space = space_for(image);
    if (CGColorSpaceGetModel(space) != kCGColorSpaceModelRGB) {
        CGColorSpaceRelease(space);
        space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    }
    CIImage *original = [CIImage imageWithCGImage:image];
    CIImage *masked = [original imageByApplyingFilter:@"CIBlendWithRedMask" withInputParameters:@{
        kCIInputMaskImageKey: [CIImage imageWithCVPixelBuffer:mask], kCIInputBackgroundImageKey: [CIImage emptyImage]}];
    CGImageRef out = [[CIContext context] createCGImage:masked fromRect:original.extent format:kCIFormatRGBA8 colorSpace:space];
    CGColorSpaceRelease(space);
    CVPixelBufferRelease(mask);
    if (!out) *problem = @"The background could not be removed on this Mac.";
    return out;
}

// Making a copy

static NSData *encode(CGImageRef image, NSString *type, double quality, NSDictionary *kept) {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef out = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)type, 1, NULL);
    if (!out) return nil;
    NSMutableDictionary *properties = [NSMutableDictionary dictionaryWithDictionary:kept ?: @{}];
    properties[(id)kCGImageDestinationLossyCompressionQuality] = @(quality);
    if ([type isEqualToString:@"public.tiff"]) {
        NSMutableDictionary *tiff = [NSMutableDictionary dictionaryWithDictionary:properties[(id)kCGImagePropertyTIFFDictionary] ?: @{}];
        tiff[(id)kCGImagePropertyTIFFCompression] = @5; // LZW, which loses nothing
        properties[(id)kCGImagePropertyTIFFDictionary] = tiff;
    }
    CGImageDestinationAddImage(out, image, (__bridge CFDictionaryRef)properties);
    bool ok = CGImageDestinationFinalize(out);
    CFRelease(out);
    return ok ? data : nil;
}

// The original's details, for when they are to be kept. The pixels are upright by now.
static NSDictionary *kept_details(NSDictionary *source) {
    NSMutableDictionary *kept = [NSMutableDictionary dictionaryWithDictionary:source ?: @{}];
    for (id key in @[(id)kCGImagePropertyPixelWidth, (id)kCGImagePropertyPixelHeight, (id)kCGImagePropertyColorModel, (id)kCGImagePropertyDepth,
                     (id)kCGImagePropertyHasAlpha, (id)kCGImagePropertyProfileName]) [kept removeObjectForKey:key];
    kept[(id)kCGImagePropertyOrientation] = @1;
    if (kept[(id)kCGImagePropertyTIFFDictionary]) {
        NSMutableDictionary *tiff = [kept[(id)kCGImagePropertyTIFFDictionary] mutableCopy];
        tiff[(id)kCGImagePropertyTIFFOrientation] = @1;
        kept[(id)kCGImagePropertyTIFFDictionary] = tiff;
    }
    return kept;
}

// Whether the file says where, when, by whom or with what it was made. Any file can have a plain EXIF part.
static BOOL has_private_details(CbwPicture *p) {
    NSDictionary *all = p->properties, *exif = all[(id)kCGImagePropertyExifDictionary], *tiff = all[(id)kCGImagePropertyTIFFDictionary];
    if (all[(id)kCGImagePropertyGPSDictionary] || all[(id)kCGImagePropertyIPTCDictionary] || all[(id)kCGImagePropertyExifAuxDictionary]) return YES;
    for (NSString *key in all) if ([key hasPrefix:@"{Maker"]) return YES;
    for (id key in @[(id)kCGImagePropertyExifDateTimeOriginal, (id)kCGImagePropertyExifDateTimeDigitized, (id)kCGImagePropertyExifUserComment,
                     (id)kCGImagePropertyExifMakerNote, (id)kCGImagePropertyExifLensModel, (id)kCGImagePropertyExifBodySerialNumber,
                     (id)kCGImagePropertyExifCameraOwnerName]) if (exif[key]) return YES;
    for (id key in @[(id)kCGImagePropertyTIFFMake, (id)kCGImagePropertyTIFFModel, (id)kCGImagePropertyTIFFSoftware, (id)kCGImagePropertyTIFFDateTime,
                     (id)kCGImagePropertyTIFFArtist, (id)kCGImagePropertyTIFFCopyright, (id)kCGImagePropertyTIFFImageDescription,
                     (id)kCGImagePropertyTIFFHostComputer]) if (tiff[key]) return YES;
    return NO;
}

static BOOL can_write(NSString *type) {
    NSArray *all = CFBridgingRelease(CGImageDestinationCopyTypeIdentifiers());
    return [all containsObject:type];
}

// The file a job asks for, in memory.
@interface CbwCopy : NSObject {
@public
    NSData *data;
    NSString *extension, *type, *problem, *note;
    size_t width, height;
    BOOL already_small;
}
@end
@implementation CbwCopy @end

static NSString *extension_of_type(NSString *type) {
    return @{@"public.jpeg": @"jpg", @"public.png": @"png", @"public.heic": @"heic", @"public.avif": @"avif",
             @"public.tiff": @"tiff", @"com.compuserve.gif": @"gif", @"com.microsoft.bmp": @"bmp"}[type];
}

// The picture as the job wants it, before it is turned into a file.
static CGImageRef prepared(CbwPicture *p, NSDictionary *job, size_t longest, NSString **problem) CF_RETURNS_RETAINED {
    CGImageRef image = decode(p, longest);
    if (!image) { *problem = kDamaged; return NULL; }
    int turns = [job[@"turns"] intValue];
    if (turns & 3) {
        CGImageRef next = turned(image, turns);
        CGImageRelease(image);
        image = next;
    }
    if (image && [job[@"cutout"] boolValue]) {
        CGImageRef next = cut_out(image, problem);
        CGImageRelease(image);
        image = next;
    }
    if (!image && !*problem) *problem = @"Not enough memory for this picture.";
    return image;
}

static CbwCopy *convert(CbwPicture *p, NSString *path, NSDictionary *job) {
    CbwCopy *copy = [CbwCopy new];
    copy->problem = p->problem;
    if (copy->problem) return copy;

    BOOL cutout = [job[@"cutout"] boolValue], strip = [job[@"strip"] boolValue];
    int turns = [job[@"turns"] intValue] & 3;
    double quality = [job[@"quality"] doubleValue];
    uint64_t limit = [job[@"limit"] unsignedLongLongValue], original = file_size(path);
    size_t longest = [job[@"longest"] unsignedLongValue], side = MAX(p->width, p->height);

    NSString *wanted = job[@"format"];
    NSString *type = @{@"jpeg": @"public.jpeg", @"png": @"public.png", @"heic": @"public.heic", @"avif": @"public.avif"}[wanted];
    BOOL same = !type;
    if (cutout) type = @"public.png";
    else if (same) {
        type = [p->type isEqualToString:@"public.heif"] ? @"public.heic" : p->type;
        if (!extension_of_type(type) || !can_write(type)) {
            type = [p->properties[(id)kCGImagePropertyHasAlpha] boolValue] ? @"public.png" : @"public.jpeg";
            copy->note = [NSString stringWithFormat:@"%@ can’t be written on a Mac, so this became %@.",
                          path.pathExtension.uppercaseString, [type isEqualToString:@"public.png"] ? @"PNG" : @"JPEG"];
        }
    }
    if (!can_write(type)) { copy->problem = @"This Mac can’t write that file type."; return copy; }
    copy->type = type;
    BOOL same_type = [type isEqualToString:p->type];
    copy->extension = same_type ? path.pathExtension : extension_of_type(type);

    BOOL opaque_type = [type isEqualToString:@"public.jpeg"] || [type isEqualToString:@"com.microsoft.bmp"];
    BOOL lossy = [type isEqualToString:@"public.jpeg"] || [type isEqualToString:@"public.heic"] || [type isEqualToString:@"public.avif"];

    for (int round = 0;; round++) {
        NSString *problem = nil;
        CGImageRef image = prepared(p, job, longest, &problem);
        if (!image) { copy->problem = problem; return copy; }
        // Decoding can add an alpha channel to a picture that has none.
        if (has_alpha(image) && !cutout && (opaque_type || ![p->properties[(id)kCGImagePropertyHasAlpha] boolValue])) {
            CGImageRef next = flatten(image);
            CGImageRelease(image);
            image = next;
            if (!image) { copy->problem = @"Not enough memory for this picture."; return copy; }
        }
        copy->width = CGImageGetWidth(image);
        copy->height = CGImageGetHeight(image);
        NSDictionary *kept = strip ? nil : kept_details(p->properties);
        NSData *data = encode(image, type, quality, kept);

        if (limit && data.length > limit && lossy) {
            double low = 0.35, high = quality;
            NSData *best = nil;
            for (int step = 0; step < 5 && low < high; step++) {
                double mid = (low + high) / 2;
                NSData *next = encode(image, type, mid, kept);
                if (next.length && next.length <= limit) { best = next; low = mid; } else high = mid;
            }
            data = best ?: encode(image, type, 0.5, kept);
        }
        CGImageRelease(image);
        if (!data) { copy->problem = @"Can’t be turned into that type."; return copy; }
        copy->data = data;
        if (!limit || data.length <= limit) break;

        size_t now = MAX(copy->width, copy->height);
        longest = (size_t)(now * MIN(0.9, sqrt((double)limit / data.length) * 0.95));
        if (round >= 8 || longest < 64) {
            copy->problem = @"Can’t be made that small.";
            return copy;
        }
    }

    // "Best" is not asking for a smaller file, so it always gets its copy. So does a picture whose private
    // details are to go: without a copy they would quietly stay.
    BOOL shrinking = same_type && !turns && !cutout && quality < 0.9 && MAX(copy->width, copy->height) == side;
    copy->already_small = shrinking && copy->data.length >= original && !(strip && has_private_details(p));
    return copy;
}

// Saving

static NSString *save_problem(int code) {
    if (code == EACCES || code == EPERM || code == EROFS) return @"Can’t save there. Choose another folder.";
    if (code == ENOSPC || code == EDQUOT) return @"The disk is full.";
    if (code == ENOENT || code == ENOTDIR) return @"The folder to save in is gone.";
    return @"The copy could not be saved.";
}

static BOOL write_new(NSString *path, NSData *data) {
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0666);
    if (fd < 0) return NO;
    const uint8_t *bytes = data.bytes;
    size_t left = data.length;
    while (left) {
        ssize_t n = write(fd, bytes, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        bytes += n;
        left -= (size_t)n;
    }
    int code = left ? errno : 0;
    if (close(fd) != 0 && !code) code = errno;
    if (code) { unlink(path.fileSystemRepresentation); errno = code; }
    return !code;
}

static NSObject *save_lock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

// Puts the data in a new file in `dir` without replacing anything. Returns its path, or nil with a
// problem, or nil without one when cancel came first.
static NSString *save_new(NSData *data, NSString *dir, NSString *stem, NSString *extension, uint64_t generation, NSString **problem) {
    NSString *temp = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@".cbw-%@.tmp", NSUUID.UUID.UUIDString]];
    if (!write_new(temp, data)) { *problem = save_problem(errno); return nil; }
    // File names are limited to 255 bytes.
    while ([stem lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 200) {
        stem = [stem substringToIndex:[stem rangeOfComposedCharacterSequenceAtIndex:stem.length - 1].location];
    }
    NSString *saved = nil;
    @synchronized (save_lock()) {
        for (int i = 1; i < 10000 && atomic_load(&g_generation) == generation; i++) {
            NSString *name = i == 1 ? stem : [NSString stringWithFormat:@"%@ %d", stem, i];
            NSString *path = [dir stringByAppendingPathComponent:[name stringByAppendingPathExtension:extension] ?: name];
            if (renamex_np(temp.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_EXCL) == 0) { saved = path; break; }
            // Some disks, such as many USB sticks, cannot rename that way.
            if (errno == ENOTSUP && write_new(path, data)) { saved = path; break; }
            if (errno != EEXIST) { *problem = save_problem(errno); break; }
        }
    }
    unlink(temp.fileSystemRepresentation);
    return saved;
}

// Adding

static NSDictionary *item_of(NSString *path) {
    CbwPicture *p = open_picture(path);
    return @{@"path": path, @"name": path.lastPathComponent, @"w": @(p->width), @"h": @(p->height),
             @"bytes": @(file_size(path)), @"problem": p->problem ?: @""};
}

static void add_paths(NSArray<NSString *> *paths) {
    NSMutableOrderedSet<NSString *> *found = [NSMutableOrderedSet orderedSet];
    NSUInteger skipped = 0;
    BOOL capped = NO;
    NSFileManager *files = NSFileManager.defaultManager;
    for (NSString *given in paths) {
        BOOL folder = NO;
        if (![files fileExistsAtPath:given isDirectory:&folder]) { skipped++; continue; }
        if (!folder) {
            if (!picture_extension(given.pathExtension)) skipped++;
            else if (found.count >= CBW_MOST_PICTURES) capped = YES;
            else [found addObject:canonical(given)];
            continue;
        }
        NSDirectoryEnumerator<NSURL *> *walk = [files enumeratorAtURL:[NSURL fileURLWithPath:canonical(given)] includingPropertiesForKeys:@[NSURLIsRegularFileKey]
            options:NSDirectoryEnumerationSkipsHiddenFiles | NSDirectoryEnumerationSkipsPackageDescendants errorHandler:^BOOL(NSURL *url, NSError *error) {
                (void)url; (void)error;
                return YES;
            }];
        NSMutableArray<NSString *> *inside = [NSMutableArray array];
        NSUInteger seen = 0;
        for (NSURL *url in walk) {
            // A whole disk can be dropped by mistake.
            if (++seen > 200000 || inside.count > CBW_MOST_PICTURES * 2) { capped = YES; break; }
            NSNumber *regular = nil;
            [url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
            if (regular.boolValue && picture_extension(url.pathExtension)) [inside addObject:url.path];
        }
        [inside sortUsingSelector:@selector(localizedStandardCompare:)];
        for (NSString *path in inside) {
            if (found.count >= CBW_MOST_PICTURES) { capped = YES; break; }
            [found addObject:canonical(path)];
        }
    }
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *path in found) { @autoreleasepool { [items addObject:item_of(path)]; } }
    finish(@{@"kind": @"added", @"items": items, @"skipped": @(skipped), @"capped": @(capped), @"avif": @((BOOL)can_write(@"public.avif"))}, nil);
}

static dispatch_queue_t add_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("cbw.pictures.add", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0)); });
    return queue;
}

void cbw_pictures_add(const uint8_t *paths, uint64_t len) {
    NSArray *list = [text_of(paths, len) componentsSeparatedByString:@"\0"];
    dispatch_async(add_queue(), ^{ @autoreleasepool { add_paths(list); } });
}

// Pixels for the screen

static NSArray *pixels_of(CGImageRef image, size_t w, size_t h, BOOL board) {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    NSMutableData *data = [NSMutableData dataWithLength:w * h * 4];
    CGContextRef c = CGBitmapContextCreate(data.mutableBytes, w, h, 8, w * 4, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(srgb);
    if (!c) return nil;
    if (board) {
        CGContextSetGrayFillColor(c, 1, 1);
        CGContextFillRect(c, CGRectMake(0, 0, w, h));
        CGContextSetGrayFillColor(c, 0.8, 1);
        for (size_t y = 0; y < h; y += 16) for (size_t x = (y / 16 & 1) * 16; x < w; x += 32) CGContextFillRect(c, CGRectMake(x, y, 16, 16));
    }
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
    CGContextRelease(c);
    uint8_t *p = data.mutableBytes;
    for (size_t i = 0; i < w * h * 4; i += 4) {
        uint8_t a = p[i + 3];
        if (a && a < 255) for (int k = 0; k < 3; k++) p[i + k] = (uint8_t)MIN(255, (p[i + k] * 255 + a / 2) / a);
    }
    return @[data, @(w), @(h)];
}

static NSOperationQueue *thumb_queue(void) {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [NSOperationQueue new];
        queue.maxConcurrentOperationCount = 2;
        queue.qualityOfService = NSQualityOfServiceUtility;
    });
    return queue;
}

void cbw_pictures_thumb(const uint8_t *bytes, uint64_t len) {
    NSDictionary *job = job_of(bytes, len);
    [thumb_queue() addOperationWithBlock:^{
        @autoreleasepool {
            uint64_t item = [job[@"id"] unsignedLongLongValue];
            CbwPicture *p = open_picture(job[@"path"] ?: @"");
            // An animation still has a first frame to show.
            CGImageRef image = p->width ? decode(p, 96) : NULL;
            NSDictionary *pixels = nil;
            if (image) {
                CGImageRef upright = turned(image, [job[@"turns"] intValue]);
                CGImageRelease(image);
                if (upright) {
                    NSArray *shown = pixels_of(upright, CGImageGetWidth(upright), CGImageGetHeight(upright), has_alpha(upright));
                    if (shown) pixels = @{@(item * 4): shown};
                    CGImageRelease(upright);
                }
            }
            finish(@{@"kind": @"thumb", @"id": @(item), @"ok": @((BOOL)(pixels != nil))}, pixels);
        }
    }];
}

static dispatch_queue_t preview_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("cbw.pictures.preview", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0)); });
    return queue;
}

static void preview(NSDictionary *job, uint64_t seq) {
    uint64_t item = [job[@"id"] unsignedLongLongValue];
    NSString *path = job[@"path"] ?: @"";
    if (atomic_load(&g_preview_seq) != seq) return;
    CbwPicture *p = open_picture(path);
    NSMutableDictionary *result = [@{@"kind": @"preview", @"id": @(item), @"seq": [job[@"seq"] ?: @0 copy], @"bytes": @(file_size(path)),
                                     @"made": @0, @"w": @0, @"h": @0, @"small": @NO, @"problem": @"", @"note": @""} mutableCopy];
    NSMutableDictionary *pixels = [NSMutableDictionary dictionary];
    size_t view = MAX(200, MIN(1600, [job[@"view"] unsignedLongValue]));

    CGImageRef before = p->width ? decode(p, view) : NULL;
    if (before) {
        CGImageRef next = turned(before, [job[@"turns"] intValue]);
        CGImageRelease(before);
        before = next;
    }
    CbwCopy *copy = atomic_load(&g_preview_seq) == seq ? convert(p, path, job) : nil;
    if (!copy) { CGImageRelease(before); return; }
    result[@"problem"] = copy->problem ?: @"";
    result[@"note"] = copy->note ?: @"";
    CGImageRef after = NULL;
    if (copy->data && !copy->problem) {
        result[@"made"] = @(copy->data.length);
        result[@"w"] = @(copy->width);
        result[@"h"] = @(copy->height);
        result[@"small"] = @(copy->already_small);
        CGImageSourceRef made = CGImageSourceCreateWithData((__bridge CFDataRef)copy->data, NULL);
        if (made) {
            after = CGImageSourceCreateThumbnailAtIndex(made, 0, (__bridge CFDictionaryRef)@{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                (id)kCGImageSourceCreateThumbnailWithTransform: @YES, (id)kCGImageSourceThumbnailMaxPixelSize: @(view)});
            CFRelease(made);
        }
    }
    if (before) {
        size_t w = CGImageGetWidth(before), h = CGImageGetHeight(before);
        BOOL board = has_alpha(before) && [p->properties[(id)kCGImagePropertyHasAlpha] boolValue];
        board |= [job[@"cutout"] boolValue] && after;
        NSArray *first = pixels_of(before, w, h, board);
        NSArray *second = after ? pixels_of(after, w, h, board) : nil;
        if (first) pixels[@1] = first;
        if (second) pixels[@2] = second;
        CGImageRelease(before);
    }
    CGImageRelease(after);
    if (atomic_load(&g_preview_seq) == seq) finish(result, pixels);
}

void cbw_pictures_preview(const uint8_t *bytes, uint64_t len) {
    NSDictionary *job = job_of(bytes, len);
    uint64_t seq = atomic_fetch_add(&g_preview_seq, 1) + 1;
    dispatch_async(preview_queue(), ^{ @autoreleasepool { preview(job, seq); } });
}

// Copies

static NSOperationQueue *make_queue(void) {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [NSOperationQueue new];
        queue.maxConcurrentOperationCount = 3;
        queue.qualityOfService = NSQualityOfServiceUserInitiated;
    });
    return queue;
}

static NSCondition *g_room;
static size_t g_used; // Megapixels being worked on, guarded by g_room

static size_t take_room(size_t megapixels) {
    size_t n = MAX(1, MIN(CBW_PIXEL_ROOM, megapixels));
    [g_room lock];
    while (g_used + n > CBW_PIXEL_ROOM) [g_room wait];
    g_used += n;
    [g_room unlock];
    return n;
}

static void give_room(size_t n) {
    [g_room lock];
    g_used -= n;
    [g_room broadcast];
    [g_room unlock];
}

static void make(NSDictionary *job, uint64_t generation) {
    NSString *path = job[@"path"] ?: @"";
    NSMutableDictionary *result = [@{@"kind": @"made", @"id": job[@"id"] ?: @0, @"batch": job[@"batch"] ?: @0, @"bytes": @(file_size(path)),
                                     @"made": @0, @"w": @0, @"h": @0, @"small": @NO, @"path": @"", @"problem": @"", @"note": @""} mutableCopy];
    CbwPicture *p = open_picture(path);
    // Turning a picture or cutting it out holds a second copy of its pixels.
    BOOL copied = [p->properties[(id)kCGImagePropertyOrientation] intValue] > 1 || [job[@"turns"] intValue] || [job[@"cutout"] boolValue];
    size_t room = take_room(p->width * p->height / 1000000 * (copied ? 2 : 1));
    if (atomic_load(&g_generation) != generation) { give_room(room); return; }
    finish(@{@"kind": @"started", @"id": job[@"id"] ?: @0, @"batch": job[@"batch"] ?: @0}, nil);
    CbwCopy *copy;
    NSString *problem, *saved = nil;
    // What the conversion used has to be freed before the room is given to the next picture.
    @autoreleasepool {
        copy = convert(p, path, job);
        problem = copy->problem;
        if (!problem && !copy->already_small && atomic_load(&g_generation) == generation) {
            NSString *dir = job[@"dir"];
            if (!dir.length) dir = path.stringByDeletingLastPathComponent;
            NSString *suffix = [job[@"cutout"] boolValue] ? @"cutout" : copy->data.length < file_size(path) ? @"small" : @"copy";
            NSString *stem = [NSString stringWithFormat:@"%@-%@", path.lastPathComponent.stringByDeletingPathExtension, suffix];
            saved = save_new(copy->data, dir, stem, copy->extension.length ? copy->extension : extension_of_type(copy->type), generation, &problem);
        }
    }
    give_room(room);
    if (!saved && !problem && !copy->already_small) return; // Cancelled
    result[@"made"] = @(saved ? copy->data.length : 0);
    result[@"w"] = @(copy->width);
    result[@"h"] = @(copy->height);
    result[@"small"] = @((BOOL)(copy->already_small && !problem));
    result[@"path"] = saved ?: @"";
    result[@"problem"] = problem ?: @"";
    result[@"note"] = copy->note ?: @"";
    finish(result, nil);
}

void cbw_pictures_make(const uint8_t *bytes, uint64_t len) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g_room = [NSCondition new]; });
    NSDictionary *job = job_of(bytes, len);
    uint64_t generation = atomic_load(&g_generation);
    [make_queue() addOperationWithBlock:^{
        @autoreleasepool {
            if (atomic_load(&g_generation) == generation) make(job, generation);
        }
    }];
}

void cbw_pictures_cancel(void) {
    @synchronized (save_lock()) { atomic_fetch_add(&g_generation, 1); }
    [make_queue() cancelAllOperations];
}

void cbw_pictures_reveal(const uint8_t *paths, uint64_t len) {
    NSMutableArray *urls = [NSMutableArray array];
    for (NSString *path in [text_of(paths, len) componentsSeparatedByString:@"\0"]) {
        if (!path.length || ![NSFileManager.defaultManager fileExistsAtPath:path]) continue;
        // Files in other folders would each open another window.
        NSURL *url = [NSURL fileURLWithPath:path];
        if (!urls.count || [url.URLByDeletingLastPathComponent isEqual:[urls.firstObject URLByDeletingLastPathComponent]]) [urls addObject:url];
    }
    if (urls.count) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:urls];
}
