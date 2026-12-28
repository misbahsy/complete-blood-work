#include "kit_mac.h"

#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Vision/Vision.h>
#include <unistd.h>

// The picture tools. Every value arrives as text; every answer has the same keys.

#define MOST_PIXELS 160000000.0
#define MOST_SIDE 32000

#pragma mark - Asking and answering

static NSString *str(NSDictionary *a, NSString *key) {
    id v = a[key];
    return [v isKindOfClass:NSString.class] ? v : @"";
}

static double num(NSDictionary *a, NSString *key, double otherwise) {
    NSString *s = str(a, key);
    for (NSString *noise in @[@",", @"%", @"$", @" "]) s = [s stringByReplacingOccurrencesOfString:noise withString:@""];
    return s.length ? s.doubleValue : otherwise;
}

static BOOL yes(NSDictionary *a, NSString *key) { return [str(a, key) isEqualToString:@"yes"]; }

static NSArray<NSString *> *paths_of(NSDictionary *a, NSString *key) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *p in [str(a, key) componentsSeparatedByString:@"\n"]) if (p.length) [out addObject:p];
    return out;
}

static NSMutableDictionary *reply(void) {
    return [@{@"answer": @"", @"text": @"", @"rows": [NSMutableArray array], @"files": [NSMutableArray array],
              @"colors": [NSMutableArray array], @"note": @"", @"secret": @NO} mutableCopy];
}

static void add_row(NSMutableDictionary *r, NSString *label, NSString *value) {
    [r[@"rows"] addObject:@{@"label": label, @"value": value}];
}

#pragma mark - Colors

typedef struct { double r, g, b, a; } Rgba;

static BOOL read_color(NSString *text, Rgba *out) {
    NSString *s = [text.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSDictionary *names = @{@"white": @"ffffff", @"black": @"000000", @"red": @"e03131", @"green": @"2f9e44", @"blue": @"1c7ed6",
                            @"yellow": @"ffd43b", @"orange": @"f76707", @"purple": @"7048e8", @"pink": @"e64980", @"gray": @"868e96",
                            @"grey": @"868e96", @"navy": @"0b2545", @"cream": @"f8f1e5"};
    if ([s isEqualToString:@"transparent"] || [s isEqualToString:@"none"] || [s isEqualToString:@"clear"]) { *out = (Rgba){0, 0, 0, 0}; return YES; }
    s = names[s] ?: s;
    if ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    if ([s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet].location != NSNotFound) return NO;
    if (s.length == 3) s = [NSString stringWithFormat:@"%C%C%C%C%C%C", [s characterAtIndex:0], [s characterAtIndex:0],
                            [s characterAtIndex:1], [s characterAtIndex:1], [s characterAtIndex:2], [s characterAtIndex:2]];
    if (s.length != 6) return NO;
    unsigned v = 0;
    [[NSScanner scannerWithString:s] scanHexInt:&v];
    *out = (Rgba){(v >> 16) / 255.0, (v >> 8 & 255) / 255.0, (v & 255) / 255.0, 1};
    return YES;
}

static BOOL color_arg(NSDictionary *a, NSString *key, NSString *otherwise, Rgba *out, NSString **why) {
    NSString *s = str(a, key).length ? str(a, key) : otherwise;
    if (read_color(s, out)) return YES;
    *why = [NSString stringWithFormat:@"\"%@\" is not a color. Write a name such as white, or a code such as #ff8800.", s];
    return NO;
}

static void fill_color(CGContextRef c, Rgba k) {
    CGColorRef color = CGColorCreateSRGB(k.r, k.g, k.b, k.a);
    CGContextSetFillColorWithColor(c, color);
    CGColorRelease(color);
}

static NSColor *ns_color(Rgba k) { return [NSColor colorWithSRGBRed:k.r green:k.g blue:k.b alpha:k.a]; }

static double lightness(Rgba k) { return 0.2126 * k.r + 0.7152 * k.g + 0.0722 * k.b; }

// A color name or code, or one of the named gradients.
static BOOL paint_background(CGContextRef c, CGRect area, NSString *name, NSString **why) {
    NSDictionary *gradients = @{@"sunset": @[@"#ff7e5f", @"#feb47b"], @"ocean": @[@"#2193b0", @"#6dd5ed"],
                                @"violet": @[@"#7f53ac", @"#647dee"], @"forest": @[@"#134e5e", @"#71b280"],
                                @"night": @[@"#0f2027", @"#2c5364"]};
    NSArray *stops = gradients[name.lowercaseString];
    if (!stops) {
        Rgba k;
        if (!read_color(name, &k)) {
            *why = [NSString stringWithFormat:@"\"%@\" is not a background. Use a color, or sunset, ocean, violet, forest or night.", name];
            return NO;
        }
        if (k.a > 0) { fill_color(c, k); CGContextFillRect(c, area); }
        return YES;
    }
    Rgba a, b;
    read_color(stops[0], &a);
    read_color(stops[1], &b);
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGFloat comps[8] = {a.r, a.g, a.b, 1, b.r, b.g, b.b, 1};
    CGGradientRef g = CGGradientCreateWithColorComponents(srgb, comps, NULL, 2);
    CGContextSaveGState(c);
    CGContextClipToRect(c, area);
    CGContextDrawLinearGradient(c, g, CGPointMake(CGRectGetMinX(area), CGRectGetMaxY(area)), CGPointMake(CGRectGetMaxX(area), CGRectGetMinY(area)),
                                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGContextRestoreGState(c);
    CGGradientRelease(g);
    CGColorSpaceRelease(srgb);
    return YES;
}

#pragma mark - Reading

@interface CbwImage : NSObject {
@public
    CGImageRef image; // Upright
    NSDictionary *properties;
    NSString *type, *path;
    size_t width, height; // Of the file as shown, even when decoded smaller
    size_t count;
}
@end
@implementation CbwImage
- (void)dealloc { CGImageRelease(image); }
@end

static NSString *const kDamaged = @"is damaged, or not fully downloaded";

// ImageIO reads half a picture without complaint, so the file's own lengths are checked.
static BOOL cut_short(NSData *data, NSString *type) {
    const uint8_t *b = data.bytes;
    size_t n = data.length;
    if ([type isEqualToString:@"public.png"]) {
        for (size_t at = 8; at + 12 <= n;) {
            uint64_t len = OSReadBigInt32(b, at);
            if (len + 12 > n - at) return YES;
            if (!memcmp(b + at + 4, "IEND", 4)) return NO;
            at += len + 12;
        }
        return YES;
    }
    if ([type isEqualToString:@"public.jpeg"]) {
        for (size_t at = 2; at + 4 <= n && b[at] == 0xff;) {
            uint8_t m = b[at + 1];
            if (m == 0xff) { at++; continue; }
            if (m == 0x01 || (m >= 0xd0 && m <= 0xd8)) { at += 2; continue; }
            size_t len = (size_t)b[at + 2] << 8 | b[at + 3];
            if (m == 0xda) return at + 2 + len >= n || !memmem(b + at + 2 + len, n - (at + 2 + len), "\xff\xd9", 2);
            at += 2 + len;
        }
    }
    return NO;
}

// The file's facts, without its pixels. nil with the rest of a sentence about it in *why.
static CbwImage *peek(NSString *path, CGImageSourceRef *source_out, NSString **why) {
    if (access(path.fileSystemRepresentation, R_OK) != 0) { *why = @"could not be opened. It may have been moved"; return nil; }
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCache: @NO});
    size_t count = source ? CGImageSourceGetCount(source) : 0;
    if (!count) { if (source) CFRelease(source); *why = @"is not a picture this Mac can read"; return nil; }
    CbwImage *p = [CbwImage new];
    p->path = path;
    p->count = count;
    p->type = (__bridge NSString *)CGImageSourceGetType(source);
    size_t index = CGImageSourceGetPrimaryImageIndex(source);
    p->properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
    size_t w = [p->properties[(id)kCGImagePropertyPixelWidth] unsignedLongValue], h = [p->properties[(id)kCGImagePropertyPixelHeight] unsignedLongValue];
    int o = [p->properties[(id)kCGImagePropertyOrientation] intValue];
    p->width = o >= 5 ? h : w;
    p->height = o >= 5 ? w : h;
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!w || !h || cut_short(data, p->type)) { CFRelease(source); *why = kDamaged; return nil; }
    if (source_out) *source_out = source; else CFRelease(source);
    return p;
}

static BOOL several(CbwImage *p) {
    return p->count > 1 && [@[@"com.compuserve.gif", @"public.png", @"public.tiff", @"org.webmproject.webp"] containsObject:p->type];
}

// Upright pixels, no longer than `longest` on either side when that is given.
static BOOL has_alpha(CGImageRef image) {
    CGImageAlphaInfo a = CGImageGetAlphaInfo(image);
    return a != kCGImageAlphaNone && a != kCGImageAlphaNoneSkipFirst && a != kCGImageAlphaNoneSkipLast;
}

static CbwImage *load(NSString *path, size_t longest, NSString **why) {
    CGImageSourceRef source = NULL;
    CbwImage *p = peek(path, &source, why);
    if (!p) return nil;
    if (several(p)) {
        CFRelease(source);
        *why = [p->type isEqualToString:@"public.tiff"] ? @"has several pages, so it was left alone. Use \"Animation or pages to pictures\" first"
                                                        : @"is an animation, so it was left alone. Use \"Animation or pages to pictures\" first";
        return nil;
    }
    size_t side = MAX(p->width, p->height);
    if (!longest && (double)p->width * p->height > MOST_PIXELS) { CFRelease(source); *why = @"is too large to work on"; return nil; }
    size_t index = CGImageSourceGetPrimaryImageIndex(source);
    if ((!longest || longest >= side) && [p->properties[(id)kCGImagePropertyOrientation] intValue] <= 1) {
        p->image = CGImageSourceCreateImageAtIndex(source, index, NULL);
    } else {
        NSDictionary *options = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                                  (id)kCGImageSourceShouldCacheImmediately: @YES,
                                  (id)kCGImageSourceThumbnailMaxPixelSize: @(longest && longest < side ? longest : side)};
        p->image = CGImageSourceCreateThumbnailAtIndex(source, index, (__bridge CFDictionaryRef)options);
    }
    CFRelease(source);
    if (!p->image) { *why = kDamaged; return nil; }
    // Decoding can add an empty alpha channel to a picture that has none.
    if (has_alpha(p->image) && ![p->properties[(id)kCGImagePropertyHasAlpha] boolValue]) {
        CGColorSpaceRef space = CGImageGetColorSpace(p->image);
        BOOL rgb = space && CGColorSpaceGetModel(space) == kCGColorSpaceModelRGB && CGColorSpaceSupportsOutput(space);
        CGColorSpaceRef into = rgb ? CGColorSpaceRetain(space) : CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(NULL, CGImageGetWidth(p->image), CGImageGetHeight(p->image), 8, 0, into, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGColorSpaceRelease(into);
        if (c) {
            CGContextDrawImage(c, CGRectMake(0, 0, CGImageGetWidth(p->image), CGImageGetHeight(p->image)), p->image);
            CGImageRelease(p->image);
            p->image = CGBitmapContextCreateImage(c);
            CGContextRelease(c);
        }
    }
    return p;
}

static BOOL see_through(CbwImage *p) { return has_alpha(p->image); }

#pragma mark - Drawing

// The picture's own RGB space, so that wide colors survive resizing and turning.
static CGColorSpaceRef space_for(CGImageRef image) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = CGImageGetColorSpace(image);
    if (space && CGColorSpaceGetModel(space) == kCGColorSpaceModelRGB && CGColorSpaceSupportsOutput(space)) return CGColorSpaceRetain(space);
    return CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
}

static CGContextRef canvas_in(size_t w, size_t h, CGColorSpaceRef space) CF_RETURNS_RETAINED {
    if (!w || !h || w > MOST_SIDE || h > MOST_SIDE || (double)w * h > MOST_PIXELS) return NULL;
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (c) CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
    return c;
}

static CGContextRef canvas(size_t w, size_t h) CF_RETURNS_RETAINED {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = canvas_in(w, h, srgb);
    CGColorSpaceRelease(srgb);
    return c;
}

// The context's picture; the context is released. NULL stays NULL.
static CGImageRef finished(CGContextRef c) CF_RETURNS_RETAINED {
    if (!c) return NULL;
    CGImageRef out = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    return out;
}

// Draws `image` stretched to `w` by `h`, keeping its color space.
static CGImageRef scaled(CGImageRef image, size_t w, size_t h) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = space_for(image);
    CGContextRef c = canvas_in(w, h, space);
    CGColorSpaceRelease(space);
    if (c) CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
    return finished(c);
}

// Covers `area` with the picture, cutting off what sticks out.
static void draw_cover(CGContextRef c, CGImageRef image, CGRect area) {
    double s = MAX(area.size.width / CGImageGetWidth(image), area.size.height / CGImageGetHeight(image));
    double w = CGImageGetWidth(image) * s, h = CGImageGetHeight(image) * s;
    CGContextSaveGState(c);
    CGContextClipToRect(c, area);
    CGContextDrawImage(c, CGRectMake(CGRectGetMidX(area) - w / 2, CGRectGetMidY(area) - h / 2, w, h), image);
    CGContextRestoreGState(c);
}

static CGRect fitted(double iw, double ih, CGRect area) {
    double s = MIN(area.size.width / iw, area.size.height / ih);
    return CGRectMake(CGRectGetMidX(area) - iw * s / 2, CGRectGetMidY(area) - ih * s / 2, iw * s, ih * s);
}

static void rounded_path(CGContextRef c, CGRect r, double radius) {
    radius = MAX(0, MIN(radius, MIN(r.size.width, r.size.height) / 2));
    CGPathRef path = CGPathCreateWithRoundedRect(r, radius, radius, NULL);
    CGContextAddPath(c, path);
    CGPathRelease(path);
}

static void fill_round(CGContextRef c, CGRect r, double radius, Rgba k) {
    fill_color(c, k);
    rounded_path(c, r, radius);
    CGContextFillPath(c);
}

// A part of a Core Image picture as sRGB pixels.
static CGImageRef rendered(CIImage *image, CGRect area) CF_RETURNS_RETAINED {
    static CIContext *context;
    if (!context) context = [CIContext context];
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef out = [context createCGImage:image fromRect:area format:kCIFormatRGBA8 colorSpace:srgb];
    CGColorSpaceRelease(srgb);
    return out;
}

#pragma mark - Writing

static BOOL can_write(NSString *type) {
    NSArray *all = CFBridgingRelease(CGImageDestinationCopyTypeIdentifiers());
    return [all containsObject:type];
}

static NSString *type_of_format(NSString *format) {
    return @{@"jpg": @"public.jpeg", @"png": @"public.png", @"heic": @"public.heic", @"tiff": @"public.tiff",
             @"bmp": @"com.microsoft.bmp", @"gif": @"com.compuserve.gif", @"avif": @"public.avif"}[format.lowercaseString];
}

static NSString *ending_of(NSString *type) {
    return @{@"public.jpeg": @"jpg", @"public.png": @"png", @"public.heic": @"heic", @"public.tiff": @"tiff",
             @"com.microsoft.bmp": @"bmp", @"com.compuserve.gif": @"gif", @"public.avif": @"avif"}[type];
}

// The type a changed picture is saved as: the one it had, unless that cannot hold the result.
static NSString *keep_type(CbwImage *p, BOOL needs_alpha) {
    NSString *t = [p->type isEqualToString:@"public.heif"] ? @"public.heic" : p->type;
    if (!ending_of(t) || !can_write(t)) t = see_through(p) ? @"public.png" : @"public.jpeg";
    if (needs_alpha && ([t isEqualToString:@"public.jpeg"] || [t isEqualToString:@"com.microsoft.bmp"] || [t isEqualToString:@"com.compuserve.gif"])) t = @"public.png";
    return t;
}

// The original's details for a copy whose pixels are already upright.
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

static NSData *encode(CGImageRef image, NSString *type, double quality, NSDictionary *kept) {
    if (!image) return nil;
    CGImageRef flat = NULL;
    // These cannot hold see-through parts: put them on white.
    if (has_alpha(image) && ([type isEqualToString:@"public.jpeg"] || [type isEqualToString:@"com.microsoft.bmp"])) {
        CGColorSpaceRef space = space_for(image);
        CGContextRef c = CGBitmapContextCreate(NULL, CGImageGetWidth(image), CGImageGetHeight(image), 8, 0, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGColorSpaceRelease(space);
        if (!c) return nil;
        CGRect all = CGRectMake(0, 0, CGImageGetWidth(image), CGImageGetHeight(image));
        fill_color(c, (Rgba){1, 1, 1, 1});
        CGContextFillRect(c, all);
        CGContextDrawImage(c, all, image);
        flat = finished(c);
        image = flat;
    }
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef out = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)type, 1, NULL);
    if (!out) { CGImageRelease(flat); return nil; }
    NSMutableDictionary *properties = [NSMutableDictionary dictionaryWithDictionary:kept ?: @{}];
    properties[(id)kCGImageDestinationLossyCompressionQuality] = @(quality);
    if ([type isEqualToString:@"public.tiff"]) {
        NSMutableDictionary *tiff = [NSMutableDictionary dictionaryWithDictionary:properties[(id)kCGImagePropertyTIFFDictionary] ?: @{}];
        tiff[(id)kCGImagePropertyTIFFCompression] = @5; // LZW loses nothing
        properties[(id)kCGImagePropertyTIFFDictionary] = tiff;
    }
    CGImageDestinationAddImage(out, image, (__bridge CFDictionaryRef)properties);
    bool ok = CGImageDestinationFinalize(out);
    CFRelease(out);
    CGImageRelease(flat);
    return ok && data.length ? data : nil;
}

// Writes a new file and never replaces one. nil with a full sentence in *why.
static NSString *put(NSData *data, NSString *folder, NSString *name, NSString *ending, NSString **why) {
    if (!data) { *why = @"The file could not be made. The picture may be too large."; return nil; }
    NSString *temp = cbw_kit_temp(folder, ending);
    if (!temp) { *why = @"Nothing can be saved in that folder. Choose another one."; return nil; }
    if (![data writeToFile:temp options:0 error:nil]) { *why = @"The file could not be saved. Check that the disk is not full."; return nil; }
    // File names are limited to 255 bytes.
    while ([name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 200) name = [name substringToIndex:[name rangeOfComposedCharacterSequenceAtIndex:name.length - 1].location];
    NSString *made = cbw_kit_place(temp, folder, name, ending);
    if (!made) *why = @"The file could not be saved.";
    return made;
}

static NSString *save(CGImageRef image, NSString *type, double quality, NSDictionary *kept, NSString *folder, NSString *name, NSString **why) {
    if (!image) { *why = @"There is not enough memory for a picture that large."; return nil; }
    if (!can_write(type)) { *why = @"This Mac cannot write that kind of file."; return nil; }
    NSData *data = encode(image, type, quality, kept);
    if (!data) { *why = @"The picture could not be turned into that kind of file."; return nil; }
    return put(data, folder, name, ending_of(type), why);
}

static NSString *folder_for(NSDictionary *a, NSString *path) {
    return str(a, @"folder").length ? str(a, @"folder") : path.stringByDeletingLastPathComponent;
}

static NSString *downloads(NSDictionary *a) {
    return str(a, @"folder").length ? str(a, @"folder") : [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
}

static NSString *stem(NSString *path) { return path.lastPathComponent.stringByDeletingPathExtension; }

static NSString *named(NSString *path, NSString *suffix) { return [NSString stringWithFormat:@"%@-%@", stem(path), suffix]; }

// A new folder for several files: filled under a hidden name, then given its own.
static NSString *new_folder(NSString *parent, NSString **why) {
    NSString *temp = cbw_kit_temp(parent, @"folder");
    if (!temp || ![NSFileManager.defaultManager createDirectoryAtPath:temp withIntermediateDirectories:NO attributes:nil error:nil]) {
        *why = @"Nothing can be saved in that folder. Choose another one.";
        return nil;
    }
    return temp;
}

static BOOL put_in(NSData *data, NSString *folder, NSString *name, NSString **why) {
    NSString *path = [folder stringByAppendingPathComponent:name];
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    if (data && [data writeToFile:path options:0 error:nil]) return YES;
    *why = @"The files could not be saved. Check that the disk is not full.";
    return NO;
}

static NSString *place_folder(NSString *temp, NSString *parent, NSString *name, NSString **why) {
    NSString *made = cbw_kit_place(temp, parent, name, @"");
    if (!made) *why = @"The folder could not be saved.";
    return made;
}

#pragma mark - One picture at a time

// "\"a.png\" is damaged." from the rest of a sentence, or "a.png: A whole one."
static NSString *about(NSString *path, NSString *problem) {
    unichar first = [problem characterAtIndex:0];
    return first >= 'a' && first <= 'z' ? [NSString stringWithFormat:@"\"%@\" %@.", path.lastPathComponent, problem]
                                         : [NSString stringWithFormat:@"%@: %@", path.lastPathComponent, problem];
}

// Does `work` for every file. It returns the files it made, or nil with a problem: either a whole
// sentence, or (from reading) the rest of one that starts with the file's name.
static NSMutableDictionary *each(NSDictionary *a, NSString **why, NSArray<NSString *> *(^work)(NSString *path, NSString **problem)) {
    NSArray<NSString *> *files = paths_of(a, @"files");
    if (!files.count) { *why = @"Choose at least one picture."; return nil; }
    NSMutableDictionary *r = reply();
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    NSUInteger done = 0, good = 0;
    for (NSString *path in files) {
        @autoreleasepool {
            NSString *problem = nil;
            NSArray *made = work(path, &problem);
            if (made) { good++; [r[@"files"] addObjectsFromArray:made]; }
            else [failed addObject:about(path, problem ?: @"could not be used")];
        }
        cbw_kit_progress((double)++done / files.count);
    }
    if (!good) { *why = failed.firstObject; return nil; }
    NSUInteger made = [r[@"files"] count];
    r[@"answer"] = made == 1 ? @"1 file made" : [NSString stringWithFormat:@"%lu files made", (unsigned long)made];
    if (failed.count) {
        r[@"note"] = [NSString stringWithFormat:@"%lu of %lu could not be done. %@%@", (unsigned long)failed.count, (unsigned long)files.count,
                      [[failed subarrayWithRange:NSMakeRange(0, MIN(3, failed.count))] componentsJoinedByString:@" "], failed.count > 3 ? @" …" : @""];
    }
    return r;
}

static void add_note(NSMutableDictionary *r, NSString *more) {
    r[@"note"] = [r[@"note"] length] ? [NSString stringWithFormat:@"%@ %@", r[@"note"], more] : more;
}

static NSDictionary *convert(NSDictionary *a, NSString **why) {
    NSString *type = type_of_format(str(a, @"format"));
    if (!type || !can_write(type)) { *why = @"This Mac cannot write that kind of file."; return nil; }
    double quality = MAX(1, MIN(100, num(a, @"quality", 90))) / 100;
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = load(path, 0, problem);
        if (!p) return nil;
        NSString *made = save(p->image, type, quality, yes(a, @"strip") ? nil : kept_details(p->properties), folder_for(a, path), stem(path), problem);
        return made ? @[made] : nil;
    });
}

static NSString *kilobytes(uint64_t bytes) {
    return bytes >= 1000000 ? [NSString stringWithFormat:@"%.1f MB", bytes / 1e6] : [NSString stringWithFormat:@"%.0f KB", MAX(1, bytes / 1e3)];
}

static uint64_t size_of(NSString *path) { return [[NSFileManager.defaultManager attributesOfItemAtPath:path error:nil] fileSize]; }

static NSDictionary *compress(NSDictionary *a, NSString **why) {
    double quality = MAX(1, MIN(100, num(a, @"quality", 70))) / 100;
    double wanted_limit = num(a, @"limit", 0);
    if (wanted_limit < 0) { *why = @"The size limit cannot be below zero."; return nil; }
    uint64_t limit = (uint64_t)(wanted_limit * 1000);
    NSString *wanted = type_of_format(str(a, @"format"));
    __block uint64_t before = 0, after = 0;
    NSMutableDictionary *out = each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = load(path, 0, problem);
        if (!p) return nil;
        NSString *type = wanted ?: @"public.jpeg";
        if ([type isEqualToString:@"public.jpeg"] && see_through(p)) type = @"public.png";
        CGImageRef image = CGImageRetain(p->image);
        NSDictionary *kept = yes(a, @"strip") ? nil : kept_details(p->properties);
        NSData *data = nil;
        for (int round = 0; round < 12; round++) {
            data = encode(image, type, quality, kept);
            if (!data || !limit || data.length <= limit) break;
            if (![type isEqualToString:@"public.png"]) {
                double low = 0.3, high = quality;
                NSData *best = nil;
                for (int step = 0; step < 5 && low < high; step++) {
                    double mid = (low + high) / 2;
                    NSData *next = encode(image, type, mid, kept);
                    if (next && next.length <= limit) { best = next; low = mid; } else high = mid;
                }
                if (best) { data = best; break; }
            }
            double s = MIN(0.9, sqrt((double)limit / data.length));
            size_t w = (size_t)(CGImageGetWidth(image) * s), h = (size_t)(CGImageGetHeight(image) * s);
            if (w < 16 || h < 16) break;
            CGImageRef smaller = scaled(p->image, w, h);
            CGImageRelease(image);
            image = smaller;
            if (!image) break;
        }
        CGImageRelease(image);
        if (!data) { *problem = @"The picture could not be made smaller."; return nil; }
        if (limit && data.length > limit) { *problem = @"It cannot be made that small."; return nil; }
        uint64_t original = size_of(path);
        // Asked for another type under a size, a picture may grow as long as it stays under it.
        BOOL other_type = ![type isEqualToString:[UTType typeWithFilenameExtension:path.pathExtension].identifier];
        if (data.length >= original && !(other_type && limit)) {
            *problem = other_type ? [NSString stringWithFormat:@"It is already smaller than it would be as %@, so no copy was made. To change its type anyway, use Change picture type.", ending_of(type).uppercaseString]
                                  : @"Already as small as this setting can make it, so no copy was made.";
            return nil;
        }
        NSString *made = put(data, folder_for(a, path), named(path, @"small"), ending_of(type), problem);
        if (!made) return nil;
        before += original;
        after += data.length;
        return @[made];
    });
    if (out && before) out[@"answer"] = [NSString stringWithFormat:@"%@ → %@", kilobytes(before), kilobytes(after)];
    return out;
}

static NSDictionary *resize(NSDictionary *a, NSString **why) {
    NSString *by = str(a, @"by");
    double size = num(a, @"size", 0);
    if (size <= 0) { *why = @"Type a size above zero."; return nil; }
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *facts = peek(path, NULL, problem);
        if (!facts) return nil;
        double w = facts->width, h = facts->height;
        double s = [by isEqualToString:@"Width"] ? size / w : [by isEqualToString:@"Height"] ? size / h
                 : [by isEqualToString:@"Percent"] ? size / 100 : size / MAX(w, h);
        double dw = MAX(1, round(w * s)), dh = MAX(1, round(h * s));
        if (dw > MOST_SIDE || dh > MOST_SIDE || dw * dh > MOST_PIXELS) { *problem = @"That size is too large."; return nil; }
        size_t nw = dw, nh = dh;
        // Decoding no bigger than needed keeps huge photos out of memory.
        CbwImage *p = load(path, s < 1 ? MAX(nw, nh) : 0, problem);
        if (!p) return nil;
        CGImageRef out = scaled(p->image, nw, nh);
        NSString *made = save(out, keep_type(p, NO), 0.92, yes(a, @"strip") ? nil : kept_details(p->properties), folder_for(a, path),
                              named(path, [NSString stringWithFormat:@"%zux%zu", nw, nh]), problem);
        CGImageRelease(out);
        return made ? @[made] : nil;
    });
}

// Makes every picture exactly `width` by `height`.
static NSDictionary *fit(NSDictionary *a, NSString **why) {
    double width = round(num(a, @"width", 0)), height = round(num(a, @"height", 0));
    if (width < 1 || height < 1 || width > 16000 || height > 16000 || width * height > MOST_PIXELS) { *why = @"Use a width and height from 1 to 16,000."; return nil; }
    NSString *how = str(a, @"how");
    NSString *back = str(a, @"background").length ? str(a, @"background") : @"white";
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *facts = peek(path, NULL, problem);
        if (!facts) return nil;
        double s = MAX(width / facts->width, height / facts->height);
        CbwImage *p = load(path, s < 1 ? (size_t)ceil(MAX(facts->width, facts->height) * s) : 0, problem);
        if (!p) return nil;
        CGContextRef c = canvas(width, height);
        if (!c) { *problem = @"There is not enough memory for a picture that large."; return nil; }
        CGRect all = CGRectMake(0, 0, width, height);
        Rgba k = {0, 0, 0, 1};
        BOOL fitting = [how hasPrefix:@"Fit"];
        if (fitting && [back.lowercaseString isEqualToString:@"blur"]) {
            // A soft, darkened copy of the picture behind it.
            CGContextRef small = canvas(MAX(1, width / 24), MAX(1, height / 24));
            draw_cover(small, p->image, CGRectMake(0, 0, CGBitmapContextGetWidth(small), CGBitmapContextGetHeight(small)));
            CGImageRef tiny = finished(small);
            CIImage *soft = [[[CIImage imageWithCGImage:tiny] imageByClampingToExtent] imageByApplyingGaussianBlurWithSigma:2];
            CGImageRef blurred = rendered(soft, CGRectMake(0, 0, CGImageGetWidth(tiny), CGImageGetHeight(tiny)));
            CGContextDrawImage(c, all, blurred);
            fill_color(c, (Rgba){0, 0, 0, 0.25});
            CGContextFillRect(c, all);
            CGImageRelease(blurred);
            CGImageRelease(tiny);
        } else if (fitting) {
            if (!paint_background(c, all, back, problem)) { CGContextRelease(c); return nil; }
            if (!read_color(back, &k)) k.a = 1;
        }
        if ([how isEqualToString:@"Circle"]) {
            CGContextAddEllipseInRect(c, all);
            CGContextClip(c);
            k.a = 0;
        }
        if (fitting) CGContextDrawImage(c, fitted(CGImageGetWidth(p->image), CGImageGetHeight(p->image), all), p->image);
        else if ([how isEqualToString:@"Stretch"]) CGContextDrawImage(c, all, p->image);
        else draw_cover(c, p->image, all);
        CGImageRef out = finished(c);
        NSString *made = save(out, keep_type(p, k.a < 1 || (!fitting && see_through(p))), 0.92, nil, folder_for(a, path),
                              named(path, [NSString stringWithFormat:@"%.0fx%.0f", width, height]), problem);
        CGImageRelease(out);
        return made ? @[made] : nil;
    });
}

// Turns clockwise by quarters, then mirrors.
static CGImageRef turned(CGImageRef image, int turns, BOOL sideways, BOOL upside) CF_RETURNS_RETAINED {
    if (!turns && !sideways && !upside) return CGImageRetain(image);
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    size_t tw = turns & 1 ? h : w, th = turns & 1 ? w : h;
    CGColorSpaceRef space = space_for(image);
    CGContextRef c = canvas_in(tw, th, space);
    CGColorSpaceRelease(space);
    if (!c) return NULL;
    CGContextTranslateCTM(c, tw / 2.0, th / 2.0);
    CGContextScaleCTM(c, sideways ? -1 : 1, upside ? -1 : 1);
    CGContextRotateCTM(c, -turns * M_PI_2);
    CGContextDrawImage(c, CGRectMake(-(w / 2.0), -(h / 2.0), w, h), image);
    return finished(c);
}

// Tilts clockwise by a small angle and keeps the largest rectangle of the same shape with no empty corners.
static CGImageRef straightened(CGImageRef image, double degrees) CF_RETURNS_RETAINED {
    double angle = fabs(degrees) * M_PI / 180, w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    double s = MIN(w / (w * cos(angle) + h * sin(angle)), h / (w * sin(angle) + h * cos(angle)));
    double nw = MAX(1, floor(w * s)), nh = MAX(1, floor(h * s));
    CGColorSpaceRef space = space_for(image);
    CGContextRef c = canvas_in(nw, nh, space);
    CGColorSpaceRelease(space);
    if (!c) return NULL;
    CGContextTranslateCTM(c, nw / 2, nh / 2);
    CGContextRotateCTM(c, -degrees * M_PI / 180);
    CGContextDrawImage(c, CGRectMake(-w / 2, -h / 2, w, h), image);
    return finished(c);
}

static NSDictionary *transform(NSDictionary *a, NSString **why) {
    NSString *rotate = str(a, @"rotate"), *flip = str(a, @"flip"), *ratio = str(a, @"ratio");
    int turns = [rotate isEqualToString:@"Right"] ? 1 : [rotate isEqualToString:@"Upside down"] ? 2 : [rotate isEqualToString:@"Left"] ? 3 : 0;
    BOOL sideways = [flip isEqualToString:@"Mirror"] || [flip isEqualToString:@"Both"], upside = [flip isEqualToString:@"Top to bottom"] || [flip isEqualToString:@"Both"];
    double angle = num(a, @"angle", 0);
    if (fabs(angle) > 45) { *why = @"Straighten by 45 degrees at most."; return nil; }
    double want = 0;
    NSArray<NSString *> *parts = [ratio componentsSeparatedByString:@":"];
    if (parts.count == 2 && parts[0].doubleValue > 0 && parts[1].doubleValue > 0) want = parts[0].doubleValue / parts[1].doubleValue;
    else if (ratio.length && ![ratio isEqualToString:@"Keep"]) { *why = @"Write a shape such as 4:5, or Keep."; return nil; }
    if (!turns && !sideways && !upside && !angle && !want) { *why = @"Choose something to change: a turn, a mirror, a shape or an angle."; return nil; }
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = load(path, 0, problem);
        if (!p) return nil;
        CGImageRef image = turned(p->image, turns, sideways, upside);
        if (image && angle) { CGImageRef next = straightened(image, angle); CGImageRelease(image); image = next; }
        if (image && want) {
            double w = CGImageGetWidth(image), h = CGImageGetHeight(image);
            double nw = w / h > want ? MAX(1, round(h * want)) : w, nh = w / h > want ? h : MAX(1, round(w / want));
            CGImageRef next = CGImageCreateWithImageInRect(image, CGRectMake(floor((w - nw) / 2), floor((h - nh) / 2), nw, nh));
            CGImageRelease(image);
            image = next;
        }
        NSString *suffix = want ? @"cropped" : angle ? @"straightened" : turns ? @"rotated" : @"flipped";
        NSString *made = save(image, keep_type(p, NO), 0.92, yes(a, @"strip") ? nil : kept_details(p->properties), folder_for(a, path), named(path, suffix), problem);
        CGImageRelease(image);
        return made ? @[made] : nil;
    });
}

#pragma mark - Lettering

static NSDictionary *font_attributes(NSFont *font, NSColor *color, NSTextAlignment align) {
    NSMutableParagraphStyle *para = [NSMutableParagraphStyle new];
    para.alignment = align;
    return @{NSFontAttributeName: font, NSForegroundColorAttributeName: color, NSParagraphStyleAttributeName: para};
}

static NSSize text_size(NSString *text, NSDictionary *attributes, double width) {
    NSRect r = [text boundingRectWithSize:NSMakeSize(width, 1e6) options:NSStringDrawingUsesLineFragmentOrigin attributes:attributes context:nil];
    return NSMakeSize(ceil(r.size.width), ceil(r.size.height));
}

// Draws wrapped text filling `box`, whose origin is at its bottom left as everywhere in Core Graphics.
static void draw_text(CGContextRef c, NSString *text, NSDictionary *attributes, CGRect box) {
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
    [text drawWithRect:box options:NSStringDrawingUsesLineFragmentOrigin attributes:attributes context:nil];
    [NSGraphicsContext restoreGraphicsState];
}

static NSFont *heavy(double size) { return [NSFont systemFontOfSize:size weight:NSFontWeightBold]; }

#pragma mark - Pixels

typedef struct { uint8_t *b; size_t w, h; } Pixels;

// Straight (not premultiplied) sRGB RGBA, top row first. b is NULL when there is no memory.
static Pixels pixels_of(CGImageRef image) {
    Pixels p = {NULL, CGImageGetWidth(image), CGImageGetHeight(image)};
    p.b = calloc(p.w * p.h, 4);
    if (!p.b) return p;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(p.b, p.w, p.h, 8, p.w * 4, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(srgb);
    if (!c) { free(p.b); p.b = NULL; return p; }
    CGContextDrawImage(c, CGRectMake(0, 0, p.w, p.h), image);
    CGContextRelease(c);
    for (size_t i = 0; i < p.w * p.h * 4; i += 4) {
        unsigned a = p.b[i + 3];
        if (a && a < 255) for (int k = 0; k < 3; k++) p.b[i + k] = (uint8_t)MIN(255, (p.b[i + k] * 255 + a / 2) / a);
    }
    return p;
}

// Takes over the buffer.
static CGImageRef image_of(Pixels p) CF_RETURNS_RETAINED {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef data = CGDataProviderCreateWithCFData((__bridge CFDataRef)[NSData dataWithBytesNoCopy:p.b length:p.w * p.h * 4 freeWhenDone:YES]);
    CGImageRef out = CGImageCreate(p.w, p.h, 8, 32, p.w * 4, srgb, (CGBitmapInfo)kCGImageAlphaLast, data, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(data);
    CGColorSpaceRelease(srgb);
    return out;
}

static uint8_t clamp8(double v) { return v <= 0 ? 0 : v >= 255 ? 255 : (uint8_t)(v + 0.5); }

// Brightness as the eye sees it (Rec. 709 weights).
static double luma(const uint8_t *p) { return 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2]; }

static uint8_t *gray_of(Pixels p) {
    uint8_t *g = malloc(p.w * p.h);
    if (g) for (size_t i = 0; i < p.w * p.h; i++) g[i] = clamp8(luma(p.b + i * 4));
    return g;
}

// Three passes of a box blur each way, close to a Gaussian.
static void box_blur(uint8_t *g, size_t w, size_t h, int radius) {
    uint8_t *line = malloc(MAX(w, h));
    if (!line) return;
    for (int pass = 0; pass < 6; pass++) {
        BOOL across = !(pass & 1);
        size_t lines = across ? h : w, step = across ? 1 : w;
        int64_t n = across ? w : h;
        for (size_t l = 0; l < lines; l++) {
            uint8_t *base = g + (across ? l * w : l);
            for (int64_t i = 0; i < n; i++) line[i] = base[i * step];
            int64_t sum = 0;
            for (int64_t i = -radius; i <= radius; i++) sum += line[MAX(0, MIN(n - 1, i))];
            for (int64_t i = 0; i < n; i++) {
                base[i * step] = (uint8_t)(sum / (2 * radius + 1));
                sum += line[MIN(n - 1, i + radius + 1)] - line[MAX(0, i - radius)];
            }
        }
    }
    free(line);
}

// Effects worked out pixel by pixel. NO means it is one for Core Image.
static BOOL pixel_effect(Pixels p, NSString *effect, double amount, Rgba dark, Rgba light) {
    size_t n = p.w * p.h;
    double t = amount / 100;
    if ([effect isEqualToString:@"Invert"]) {
        for (size_t i = 0; i < n * 4; i += 4) for (int k = 0; k < 3; k++) p.b[i + k] = clamp8(p.b[i + k] + t * (255 - 2 * p.b[i + k]));
    } else if ([effect isEqualToString:@"Grayscale"] || [effect isEqualToString:@"Sepia"]) {
        BOOL sepia = [effect isEqualToString:@"Sepia"];
        for (size_t i = 0; i < n * 4; i += 4) {
            uint8_t *c = p.b + i;
            double y = luma(c), r = y, g = y, b = y;
            if (sepia) { r = y * 1.07 + 14; g = y * 0.90 + 6; b = y * 0.69; }
            c[0] = clamp8(c[0] + t * (r - c[0]));
            c[1] = clamp8(c[1] + t * (g - c[1]));
            c[2] = clamp8(c[2] + t * (b - c[2]));
        }
    } else if ([effect isEqualToString:@"Duotone"]) {
        for (size_t i = 0; i < n * 4; i += 4) {
            uint8_t *c = p.b + i;
            double y = luma(c) / 255;
            c[0] = clamp8(255 * (dark.r + y * (light.r - dark.r)));
            c[1] = clamp8(255 * (dark.g + y * (light.g - dark.g)));
            c[2] = clamp8(255 * (dark.b + y * (light.b - dark.b)));
        }
    } else if ([effect isEqualToString:@"Tint"]) {
        double colors[3] = {light.r, light.g, light.b};
        for (size_t i = 0; i < n * 4; i += 4) {
            uint8_t *c = p.b + i;
            double y = luma(c) / 255;
            // Black stays black and white stays white; the middle takes the color.
            for (int k = 0; k < 3; k++) {
                double tinted = y < 0.5 ? colors[k] * y * 2 : colors[k] + (1 - colors[k]) * (y - 0.5) * 2;
                c[k] = clamp8(c[k] + t * (255 * tinted - c[k]));
            }
        }
    } else if ([effect isEqualToString:@"Posterize"]) {
        int levels = 2 + (int)round(t * 6);
        for (size_t i = 0; i < n * 4; i += 4) for (int k = 0; k < 3; k++) p.b[i + k] = clamp8(round(p.b[i + k] / 255.0 * (levels - 1)) * 255 / (levels - 1));
    } else if ([effect isEqualToString:@"Threshold"]) {
        for (size_t i = 0; i < n * 4; i += 4) p.b[i] = p.b[i + 1] = p.b[i + 2] = luma(p.b + i) >= t * 255 ? 255 : 0;
    } else if ([effect isEqualToString:@"Solarize"]) {
        double cut = 255 * (1 - t);
        for (size_t i = 0; i < n * 4; i += 4) for (int k = 0; k < 3; k++) if (p.b[i + k] > cut) p.b[i + k] = 255 - p.b[i + k];
    } else if ([effect isEqualToString:@"Gamma"]) {
        uint8_t map[256];
        double gamma = pow(2, (amount - 50) / 25);
        for (int v = 0; v < 256; v++) map[v] = clamp8(255 * pow(v / 255.0, 1 / gamma));
        for (size_t i = 0; i < n * 4; i += 4) for (int k = 0; k < 3; k++) p.b[i + k] = map[p.b[i + k]];
    } else if ([effect isEqualToString:@"Grain"]) {
        uint32_t seed = 2463534242u; // The same picture always gets the same grain
        for (size_t i = 0; i < n * 4; i += 4) {
            seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5;
            double noise = ((seed & 1023) / 1023.0 - 0.5) * t * 120;
            for (int k = 0; k < 3; k++) p.b[i + k] = clamp8(p.b[i + k] + noise);
        }
    } else if ([effect isEqualToString:@"Edges"] || [effect isEqualToString:@"Emboss"]) {
        uint8_t *g = gray_of(p);
        if (!g) return YES;
        BOOL emboss = [effect isEqualToString:@"Emboss"];
        double strength = 0.5 + t * 1.5;
        // Neighbors further apart in big pictures, so outlines are as clear as in small ones.
        size_t step = MAX(1, MAX(p.w, p.h) / 1200);
        for (size_t y = 0; y < p.h; y++) {
            size_t up = y > step ? y - step : 0, down = MIN(p.h - 1, y + step);
            for (size_t x = 0; x < p.w; x++) {
                size_t l = x > step ? x - step : 0, r = MIN(p.w - 1, x + step);
                int a = g[up * p.w + l], b = g[up * p.w + x], c = g[up * p.w + r], d = g[y * p.w + l];
                int f = g[y * p.w + r], h = g[down * p.w + l], i = g[down * p.w + x], j = g[down * p.w + r];
                double v;
                if (emboss) v = 128 + (j + (f + i) / 2.0 - a - (b + d) / 2.0) * strength / 2;
                else {
                    double gx = c + 2 * f + j - a - 2 * d - h, gy = h + 2 * i + j - a - 2 * b - c;
                    v = sqrt(gx * gx + gy * gy) * strength;
                }
                uint8_t *out = p.b + (y * p.w + x) * 4;
                out[0] = out[1] = out[2] = clamp8(v);
            }
        }
        free(g);
    } else if ([effect isEqualToString:@"Sketch"]) {
        // Pencil look: gray divided by the inverse of its blurred inverse.
        uint8_t *g = gray_of(p), *soft = g ? malloc(n) : NULL;
        if (soft) {
            for (size_t i = 0; i < n; i++) soft[i] = 255 - g[i];
            box_blur(soft, p.w, p.h, MAX(1, (int)(MAX(p.w, p.h) * (0.002 + t * 0.012))));
            for (size_t i = 0; i < n; i++) {
                double v = soft[i] >= 255 ? 255 : g[i] * 255.0 / (255 - soft[i]);
                p.b[i * 4] = p.b[i * 4 + 1] = p.b[i * 4 + 2] = clamp8(255 * pow(MIN(255, v) / 255, 1.6));
            }
        }
        free(g);
        free(soft);
    } else return NO;
    return YES;
}

// Machado, Oliveira and Fernandes (2009), severity 1, applied to linear light.
static const double kProtan[9] = {0.152286, 1.052583, -0.204868, 0.114503, 0.786281, 0.099216, -0.003882, -0.048116, 1.051998};
static const double kDeutan[9] = {0.367322, 0.860646, -0.227968, 0.280085, 0.672501, 0.047413, -0.011820, 0.042940, 0.968881};
static const double kTritan[9] = {1.255528, -0.076749, -0.178779, -0.078411, 0.930809, 0.147602, 0.004733, 0.691367, 0.303900};
static const double kAchrom[9] = {0.2126, 0.7152, 0.0722, 0.2126, 0.7152, 0.0722, 0.2126, 0.7152, 0.0722};

static CIImage *matrix(CIImage *in, const double *m) {
    return [in imageByApplyingFilter:@"CIColorMatrix" withInputParameters:@{
        @"inputRVector": [CIVector vectorWithX:m[0] Y:m[1] Z:m[2] W:0],
        @"inputGVector": [CIVector vectorWithX:m[3] Y:m[4] Z:m[5] W:0],
        @"inputBVector": [CIVector vectorWithX:m[6] Y:m[7] Z:m[8] W:0]}];
}

static CIImage *core_effect(CIImage *in, NSString *effect, double amount) {
    double t = amount / 100, side = MAX(in.extent.size.width, in.extent.size.height);
    CIImage *edge = [in imageByClampingToExtent];
    CIVector *middle = [CIVector vectorWithX:CGRectGetMidX(in.extent) Y:CGRectGetMidY(in.extent)];
    if ([effect isEqualToString:@"Blur"]) return [edge imageByApplyingGaussianBlurWithSigma:MAX(0.5, side * t * 0.03)];
    if ([effect isEqualToString:@"Sharpen"]) return [edge imageByApplyingFilter:@"CIUnsharpMask" withInputParameters:@{@"inputRadius": @(MAX(1.2, side / 900)), @"inputIntensity": @(t * 2)}];
    if ([effect isEqualToString:@"Pixelate"]) return [edge imageByApplyingFilter:@"CIPixellate" withInputParameters:@{@"inputScale": @(MAX(2, side * (0.004 + t * 0.035))), @"inputCenter": [CIVector vectorWithX:0 Y:0]}];
    if ([effect isEqualToString:@"Halftone"]) return [edge imageByApplyingFilter:@"CICMYKHalftone" withInputParameters:@{@"inputWidth": @(MAX(3, side * (0.003 + t * 0.014))), @"inputCenter": middle, @"inputSharpness": @0.7}];
    if ([effect isEqualToString:@"Vignette"]) return [in imageByApplyingFilter:@"CIVignetteEffect" withInputParameters:@{@"inputCenter": middle, @"inputRadius": @(side * 0.55), @"inputIntensity": @(t), @"inputFalloff": @0.5}];
    if ([effect isEqualToString:@"Hue shift"]) return [in imageByApplyingFilter:@"CIHueAdjust" withInputParameters:@{@"inputAngle": @(t * 2 * M_PI)}];
    if ([effect isEqualToString:@"Brightness"]) return [in imageByApplyingFilter:@"CIExposureAdjust" withInputParameters:@{@"inputEV": @((amount - 50) / 25)}];
    if ([effect isEqualToString:@"Contrast"]) return [in imageByApplyingFilter:@"CIColorControls" withInputParameters:@{@"inputContrast": @(1 + (amount - 50) / 100)}];
    if ([effect isEqualToString:@"Saturation"]) return [in imageByApplyingFilter:@"CIColorControls" withInputParameters:@{@"inputSaturation": @(amount / 50)}];
    if ([effect isEqualToString:@"Warm"] || [effect isEqualToString:@"Cool"]) {
        double to = [effect isEqualToString:@"Warm"] ? 6500 + 4000 * t : 6500 - 2500 * t;
        return [in imageByApplyingFilter:@"CITemperatureAndTint" withInputParameters:@{@"inputNeutral": [CIVector vectorWithX:to Y:0], @"inputTargetNeutral": [CIVector vectorWithX:6500 Y:0]}];
    }
    NSDictionary *looks = @{@"Noir": @"CIPhotoEffectNoir", @"Vintage": @"CIPhotoEffectTransfer", @"Instant": @"CIPhotoEffectInstant",
                            @"Fade": @"CIPhotoEffectFade", @"Chrome": @"CIPhotoEffectChrome"};
    if (looks[effect]) return [in imageByApplyingFilter:looks[effect] withInputParameters:@{}];
    if ([effect isEqualToString:@"Matte"]) return [in imageByApplyingFilter:@"CIToneCurve" withInputParameters:@{
        @"inputPoint0": [CIVector vectorWithX:0 Y:0.2 * t], @"inputPoint1": [CIVector vectorWithX:0.25 Y:0.28], @"inputPoint2": [CIVector vectorWithX:0.5 Y:0.5],
        @"inputPoint3": [CIVector vectorWithX:0.75 Y:0.72], @"inputPoint4": [CIVector vectorWithX:1 Y:1 - 0.12 * t]}];
    if ([effect isEqualToString:@"Red-blind (protanopia)"]) return matrix(in, kProtan);
    if ([effect isEqualToString:@"Green-blind (deuteranopia)"]) return matrix(in, kDeutan);
    if ([effect isEqualToString:@"Blue-blind (tritanopia)"]) return matrix(in, kTritan);
    if ([effect isEqualToString:@"No color vision"]) return matrix(in, kAchrom);
    return nil;
}

static CGImageRef with_effect(CGImageRef image, NSString *effect, double amount, Rgba dark, Rgba light) CF_RETURNS_RETAINED {
    Pixels p = pixels_of(image);
    if (!p.b) return NULL;
    if (pixel_effect(p, effect, amount, dark, light)) return image_of(p);
    free(p.b);
    CIImage *in = [CIImage imageWithCGImage:image];
    CIImage *out = core_effect(in, effect, amount);
    return out ? rendered(out, in.extent) : NULL;
}

// The picture beside how it looks with each kind of color blindness, with names.
static CGImageRef blindness_sheet(CGImageRef image) CF_RETURNS_RETAINED {
    NSArray *names = @[@"As it is", @"Red-blind (protanopia)", @"Green-blind (deuteranopia)", @"Blue-blind (tritanopia)", @"No color vision"];
    double s = MIN(1, 900.0 / MAX(CGImageGetWidth(image), CGImageGetHeight(image)));
    double w = MAX(200, round(CGImageGetWidth(image) * s)), h = MAX(1, round(CGImageGetHeight(image) * s));
    double label = 34, gap = 14, W = 3 * w + 4 * gap, H = 2 * (h + label) + 3 * gap;
    CGImageRef small = scaled(image, w, MAX(1, round(w * CGImageGetHeight(image) / CGImageGetWidth(image))));
    CGContextRef c = small ? canvas(W, H) : NULL;
    if (!c) { CGImageRelease(small); return NULL; }
    h = CGImageGetHeight(small);
    fill_color(c, (Rgba){1, 1, 1, 1});
    CGContextFillRect(c, CGRectMake(0, 0, W, CGBitmapContextGetHeight(c)));
    NSDictionary *at = font_attributes(heavy(18), NSColor.blackColor, NSTextAlignmentCenter);
    for (int i = 0; i < 5; i++) {
        CGImageRef shown = i ? with_effect(small, names[i], 100, (Rgba){0}, (Rgba){0}) : CGImageRetain(small);
        double x = gap + (i % 3) * (w + gap), top = H - gap - (i / 3) * (h + label + gap);
        CGContextDrawImage(c, CGRectMake(x, top - h, w, h), shown);
        draw_text(c, names[i], at, CGRectMake(x, top - h - label + 4, w, 26));
        CGImageRelease(shown);
    }
    CGImageRelease(small);
    return finished(c);
}

static double usual_amount(NSString *name) {
    NSDictionary *usual = @{@"Grayscale": @100, @"Sepia": @100, @"Invert": @100, @"Tint": @100, @"Gamma": @65, @"Brightness": @62,
                            @"Contrast": @70, @"Saturation": @70, @"Blur": @35, @"Sharpen": @40, @"Pixelate": @40, @"Halftone": @40,
                            @"Vignette": @70, @"Grain": @35, @"Edges": @35, @"Sketch": @45, @"Matte": @60};
    return usual[name] ? [usual[name] doubleValue] : 50;
}

static NSDictionary *effect(NSDictionary *a, NSString **why) {
    NSString *name = str(a, @"effect");
    double amount = num(a, @"amount", usual_amount(name));
    if (amount < 0 || amount > 100) { *why = @"Use a strength from 0 to 100."; return nil; }
    Rgba dark, light;
    if (!color_arg(a, @"dark", @"#1b1f5e", &dark, why) || !color_arg(a, @"light", @"#ffd8a8", &light, why)) return nil;
    NSString *suffix = [name.lowercaseString componentsSeparatedByString:@" ("].firstObject;
    suffix = [suffix stringByReplacingOccurrencesOfString:@" " withString:@"-"];
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = load(path, 0, problem);
        if (!p) return nil;
        CGImageRef out = [name isEqualToString:@"Color blindness check"] ? blindness_sheet(p->image) : with_effect(p->image, name, amount, dark, light);
        NSString *made = save(out, keep_type(p, see_through(p)), 0.92, nil, folder_for(a, path), named(path, suffix), problem);
        CGImageRelease(out);
        return made ? @[made] : nil;
    });
}

#pragma mark - Frames

// Draws the picture, its window or device around it, on a background with room for a shadow.
static CGImageRef framed(CGImageRef image, NSString *style, double size, Rgba color, NSString *back, BOOL dark, NSString **why) CF_RETURNS_RETAINED {
    double w = CGImageGetWidth(image), h = CGImageGetHeight(image), shorter = MIN(w, h), t = size / 100;
    if ([style isEqualToString:@"Border"]) {
        double edge = MAX(1, round(shorter * t));
        CGContextRef c = canvas(w + 2 * edge, h + 2 * edge);
        if (!c) return NULL;
        if (color.a > 0) { fill_color(c, color); CGContextFillRect(c, CGRectMake(0, 0, w + 2 * edge, h + 2 * edge)); }
        CGContextDrawImage(c, CGRectMake(edge, edge, w, h), image);
        return finished(c);
    }
    if ([style isEqualToString:@"Rounded corners"]) {
        CGContextRef c = canvas(w, h);
        if (!c) return NULL;
        rounded_path(c, CGRectMake(0, 0, w, h), shorter * t);
        CGContextClip(c);
        CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
        return finished(c);
    }
    if ([style isEqualToString:@"Circle"]) {
        CGContextRef c = canvas(shorter, shorter);
        if (!c) return NULL;
        CGContextAddEllipseInRect(c, CGRectMake(0, 0, shorter, shorter));
        CGContextClip(c);
        CGContextDrawImage(c, CGRectMake(floor((shorter - w) / 2), floor((shorter - h) / 2), w, h), image);
        return finished(c);
    }
    // The rest stand on a background.
    BOOL phone = [style isEqualToString:@"Phone"], laptop = [style isEqualToString:@"Laptop"];
    BOOL browser = [style isEqualToString:@"Browser window"], mac = [style isEqualToString:@"Mac window"], win = [style isEqualToString:@"Windows window"];
    double unit = MAX(w, h) / 1000.0;
    double bar = browser ? round(MAX(28, 52 * unit)) : mac || win ? round(MAX(22, 38 * unit)) : 0;
    double bezel = phone ? round(MAX(8, shorter * 0.035)) : laptop ? round(MAX(6, w * 0.018)) : 0;
    double base = laptop ? round(MAX(12, w * 0.045)) : 0, lip = laptop ? round(w * 0.09) : 0;
    double bw = w + 2 * bezel + 2 * lip, bh = h + bar + 2 * bezel + base;
    double pad = round(MAX(bw, bh) * t);
    double W = bw + 2 * pad, H = bh + 2 * pad;
    CGContextRef c = canvas(W, H);
    if (!c) return NULL;
    if (!paint_background(c, CGRectMake(0, 0, W, H), back, why)) { CGContextRelease(c); return NULL; }
    CGRect body = CGRectMake(pad + lip, pad + base, w + 2 * bezel, h + bar + 2 * bezel);
    double radius = phone ? shorter * 0.14 : laptop ? w * 0.025 : bar ? MAX(8, 14 * unit) : shorter * 0.02;
    Rgba chrome = dark ? (Rgba){0.17, 0.17, 0.18, 1} : (Rgba){0.93, 0.93, 0.94, 1};
    Rgba ink = dark ? (Rgba){0.85, 0.85, 0.86, 1} : (Rgba){0.30, 0.30, 0.32, 1};
    Rgba device = {0.07, 0.07, 0.08, 1};
    CGColorRef shade = CGColorCreateSRGB(0, 0, 0, 0.35);
    CGContextSaveGState(c);
    CGContextSetShadowWithColor(c, CGSizeMake(0, -MAX(W, H) * 0.008), MAX(W, H) * 0.025, shade);
    CGColorRelease(shade);
    fill_round(c, body, radius, phone || laptop ? device : bar ? chrome : (Rgba){1, 1, 1, 1});
    CGContextRestoreGState(c);
    CGRect screen = CGRectMake(body.origin.x + bezel, body.origin.y + bezel, w, h);
    CGContextSaveGState(c);
    if (bar) rounded_path(c, body, radius);
    else rounded_path(c, screen, phone ? radius - bezel : laptop ? bezel / 2 : radius);
    CGContextClip(c);
    CGContextDrawImage(c, screen, image);
    CGContextRestoreGState(c);
    double top = CGRectGetMaxY(body), mid = top - bar / 2;
    if (mac || browser) {
        double dot = bar * (browser ? 0.22 : 0.32);
        Rgba lights[3] = {{1, 0.37, 0.34, 1}, {1, 0.74, 0.18, 1}, {0.16, 0.79, 0.25, 1}};
        for (int i = 0; i < 3; i++) {
            fill_color(c, lights[i]);
            CGContextFillEllipseInRect(c, CGRectMake(body.origin.x + bar * 0.45 + i * dot * 1.65, mid - dot / 2, dot, dot));
        }
    }
    if (browser) {
        double x = body.origin.x + bar * 0.45 + bar * 0.22 * 1.65 * 3 + bar * 0.5;
        CGRect pill = CGRectMake(x, mid - bar * 0.3, MAX(1, CGRectGetMaxX(body) - x - bar * 1.2), bar * 0.6);
        fill_round(c, pill, bar * 0.3, dark ? (Rgba){0.10, 0.10, 0.11, 1} : (Rgba){1, 1, 1, 1});
    }
    if (win) {
        CGColorRef line = CGColorCreateSRGB(ink.r, ink.g, ink.b, 1);
        CGContextSetStrokeColorWithColor(c, line);
        CGColorRelease(line);
        double s = bar * 0.28, step = bar * 1.2, x = CGRectGetMaxX(body) - step * 0.65;
        CGContextSetLineWidth(c, MAX(1, bar * 0.04));
        CGContextMoveToPoint(c, x - s / 2, mid - s / 2); CGContextAddLineToPoint(c, x + s / 2, mid + s / 2);
        CGContextMoveToPoint(c, x - s / 2, mid + s / 2); CGContextAddLineToPoint(c, x + s / 2, mid - s / 2);
        CGContextAddRect(c, CGRectMake(x - step - s / 2, mid - s / 2, s, s));
        CGContextMoveToPoint(c, x - 2 * step - s / 2, mid); CGContextAddLineToPoint(c, x - 2 * step + s / 2, mid);
        CGContextStrokePath(c);
    }
    if (phone && h > w) {
        CGRect island = CGRectMake(CGRectGetMidX(screen) - w * 0.15, CGRectGetMaxY(screen) - w * 0.105, w * 0.30, w * 0.075);
        fill_round(c, island, w * 0.04, device);
    }
    if (laptop) {
        CGRect foot = CGRectMake(pad, pad, bw, base);
        fill_round(c, foot, base * 0.35, (Rgba){0.62, 0.64, 0.67, 1});
        CGRect notch = CGRectMake(CGRectGetMidX(foot) - bw * 0.07, pad + base * 0.6, bw * 0.14, base * 0.4);
        fill_round(c, notch, base * 0.15, (Rgba){0.45, 0.47, 0.50, 1});
    }
    return finished(c);
}

static NSDictionary *frame(NSDictionary *a, NSString **why) {
    NSString *style = str(a, @"style");
    double size = num(a, @"size", [style isEqualToString:@"Rounded corners"] ? 6 : [style isEqualToString:@"Border"] ? 4 : 8);
    if (size < 0 || size > 50) { *why = @"Use a size from 0 to 50."; return nil; }
    Rgba color;
    if (!color_arg(a, @"color", @"white", &color, why)) return nil;
    NSString *back = str(a, @"background").length ? str(a, @"background") : @"violet";
    NSString *suffix = [style.lowercaseString stringByReplacingOccurrencesOfString:@" " withString:@"-"];
    BOOL round_corners = [style isEqualToString:@"Rounded corners"] || [style isEqualToString:@"Circle"];
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = load(path, 0, problem);
        if (!p) return nil;
        CGImageRef out = framed(p->image, style, size, color, back, [str(a, @"look") isEqualToString:@"Dark"], problem);
        if (!out) { if (!*problem) *problem = @"The frame could not be drawn. The picture may be too large."; return nil; }
        Rgba k;
        BOOL clear = round_corners || ([style isEqualToString:@"Border"] ? color.a < 1 : read_color(back, &k) && k.a < 1);
        NSString *made = save(out, keep_type(p, clear || see_through(p)), 0.92, nil, folder_for(a, path), named(path, suffix), problem);
        CGImageRelease(out);
        return made ? @[made] : nil;
    });
}

#pragma mark - Words

// The largest size from `start` down at which the words fit, without breaking one in the middle.
static double fitting_size(NSString *text, NSString *face, double start, double width, double height) {
    double size = start;
    for (; size > 6; size *= 0.92) {
        NSFont *font = (face ? [NSFont fontWithName:face size:size] : nil) ?: heavy(size);
        NSDictionary *at = font_attributes(font, NSColor.blackColor, NSTextAlignmentCenter);
        BOOL words_fit = YES;
        for (NSString *word in [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
            if ([word sizeWithAttributes:at].width > width) words_fit = NO;
        }
        if (words_fit && text_size(text, at, width).height <= height) break;
    }
    return size;
}

static void meme_line(CGContextRef c, NSString *text, double w, double h, BOOL at_top) {
    if (!text.length) return;
    text = text.uppercaseString;
    double margin = w * 0.04, width = w - 2 * margin;
    double size = fitting_size(text, @"Impact", w * 0.11, width, h * 0.35);
    NSFont *font = [NSFont fontWithName:@"Impact" size:size] ?: heavy(size);
    NSMutableDictionary *outline = [font_attributes(font, NSColor.blackColor, NSTextAlignmentCenter) mutableCopy];
    outline[NSStrokeColorAttributeName] = NSColor.blackColor;
    outline[NSStrokeWidthAttributeName] = @14; // Percent of the size, centred on the edge
    double height = text_size(text, outline, width).height;
    CGRect box = CGRectMake(margin, at_top ? h - margin - height : margin, width, height);
    CGContextSetLineJoin(c, kCGLineJoinRound);
    draw_text(c, text, outline, box);
    draw_text(c, text, font_attributes(font, NSColor.whiteColor, NSTextAlignmentCenter), box);
}

static NSDictionary *words(NSDictionary *a, NSString **why) {
    NSString *style = str(a, @"style"), *text = str(a, @"text"), *bottom = str(a, @"bottom"), *position = str(a, @"position");
    double size = num(a, @"size", 5), opacity = num(a, @"opacity", 60);
    if (size <= 0 || size > 40) { *why = @"Use a text size from 1 to 40."; return nil; }
    if (opacity < 0 || opacity > 100) { *why = @"Use a visibility from 0 to 100."; return nil; }
    if (!text.length && !bottom.length) { *why = @"Type the words first."; return nil; }
    Rgba color, back;
    BOOL caption = [style isEqualToString:@"Caption bar"];
    if (!color_arg(a, @"color", caption ? @"black" : @"white", &color, why) || !color_arg(a, @"background", @"white", &back, why)) return nil;
    BOOL meme = [style isEqualToString:@"Meme"], mark = [style isEqualToString:@"Watermark"];
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = load(path, 0, problem);
        if (!p) return nil;
        double w = CGImageGetWidth(p->image), h = CGImageGetHeight(p->image);
        double pt = MAX(8, w * size / 100), margin = MAX(4, w * 0.03);
        double bar = 0;
        BOOL above = [position isEqualToString:@"Top"];
        NSDictionary *attributes = nil;
        if (caption) {
            attributes = font_attributes(heavy(pt), ns_color(color), NSTextAlignmentCenter);
            bar = ceil(text_size(text, attributes, w - 2 * margin).height + 2 * margin);
        }
        CGContextRef c = canvas(w, h + bar);
        if (!c) { *problem = @"There is not enough memory for a picture that large."; return nil; }
        CGContextDrawImage(c, CGRectMake(0, above ? 0 : bar, w, h), p->image);
        if (caption) {
            CGRect strip = CGRectMake(0, above ? h : 0, w, bar);
            fill_color(c, back);
            CGContextFillRect(c, strip);
            draw_text(c, text, attributes, CGRectInset(strip, margin, margin));
        } else if (meme) {
            meme_line(c, text, w, h, YES);
            meme_line(c, bottom, w, h, NO);
        } else {
            Rgba k = color;
            if (mark) k.a *= opacity / 100;
            NSMutableDictionary *at = [font_attributes(heavy(pt), ns_color(k), NSTextAlignmentLeft) mutableCopy];
            NSShadow *shadow = [NSShadow new];
            // Dark words get a light glow and light words a dark one, so they can be read on anything.
            shadow.shadowColor = [(lightness(color) > 0.5 ? NSColor.blackColor : NSColor.whiteColor) colorWithAlphaComponent:0.6 * k.a];
            shadow.shadowBlurRadius = pt * 0.12;
            at[NSShadowAttributeName] = shadow;
            NSSize box = text_size(text, at, w - 2 * margin);
            if ([position isEqualToString:@"Tiled"]) {
                box = text_size(text, at, 1e5);
                double reach = hypot(w, h), dx = box.width + pt * 3, dy = box.height + pt * 4;
                if (reach / dx * (reach / dy) > 5000) { *problem = @"Use larger text for a tiled watermark."; CGContextRelease(c); return nil; }
                CGContextSaveGState(c);
                CGContextTranslateCTM(c, w / 2, h / 2);
                CGContextRotateCTM(c, M_PI / 6);
                int row = 0;
                for (double y = -reach / 2; y < reach / 2; y += dy, row++) {
                    for (double x = -reach / 2 - (row % 2) * dx / 2; x < reach / 2; x += dx) draw_text(c, text, at, CGRectMake(x, y, box.width + 2, box.height));
                }
                CGContextRestoreGState(c);
            } else {
                BOOL left = [position hasSuffix:@"left"], right = [position hasSuffix:@"right"];
                BOOL top = [position hasPrefix:@"Top"], low = [position hasPrefix:@"Bottom"];
                NSMutableParagraphStyle *para = [NSMutableParagraphStyle new];
                para.alignment = left ? NSTextAlignmentLeft : right ? NSTextAlignmentRight : NSTextAlignmentCenter;
                at[NSParagraphStyleAttributeName] = para;
                double y = top ? h - margin - box.height : low ? margin : (h - box.height) / 2;
                draw_text(c, text, at, CGRectMake(margin, y, w - 2 * margin, box.height));
            }
        }
        CGImageRef out = finished(c);
        NSString *suffix = caption ? @"captioned" : meme ? @"meme" : mark ? @"watermarked" : @"text";
        NSString *made = save(out, keep_type(p, see_through(p)), 0.92, nil, folder_for(a, path), named(path, suffix), problem);
        CGImageRelease(out);
        return made ? @[made] : nil;
    });
}

#pragma mark - Joining and cutting

static NSDictionary *one_made(NSString *path, NSString *note) {
    NSMutableDictionary *r = reply();
    [r[@"files"] addObject:path];
    r[@"answer"] = @"1 file made";
    r[@"note"] = note ?: @"";
    return r;
}

// Reads all of them for a picture made from several. Those that cannot be read are counted in *note.
static NSArray<CbwImage *> *load_all(NSArray<NSString *> *files, size_t longest, NSString **note, NSString **why) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableArray *bad = [NSMutableArray array];
    double total = 0;
    for (NSString *path in files) {
        @autoreleasepool {
            NSString *problem = nil;
            CbwImage *p = load(path, longest, &problem);
            if (!p) { [bad addObject:about(path, problem)]; continue; }
            total += (double)CGImageGetWidth(p->image) * CGImageGetHeight(p->image);
            if (total > MOST_PIXELS) { *why = @"Those pictures are too large to put together. Use fewer, or make them smaller first."; return nil; }
            [out addObject:p];
        }
        cbw_kit_progress(0.8 * out.count / files.count);
    }
    if (!out.count) { *why = bad.firstObject ?: @"Choose at least one picture."; return nil; }
    *note = bad.count ? [NSString stringWithFormat:@"%lu could not be read and were left out. %@", (unsigned long)bad.count, bad.firstObject] : @"";
    return out;
}

// Lowercase letters, digits and dashes, for a CSS class name.
static NSString *css_name(NSString *text) {
    NSMutableString *name = [NSMutableString string];
    NSString *low = text.lowercaseString;
    for (NSUInteger k = 0; k < low.length; k++) {
        unichar c = [low characterAtIndex:k];
        [name appendFormat:@"%C", (unichar)((c < 128 && !isalnum(c) && c != '_') ? '-' : c)];
    }
    return name;
}

static NSDictionary *join(NSDictionary *a, NSString **why) {
    NSArray<NSString *> *files = paths_of(a, @"files");
    NSString *style = str(a, @"style"), *note = @"";
    if (files.count < 2) { *why = @"Choose at least two pictures."; return nil; }
    if (files.count > 500) { *why = @"Use 500 pictures at most."; return nil; }
    double gap = round(num(a, @"gap", 0));
    if (gap < 0 || gap > 500) { *why = @"Use a space from 0 to 500."; return nil; }
    Rgba back;
    if (!color_arg(a, @"background", @"white", &back, why)) return nil;
    NSString *folder = folder_for(a, files.firstObject);
    BOOL gif = [style isEqualToString:@"Animated GIF"], sheet = [style isEqualToString:@"Contact sheet"], sprite = [style isEqualToString:@"Sprite sheet"];
    double cell = 400;
    NSArray<CbwImage *> *all = load_all(files, gif ? 800 : sheet ? (size_t)cell : 0, &note, why);
    if (!all) return nil;
    NSUInteger n = all.count;

    if (gif) {
        double delay = num(a, @"delay", 0.5);
        if (delay < 0.02 || delay > 60) { *why = @"Show each picture for 0.02 to 60 seconds."; return nil; }
        size_t W = CGImageGetWidth(all[0]->image), H = CGImageGetHeight(all[0]->image);
        NSMutableData *data = [NSMutableData data];
        CGImageDestinationRef out = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("com.compuserve.gif"), n, NULL);
        CGImageDestinationSetProperties(out, (__bridge CFDictionaryRef)@{(id)kCGImagePropertyGIFDictionary: @{(id)kCGImagePropertyGIFLoopCount: @0}});
        NSDictionary *each_frame = @{(id)kCGImagePropertyGIFDictionary: @{(id)kCGImagePropertyGIFDelayTime: @(delay), (id)kCGImagePropertyGIFUnclampedDelayTime: @(delay)}};
        for (CbwImage *p in all) {
            @autoreleasepool {
                CGContextRef c = canvas(W, H);
                if (back.a > 0) { fill_color(c, back); CGContextFillRect(c, CGRectMake(0, 0, W, H)); }
                CGContextDrawImage(c, fitted(CGImageGetWidth(p->image), CGImageGetHeight(p->image), CGRectMake(0, 0, W, H)), p->image);
                CGImageRef image = finished(c);
                CGImageDestinationAddImage(out, image, (__bridge CFDictionaryRef)each_frame);
                CGImageRelease(image);
            }
        }
        bool ok = CGImageDestinationFinalize(out);
        CFRelease(out);
        if (!ok) { *why = @"The GIF could not be made."; return nil; }
        NSString *made = put(data, folder, named(files.firstObject, @"animation"), @"gif", why);
        return made ? one_made(made, note) : nil;
    }

    if (sprite) {
        size_t cw = 0, ch = 0;
        for (CbwImage *p in all) { cw = MAX(cw, CGImageGetWidth(p->image)); ch = MAX(ch, CGImageGetHeight(p->image)); }
        size_t columns = (size_t)ceil(sqrt((double)n)), rows = (n + columns - 1) / columns;
        size_t pad = (size_t)gap, W = columns * cw + (columns - 1) * pad, H = rows * ch + (rows - 1) * pad;
        CGContextRef c = canvas(W, H);
        if (!c) { *why = @"The sprite sheet would be too large. Use fewer or smaller pictures."; return nil; }
        NSMutableString *css = [NSMutableString stringWithString:@".sprite { background-image: url(sprites.png); background-repeat: no-repeat; display: inline-block; }\n"];
        NSMutableDictionary *json = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < n; i++) {
            CbwImage *p = all[i];
            size_t x = (i % columns) * (cw + pad), y = (i / columns) * (ch + pad), w = CGImageGetWidth(p->image), h = CGImageGetHeight(p->image);
            CGContextDrawImage(c, CGRectMake(x, H - y - h, w, h), p->image);
            NSString *name = css_name(stem(p->path)), *unique = name;
            for (int again = 2; json[unique]; again++) unique = [NSString stringWithFormat:@"%@-%d", name, again];
            [css appendFormat:@".sprite-%@ { width: %zupx; height: %zupx; background-position: %@ %@; }\n", unique, w, h,
                x ? [NSString stringWithFormat:@"-%zupx", x] : @"0", y ? [NSString stringWithFormat:@"-%zupx", y] : @"0"];
            json[unique] = @{@"x": @(x), @"y": @(y), @"width": @(w), @"height": @(h)};
        }
        CGImageRef image = finished(c);
        NSData *png = encode(image, @"public.png", 1, nil);
        CGImageRelease(image);
        NSString *temp = new_folder(folder, why);
        if (!temp) return nil;
        if (!put_in(png, temp, @"sprites.png", why) || !put_in([css dataUsingEncoding:NSUTF8StringEncoding], temp, @"sprites.css", why) ||
            !put_in([NSJSONSerialization dataWithJSONObject:json options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil], temp, @"sprites.json", why)) return nil;
        NSString *made = place_folder(temp, folder, @"sprites", why);
        return made ? one_made(made, note) : nil;
    }

    CGImageRef out = NULL;
    if (sheet) {
        size_t columns = (size_t)MAX(0, num(a, @"columns", 0));
        if (!columns) columns = (size_t)ceil(sqrt((double)n));
        columns = MIN(columns, n);
        size_t rows = (n + columns - 1) / columns;
        BOOL captions = yes(a, @"captions");
        double label = captions ? 30 : 0, space = MAX(12, gap);
        double W = columns * cell + (columns + 1) * space, H = rows * (cell + label) + (rows + 1) * space;
        CGContextRef c = canvas(W, H);
        if (!c) { *why = @"The sheet would be too large. Use fewer pictures."; return nil; }
        if (back.a > 0) { fill_color(c, back); CGContextFillRect(c, CGRectMake(0, 0, W, H)); }
        BOOL dark = back.a > 0 && lightness(back) < 0.5;
        NSMutableDictionary *at = [font_attributes([NSFont systemFontOfSize:15], dark ? NSColor.whiteColor : NSColor.blackColor, NSTextAlignmentCenter) mutableCopy];
        NSMutableParagraphStyle *para = [NSMutableParagraphStyle new];
        para.alignment = NSTextAlignmentCenter;
        para.lineBreakMode = NSLineBreakByTruncatingMiddle;
        at[NSParagraphStyleAttributeName] = para;
        for (NSUInteger i = 0; i < n; i++) {
            CbwImage *p = all[i];
            double x = space + (i % columns) * (cell + space), top = H - space - (i / columns) * (cell + label + space);
            CGRect box = CGRectMake(x, top - cell, cell, cell);
            double iw = CGImageGetWidth(p->image), ih = CGImageGetHeight(p->image);
            CGRect where = iw <= cell && ih <= cell ? CGRectMake(floor(CGRectGetMidX(box) - iw / 2), floor(CGRectGetMidY(box) - ih / 2), iw, ih) : fitted(iw, ih, box);
            CGContextDrawImage(c, where, p->image);
            if (captions) {
                [NSGraphicsContext saveGraphicsState];
                NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
                [p->path.lastPathComponent drawInRect:NSMakeRect(x, top - cell - label + 4, cell, 20) withAttributes:at];
                [NSGraphicsContext restoreGraphicsState];
            }
        }
        out = finished(c);
    } else {
        BOOL across = [style isEqualToString:@"Side by side"];
        // All take the height (or width) of the smallest, so none is blown up.
        double common = 1e9;
        for (CbwImage *p in all) common = MIN(common, across ? CGImageGetHeight(p->image) : CGImageGetWidth(p->image));
        double length = -gap;
        NSMutableArray<NSNumber *> *lengths = [NSMutableArray array];
        for (CbwImage *p in all) {
            double l = MAX(1, round(across ? CGImageGetWidth(p->image) * common / CGImageGetHeight(p->image) : CGImageGetHeight(p->image) * common / CGImageGetWidth(p->image)));
            [lengths addObject:@(l)];
            length += l + gap;
        }
        CGContextRef c = canvas(across ? length : common, across ? common : length);
        if (!c) { *why = @"The result would be too large. Use fewer or smaller pictures."; return nil; }
        if (back.a > 0) { fill_color(c, back); CGContextFillRect(c, CGRectMake(0, 0, CGBitmapContextGetWidth(c), CGBitmapContextGetHeight(c))); }
        double at = 0;
        for (NSUInteger i = 0; i < n; i++) {
            double l = lengths[i].doubleValue;
            CGContextDrawImage(c, across ? CGRectMake(at, 0, l, common) : CGRectMake(0, length - at - l, common, l), all[i]->image);
            at += l + gap;
        }
        out = finished(c);
    }
    NSString *type = back.a < 1 || [all[0]->type isEqualToString:@"public.png"] ? @"public.png" : @"public.jpeg";
    NSString *made = save(out, type, 0.92, nil, folder, named(files.firstObject, sheet ? @"sheet" : @"joined"), why);
    CGImageRelease(out);
    return made ? one_made(made, note) : nil;
}

static NSDictionary *split(NSDictionary *a, NSString **why) {
    double r_wanted = num(a, @"rows", 3), c_wanted = num(a, @"columns", 3);
    if (r_wanted != floor(r_wanted) || c_wanted != floor(c_wanted) || r_wanted < 1 || c_wanted < 1 || r_wanted > 20 || c_wanted > 20 || r_wanted * c_wanted < 2) {
        *why = @"Use 1 to 20 rows and columns, and at least two pieces.";
        return nil;
    }
    int rows = r_wanted, columns = c_wanted;
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = load(path, 0, problem);
        if (!p) return nil;
        size_t w = CGImageGetWidth(p->image), h = CGImageGetHeight(p->image);
        if (w < (size_t)columns || h < (size_t)rows) { *problem = @"It is too small to cut into that many pieces."; return nil; }
        NSString *folder = folder_for(a, path), *temp = new_folder(folder, problem);
        if (!temp) return nil;
        NSString *type = keep_type(p, NO);
        for (int r = 0; r < rows; r++) {
            for (int c = 0; c < columns; c++) {
                @autoreleasepool {
                    // Cuts fall on whole pixels, so no pixel is lost or repeated.
                    size_t x = w * c / columns, y = h * r / rows;
                    CGImageRef piece = CGImageCreateWithImageInRect(p->image, CGRectMake(x, y, w * (c + 1) / columns - x, h * (r + 1) / rows - y));
                    NSData *data = encode(piece, type, 0.95, nil);
                    CGImageRelease(piece);
                    NSString *name = [NSString stringWithFormat:@"%@-%d-%d.%@", stem(path), r + 1, c + 1, ending_of(type)];
                    if (!put_in(data, temp, name, problem)) return nil;
                }
            }
        }
        NSString *made = place_folder(temp, folder, named(path, @"pieces"), problem);
        return made ? @[made] : nil;
    });
}

// Each frame of an animation, or page of a TIFF, as its own PNG.
static NSDictionary *unpack(NSDictionary *a, NSString **why) {
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CGImageSourceRef source = NULL;
        CbwImage *p = peek(path, &source, problem);
        if (!p) return nil;
        if (p->count < 2) { CFRelease(source); *problem = @"has only one picture in it, so there is nothing to take apart"; return nil; }
        if (p->count > 2000 || (double)p->width * p->height > MOST_PIXELS / 2) { CFRelease(source); *problem = @"is too large to take apart"; return nil; }
        NSString *folder = folder_for(a, path), *temp = new_folder(folder, problem);
        BOOL ok = temp != nil;
        for (size_t i = 0; ok && i < p->count; i++) {
            @autoreleasepool {
                CGImageRef image = CGImageSourceCreateImageAtIndex(source, i, NULL);
                NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, i, NULL));
                if (image && [props[(id)kCGImagePropertyOrientation] intValue] > 1) {
                    CGImageRelease(image);
                    size_t side = MAX([props[(id)kCGImagePropertyPixelWidth] unsignedLongValue], [props[(id)kCGImagePropertyPixelHeight] unsignedLongValue]);
                    image = CGImageSourceCreateThumbnailAtIndex(source, i, (__bridge CFDictionaryRef)@{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                        (id)kCGImageSourceCreateThumbnailWithTransform: @YES, (id)kCGImageSourceThumbnailMaxPixelSize: @(side)});
                }
                NSData *data = encode(image, @"public.png", 1, nil);
                CGImageRelease(image);
                ok = put_in(data, temp, [NSString stringWithFormat:@"%@-%03zu.png", stem(path), i + 1], problem);
            }
        }
        CFRelease(source);
        if (!ok) return nil;
        NSString *made = place_folder(temp, folder, named(path, @"pictures"), problem);
        return made ? @[made] : nil;
    });
}

#pragma mark - Icons

static NSData *png_at(CGImageRef square, size_t side, BOOL opaque) {
    CGContextRef c = canvas(side, side);
    if (!c) return nil;
    CGRect all = CGRectMake(0, 0, side, side);
    if (opaque) { fill_color(c, (Rgba){1, 1, 1, 1}); CGContextFillRect(c, all); }
    CGContextDrawImage(c, all, square);
    CGImageRef image = finished(c);
    if (opaque) { // App icons for Apple devices must have no alpha channel
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef flat = CGBitmapContextCreate(NULL, side, side, 8, 0, srgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        CGColorSpaceRelease(srgb);
        CGContextDrawImage(flat, all, image);
        CGImageRelease(image);
        image = finished(flat);
    }
    NSData *data = encode(image, @"public.png", 1, nil);
    CGImageRelease(image);
    return data;
}

// A .ico is a small table followed by one PNG for each size.
static NSData *ico_of(CGImageRef square, NSArray<NSNumber *> *sides) {
    NSMutableData *head = [NSMutableData data], *body = [NSMutableData data];
    uint8_t start[6] = {0, 0, 1, 0, (uint8_t)sides.count, 0};
    [head appendBytes:start length:6];
    uint32_t offset = 6 + 16 * (uint32_t)sides.count;
    for (NSNumber *side in sides) {
        NSData *png = png_at(square, side.unsignedLongValue, NO);
        if (!png) return nil;
        // A side of 256 is written as 0.
        uint8_t entry[16] = {(uint8_t)(side.intValue & 255), (uint8_t)(side.intValue & 255), 0, 0, 1, 0, 32, 0};
        OSWriteLittleInt32(entry, 8, (uint32_t)png.length);
        OSWriteLittleInt32(entry, 12, offset + (uint32_t)body.length);
        [head appendBytes:entry length:16];
        [body appendData:png];
    }
    [head appendData:body];
    return head;
}

static NSData *json_data(id object) {
    return [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes error:nil];
}

// Makes the files for one kind of icon from a square master. Returns the file or folder made.
static NSString *icons_from(CGImageRef square, NSString *kind, NSString *folder, NSString *name, NSString **why) {
    if ([kind isEqualToString:@"ICO file"]) return put(ico_of(square, @[@16, @32, @48, @64, @128, @256]), folder, name, @"ico", why);
    if ([kind isEqualToString:@"Mac icon (.icns)"]) {
        NSMutableData *data = [NSMutableData data];
        NSArray *sides = @[@16, @32, @64, @128, @256, @512, @1024];
        CGImageDestinationRef out = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("com.apple.icns"), sides.count, NULL);
        for (NSNumber *side in sides) {
            CGContextRef c = canvas(side.unsignedLongValue, side.unsignedLongValue);
            CGContextDrawImage(c, CGRectMake(0, 0, side.intValue, side.intValue), square);
            CGImageRef image = finished(c);
            CGImageDestinationAddImage(out, image, NULL);
            CGImageRelease(image);
        }
        bool ok = CGImageDestinationFinalize(out);
        CFRelease(out);
        if (!ok) { *why = @"The icon could not be made."; return nil; }
        return put(data, folder, name, @"icns", why);
    }
    NSString *temp = new_folder(folder, why);
    if (!temp) return nil;
    BOOL ok = YES;
    if ([kind isEqualToString:@"Website icons"]) {
        ok = put_in(ico_of(square, @[@16, @32, @48]), temp, @"favicon.ico", why)
          && put_in(png_at(square, 16, NO), temp, @"favicon-16x16.png", why)
          && put_in(png_at(square, 32, NO), temp, @"favicon-32x32.png", why)
          && put_in(png_at(square, 180, YES), temp, @"apple-touch-icon.png", why)
          && put_in(png_at(square, 192, NO), temp, @"icon-192.png", why)
          && put_in(png_at(square, 512, NO), temp, @"icon-512.png", why);
        NSDictionary *manifest = @{@"icons": @[@{@"src": @"icon-192.png", @"sizes": @"192x192", @"type": @"image/png"},
                                               @{@"src": @"icon-512.png", @"sizes": @"512x512", @"type": @"image/png"}]};
        NSString *head = @"<link rel=\"icon\" href=\"/favicon.ico\" sizes=\"48x48\">\n<link rel=\"icon\" type=\"image/png\" sizes=\"32x32\" href=\"/favicon-32x32.png\">\n"
                          "<link rel=\"apple-touch-icon\" href=\"/apple-touch-icon.png\">\n<link rel=\"manifest\" href=\"/site.webmanifest\">\n";
        ok = ok && put_in(json_data(manifest), temp, @"site.webmanifest", why) && put_in([head dataUsingEncoding:NSUTF8StringEncoding], temp, @"add-to-head.html", why);
        name = [name stringByAppendingString:@"-web-icons"];
    } else {
        NSArray *androids = @[@[@"mdpi", @48], @[@"hdpi", @72], @[@"xhdpi", @96], @[@"xxhdpi", @144], @[@"xxxhdpi", @192]];
        for (NSArray *d in androids) ok = ok && put_in(png_at(square, [d[1] unsignedLongValue], NO), temp, [NSString stringWithFormat:@"android/mipmap-%@/ic_launcher.png", d[0]], why);
        ok = ok && put_in(png_at(square, 512, NO), temp, @"android/play-store-512.png", why);
        ok = ok && put_in(png_at(square, 1024, YES), temp, @"ios/AppIcon.appiconset/AppIcon-1024.png", why);
        NSDictionary *contents = @{@"images": @[@{@"filename": @"AppIcon-1024.png", @"idiom": @"universal", @"platform": @"ios", @"size": @"1024x1024"}],
                                   @"info": @{@"author": @"xcode", @"version": @1}};
        ok = ok && put_in(json_data(contents), temp, @"ios/AppIcon.appiconset/Contents.json", why);
        name = [name stringByAppendingString:@"-app-icons"];
    }
    return ok ? place_folder(temp, folder, name, why) : nil;
}

static NSDictionary *icons(NSDictionary *a, NSString **why) {
    NSString *kind = str(a, @"kind");
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CGImageRef source = NULL;
        if ([path.pathExtension.lowercaseString isEqualToString:@"svg"]) {
            NSImage *svg = [[NSImage alloc] initWithContentsOfFile:path];
            if (svg.size.width > 0 && svg.size.height > 0) {
                double s = 1024 / MAX(svg.size.width, svg.size.height);
                NSRect r = NSMakeRect(0, 0, svg.size.width * s, svg.size.height * s);
                source = CGImageRetain([svg CGImageForProposedRect:&r context:nil hints:nil]);
            }
            if (!source) { *problem = @"could not be drawn as a picture"; return nil; }
        } else {
            CbwImage *p = load(path, 1024, problem);
            if (!p) return nil;
            source = CGImageRetain(p->image);
        }
        // Fit inside a square, leaving the sides see-through.
        double side = MAX(CGImageGetWidth(source), CGImageGetHeight(source));
        CGContextRef c = canvas(side, side);
        if (!c) { CGImageRelease(source); *problem = @"There is not enough memory."; return nil; }
        CGContextDrawImage(c, fitted(CGImageGetWidth(source), CGImageGetHeight(source), CGRectMake(0, 0, side, side)), source);
        CGImageRelease(source);
        CGImageRef square = finished(c);
        NSString *made = icons_from(square, kind, folder_for(a, path), stem(path), problem);
        CGImageRelease(square);
        return made ? @[made] : nil;
    });
}

static NSDictionary *letter(NSDictionary *a, NSString **why) {
    NSString *text = [str(a, @"text") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSUInteger letters = 0;
    for (NSUInteger i = 0; i < text.length && letters <= 3; letters++) i = NSMaxRange([text rangeOfComposedCharacterSequenceAtIndex:i]);
    if (!letters || letters > 3) { *why = @"Type one to three letters, or one emoji."; return nil; }
    Rgba back, color;
    if (!color_arg(a, @"background", @"#4263eb", &back, why) || !color_arg(a, @"color", @"white", &color, why)) return nil;
    CGContextRef c = canvas(1024, 1024);
    NSString *shape = str(a, @"shape");
    if (back.a > 0) {
        fill_color(c, back);
        if ([shape isEqualToString:@"Circle"]) CGContextFillEllipseInRect(c, CGRectMake(0, 0, 1024, 1024));
        else { rounded_path(c, CGRectMake(0, 0, 1024, 1024), [shape isEqualToString:@"Square"] ? 0 : 220); CGContextFillPath(c); }
    }
    double size = 700;
    NSDictionary *at = nil;
    NSSize box;
    for (;; size *= 0.92) {
        at = font_attributes(heavy(size), ns_color(color), NSTextAlignmentCenter);
        box = [text sizeWithAttributes:at];
        if (box.width <= 820 || size < 20) break;
    }
    // Center the letters themselves, not the line with its room for tails.
    NSFont *font = at[NSFontAttributeName];
    double y = [text canBeConvertedToEncoding:NSASCIIStringEncoding] ? (1024 - font.capHeight) / 2 + font.descender : (1024 - box.height) / 2;
    draw_text(c, text, at, CGRectMake(0, y, 1024, ceil(box.height)));
    CGImageRef square = finished(c);
    NSString *made = icons_from(square, str(a, @"kind"), downloads(a), @"letter-icon", why);
    CGImageRelease(square);
    return made ? one_made(made, @"") : nil;
}

#pragma mark - Looking inside

static uint64_t gcd(uint64_t a, uint64_t b) { while (b) { uint64_t t = a % b; a = b; b = t; } return a ? a : 1; }

static NSString *aspect(size_t w, size_t h) {
    uint64_t g = gcd(w, h), x = w / g, y = h / g;
    if (x <= 64 && y <= 64) return [NSString stringWithFormat:@"%llu:%llu", x, y];
    return [NSString stringWithFormat:@"%.2f:1", (double)w / h];
}

static NSString *gps_number(NSDictionary *gps, CFStringRef key, CFStringRef ref, NSString *negative) {
    NSNumber *v = gps[(__bridge NSString *)key];
    if (!v) return nil;
    double d = [gps[(__bridge NSString *)ref] isEqual:negative] ? -v.doubleValue : v.doubleValue;
    return [NSString stringWithFormat:@"%.6f", d];
}

static void detail(NSMutableDictionary *r, NSString *label, id value) {
    if ([value isKindOfClass:NSArray.class]) value = [value componentsJoinedByString:@", "];
    NSString *s = value ? [NSString stringWithFormat:@"%@", value] : @"";
    if (s.length) add_row(r, label, s);
}

static NSDictionary *info(NSDictionary *a, NSString **why) {
    NSString *path = str(a, @"file"), *what = str(a, @"what"), *problem = nil;
    CbwImage *p = peek(path, NULL, &problem);
    if (!p) { *why = about(path, problem); return nil; }
    NSMutableDictionary *r = reply();
    NSDictionary *props = p->properties, *exif = props[(id)kCGImagePropertyExifDictionary], *tiff = props[(id)kCGImagePropertyTIFFDictionary],
                 *gps = props[(id)kCGImagePropertyGPSDictionary], *aux = props[(id)kCGImagePropertyExifAuxDictionary],
                 *iptc = props[(id)kCGImagePropertyIPTCDictionary];
    BOOL all = !what.length || [what isEqualToString:@"Everything"];
    if (all || [what isEqualToString:@"Size"]) {
        detail(r, @"Size", [NSString stringWithFormat:@"%zu × %zu pixels", p->width, p->height]);
        detail(r, @"Shape", aspect(p->width, p->height));
        detail(r, @"Megapixels", [NSString stringWithFormat:@"%.2f", p->width * p->height / 1e6]);
        detail(r, @"File size", kilobytes(size_of(path)));
        detail(r, @"Type", ending_of(p->type).uppercaseString ?: p->type);
        detail(r, @"Dots per inch", props[(id)kCGImagePropertyDPIWidth]);
        detail(r, @"Color profile", props[(id)kCGImagePropertyProfileName]);
        detail(r, @"See-through parts", [props[(id)kCGImagePropertyHasAlpha] boolValue] ? @"Yes" : @"No");
        if (p->count > 1) detail(r, several(p) ? @"Frames or pages" : @"Pictures inside", @(p->count));
    }
    if (all || [what isEqualToString:@"Camera and date"]) {
        NSString *make = tiff[(id)kCGImagePropertyTIFFMake], *model = tiff[(id)kCGImagePropertyTIFFModel];
        detail(r, @"Camera", make && model ? [model hasPrefix:make] ? model : [NSString stringWithFormat:@"%@ %@", make, model] : model ?: make);
        detail(r, @"Lens", exif[(id)kCGImagePropertyExifLensModel] ?: aux[(id)kCGImagePropertyExifAuxLensModel]);
        detail(r, @"Taken", exif[(id)kCGImagePropertyExifDateTimeOriginal] ?: tiff[(id)kCGImagePropertyTIFFDateTime]);
        NSNumber *time = exif[(id)kCGImagePropertyExifExposureTime];
        if (time.doubleValue > 0) detail(r, @"Shutter", time.doubleValue < 1 ? [NSString stringWithFormat:@"1/%.0f s", 1 / time.doubleValue] : [NSString stringWithFormat:@"%@ s", time]);
        NSNumber *f = exif[(id)kCGImagePropertyExifFNumber], *mm = exif[(id)kCGImagePropertyExifFocalLength];
        if (f) detail(r, @"Aperture", [NSString stringWithFormat:@"f/%g", f.doubleValue]);
        detail(r, @"ISO", exif[(id)kCGImagePropertyExifISOSpeedRatings]);
        if (mm) detail(r, @"Focal length", [NSString stringWithFormat:@"%g mm", mm.doubleValue]);
        detail(r, @"Software", tiff[(id)kCGImagePropertyTIFFSoftware]);
        detail(r, @"Camera serial number", exif[(id)kCGImagePropertyExifBodySerialNumber]);
        detail(r, @"Camera owner", exif[(id)kCGImagePropertyExifCameraOwnerName]);
        detail(r, @"Made by", tiff[(id)kCGImagePropertyTIFFArtist] ?: iptc[(id)kCGImagePropertyIPTCByline]);
        detail(r, @"Copyright", tiff[(id)kCGImagePropertyTIFFCopyright] ?: iptc[(id)kCGImagePropertyIPTCCopyrightNotice]);
        detail(r, @"Description", tiff[(id)kCGImagePropertyTIFFImageDescription]);
        detail(r, @"Comment", exif[(id)kCGImagePropertyExifUserComment]);
    }
    NSString *lat = gps_number(gps, kCGImagePropertyGPSLatitude, kCGImagePropertyGPSLatitudeRef, @"S");
    NSString *lon = gps_number(gps, kCGImagePropertyGPSLongitude, kCGImagePropertyGPSLongitudeRef, @"W");
    if ((all || [what isEqualToString:@"Place"]) && lat && lon) {
        detail(r, @"Latitude", lat);
        detail(r, @"Longitude", lon);
        detail(r, @"Height above sea (m)", gps[(id)kCGImagePropertyGPSAltitude]);
        r[@"note"] = @"Anyone you send this file to can see where it was taken. \"Remove photo details\" takes that out.";
    }
    if ([what isEqualToString:@"Size"]) r[@"answer"] = [NSString stringWithFormat:@"%zu × %zu", p->width, p->height];
    else if ([what isEqualToString:@"Place"]) r[@"answer"] = lat && lon ? [NSString stringWithFormat:@"%@, %@", lat, lon] : @"No location saved";
    else if ([what isEqualToString:@"Camera and date"] && ![r[@"rows"] count]) r[@"answer"] = @"No camera details saved";
    return r;
}

#pragma mark - Removing private details

// A TIFF header holding only the orientation.
static NSData *orientation_tiff(int o) {
    uint8_t t[26] = {'M', 'M', 0, 42, 0, 0, 0, 8, 0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, (uint8_t)o, 0, 0, 0, 0, 0, 0};
    return [NSData dataWithBytes:t length:sizeof t];
}

// The JPEG with its picture data untouched and everything that says something about you left out,
// including anything stuck on after the end of the picture.
static NSData *clean_jpeg(NSData *in, int orientation) {
    const uint8_t *b = in.bytes;
    size_t n = in.length, at = 2;
    if (n < 4 || b[0] != 0xff || b[1] != 0xd8) return nil;
    NSMutableData *out = [NSMutableData dataWithBytes:b length:2];
    BOOL wrote_orientation = orientation <= 1;
    while (at + 2 <= n) {
        if (b[at] != 0xff) return nil;
        uint8_t m = b[at + 1];
        if (m == 0xff) { at++; continue; }
        if (m == 0xd9) { [out appendBytes:b + at length:2]; return out; }
        if (at + 4 > n) return nil;
        size_t len = (size_t)b[at + 2] << 8 | b[at + 3];
        if (len < 2 || at + 2 + len > n) return nil;
        const uint8_t *body = b + at + 4;
        BOOL keep = YES;
        // Comments and application notes go, except the color profile and Adobe's color note.
        if (m == 0xfe || (m >= 0xe1 && m <= 0xef && m != 0xee)) keep = m == 0xe2 && len >= 14 && !memcmp(body, "ICC_PROFILE", 12);
        if (m == 0xe0) keep = len >= 7 && !memcmp(body, "JFIF", 5); // Not the thumbnail of JFXX
        if (!wrote_orientation && m != 0xe0) {
            NSData *tiff = orientation_tiff(orientation);
            uint8_t head[10] = {0xff, 0xe1, 0, (uint8_t)(tiff.length + 8), 'E', 'x', 'i', 'f', 0, 0};
            [out appendBytes:head length:10];
            [out appendData:tiff];
            wrote_orientation = YES;
        }
        if (keep) [out appendBytes:b + at length:len + 2];
        at += len + 2;
        if (m != 0xda) continue;
        // Picture data runs to the next marker that is not a stuffed byte or a restart.
        size_t end = at;
        while (end + 1 < n && !(b[end] == 0xff && b[end + 1] != 0 && b[end + 1] != 0xff && !(b[end + 1] >= 0xd0 && b[end + 1] <= 0xd7))) end++;
        if (end + 1 >= n) return nil;
        [out appendBytes:b + at length:end - at];
        at = end;
    }
    return nil;
}

static uint32_t crc(const uint8_t *p, size_t n) {
    uint32_t c = 0xffffffffu;
    for (size_t i = 0; i < n; i++) {
        c ^= p[i];
        for (int k = 0; k < 8; k++) c = c >> 1 ^ (0xedb88320u & -(c & 1));
    }
    return c ^ 0xffffffffu;
}

static NSData *clean_png(NSData *in, int orientation) {
    const uint8_t *b = in.bytes;
    size_t n = in.length;
    if (n < 8 || memcmp(b, "\x89PNG\r\n\x1a\n", 8)) return nil;
    NSMutableData *out = [NSMutableData dataWithBytes:b length:8];
    for (size_t at = 8; at + 12 <= n;) {
        uint64_t len = OSReadBigInt32(b, at);
        if (len + 12 > n - at) return nil;
        const char *type = (const char *)b + at + 4;
        BOOL drop = !memcmp(type, "eXIf", 4) || !memcmp(type, "tEXt", 4) || !memcmp(type, "zTXt", 4) || !memcmp(type, "iTXt", 4) || !memcmp(type, "tIME", 4);
        if (!drop) [out appendBytes:b + at length:len + 12];
        if (!memcmp(type, "IHDR", 4) && orientation > 1) {
            NSMutableData *chunk = [NSMutableData dataWithBytes:"eXIf" length:4];
            [chunk appendData:orientation_tiff(orientation)];
            uint32_t size = OSSwapHostToBigInt32((uint32_t)chunk.length - 4), sum = OSSwapHostToBigInt32(crc(chunk.bytes, chunk.length));
            [out appendBytes:&size length:4];
            [out appendData:chunk];
            [out appendBytes:&sum length:4];
        }
        if (!memcmp(type, "IEND", 4)) return out;
        at += len + 12;
    }
    return nil;
}

static NSData *clean_webp(NSData *in, int orientation) {
    const uint8_t *b = in.bytes;
    size_t n = in.length;
    if (n < 20 || memcmp(b, "RIFF", 4) || memcmp(b + 8, "WEBP", 4)) return nil;
    NSMutableData *out = [NSMutableData dataWithBytes:b length:12];
    for (size_t at = 12; at + 8 <= n;) {
        uint32_t len = OSReadLittleInt32(b, at + 4);
        if (8 + (size_t)len > n - at) return nil;
        size_t whole = MIN(8 + (size_t)len + (len & 1), n - at);
        if (memcmp(b + at, "EXIF", 4) && memcmp(b + at, "XMP ", 4)) {
            NSUInteger start = out.length;
            [out appendBytes:b + at length:whole];
            if (!memcmp(b + at, "VP8X", 4) && len >= 1) {
                uint8_t *flags = (uint8_t *)out.mutableBytes + start + 8;
                *flags &= ~(0x08 | 0x04);
                if (orientation > 1) *flags |= 0x08;
            }
        }
        at += whole;
    }
    if (orientation > 1) {
        NSData *tiff = orientation_tiff(orientation);
        uint32_t len = (uint32_t)tiff.length;
        [out appendBytes:"EXIF" length:4];
        [out appendBytes:&len length:4];
        [out appendData:tiff];
    }
    OSWriteLittleInt32(out.mutableBytes, 4, (uint32_t)out.length - 8);
    return out;
}

static NSDictionary *strip(NSDictionary *a, NSString **why) {
    __block BOOL rewritten = NO;
    NSMutableDictionary *out = each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = peek(path, NULL, problem);
        if (!p) return nil;
        int orientation = [p->properties[(id)kCGImagePropertyOrientation] intValue];
        NSData *original = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
        NSData *data = [p->type isEqualToString:@"public.jpeg"] ? clean_jpeg(original, orientation)
                     : [p->type isEqualToString:@"public.png"] && p->count == 1 ? clean_png(original, orientation)
                     : [p->type isEqualToString:@"org.webmproject.webp"] && p->count == 1 ? clean_webp(original, orientation) : nil;
        NSString *ending = path.pathExtension;
        if (!data) {
            CbwImage *decoded = load(path, 0, problem);
            if (!decoded) return nil;
            if ([p->type isEqualToString:@"org.webmproject.webp"]) { *problem = @"is a WebP file that could not be taken apart"; return nil; }
            NSString *type = keep_type(decoded, NO);
            data = encode(decoded->image, type, 0.95, nil);
            if (!data) { *problem = @"A clean copy could not be made."; return nil; }
            if (![type isEqualToString:p->type]) ending = ending_of(type);
            rewritten = YES;
        }
        NSString *made = put(data, folder_for(a, path), named(path, @"clean"), ending, problem);
        return made ? @[made] : nil;
    });
    if (out) add_note(out, rewritten ? @"JPG, PNG and WebP keep their exact picture. Other types were saved again at high quality."
                                     : @"The picture itself is exactly the same; only the hidden details are gone.");
    return out;
}

#pragma mark - Colors, text and codes from a picture

static NSDictionary *palette(NSDictionary *a, NSString **why) {
    int count = (int)num(a, @"count", 6);
    if (count < 1 || count > 16) { *why = @"Ask for 1 to 16 colors."; return nil; }
    NSString *path = str(a, @"file"), *problem = nil;
    CbwImage *p = load(path, 200, &problem);
    if (!p) { *why = about(path, problem); return nil; }
    Pixels px = pixels_of(p->image);
    if (!px.b) { *why = @"There is not enough memory."; return nil; }
    // Median cut: keep splitting the box of colors that spreads the most.
    NSMutableData *store = [NSMutableData dataWithLength:px.w * px.h * 3];
    uint8_t *c = store.mutableBytes;
    size_t n = 0;
    for (size_t i = 0; i < px.w * px.h; i++) if (px.b[i * 4 + 3] >= 128) { memcpy(c + n * 3, px.b + i * 4, 3); n++; }
    free(px.b);
    if (!n) { *why = @"That picture is completely see-through, so it has no colors."; return nil; }
    size_t from[16] = {0}, to[16] = {n};
    int boxes = 1;
    while (boxes < count) {
        int best = -1, channel = 0;
        double most = 0;
        for (int b = 0; b < boxes; b++) {
            for (int k = 0; k < 3; k++) {
                double sum = 0, squares = 0;
                for (size_t i = from[b]; i < to[b]; i++) { double v = c[i * 3 + k]; sum += v; squares += v * v; }
                double spread = squares - sum * sum / (to[b] - from[b]);
                if (spread > most + 0.5) { most = spread; best = b; channel = k; }
            }
        }
        if (best < 0) break;
        size_t start = from[best];
        double mean = 0;
        for (size_t i = start; i < to[best]; i++) mean += c[i * 3 + channel];
        mean /= to[best] - start;
        size_t low = start;
        for (size_t i = start; i < to[best]; i++) {
            if (c[i * 3 + channel] > mean) continue;
            uint8_t t[3];
            memcpy(t, c + i * 3, 3); memcpy(c + i * 3, c + low * 3, 3); memcpy(c + low * 3, t, 3);
            low++;
        }
        from[boxes] = low;
        to[boxes] = to[best];
        to[best] = low;
        boxes++;
    }
    NSMutableArray *found = [NSMutableArray array];
    for (int b = 0; b < boxes; b++) {
        double sum[3] = {0, 0, 0};
        for (size_t i = from[b]; i < to[b]; i++) for (int k = 0; k < 3; k++) sum[k] += c[i * 3 + k];
        size_t len = to[b] - from[b];
        NSString *hex = [NSString stringWithFormat:@"#%02x%02x%02x", clamp8(sum[0] / len), clamp8(sum[1] / len), clamp8(sum[2] / len)];
        [found addObject:@[@(len), hex]];
    }
    [found sortUsingComparator:^NSComparisonResult(NSArray *x, NSArray *y) {
        NSComparisonResult by = [y[0] compare:x[0]];
        return by ?: [x[1] compare:y[1]];
    }];
    NSMutableDictionary *r = reply();
    NSMutableString *css = [NSMutableString stringWithString:@":root {\n"];
    for (NSUInteger i = 0; i < found.count; i++) {
        [r[@"colors"] addObject:found[i][1]];
        add_row(r, found[i][1], [NSString stringWithFormat:@"%.0f%%", 100.0 * [found[i][0] doubleValue] / n]);
        [css appendFormat:@"  --color-%lu: %@;\n", (unsigned long)i + 1, found[i][1]];
    }
    [css appendString:@"}"];
    r[@"text"] = css;
    return r;
}

static NSDictionary *base64(NSDictionary *a, NSString **why) {
    NSString *path = str(a, @"file"), *problem = nil;
    BOOL svg = [path.pathExtension.lowercaseString isEqualToString:@"svg"];
    CbwImage *p = svg ? nil : peek(path, NULL, &problem);
    if (!p && !svg) { *why = about(path, problem); return nil; }
    if (size_of(path) > 8000000) { *why = @"That picture is over 8 MB, too large to put into text. Make it smaller first."; return nil; }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) { *why = @"That file is empty or could not be read."; return nil; }
    NSDictionary *mimes = @{@"public.jpeg": @"image/jpeg", @"public.png": @"image/png", @"com.compuserve.gif": @"image/gif",
                            @"org.webmproject.webp": @"image/webp", @"public.avif": @"image/avif", @"public.heic": @"image/heic",
                            @"public.tiff": @"image/tiff", @"com.microsoft.bmp": @"image/bmp", @"com.microsoft.ico": @"image/x-icon"};
    NSString *mime = svg ? @"image/svg+xml" : mimes[p->type] ?: @"application/octet-stream";
    NSString *uri = [NSString stringWithFormat:@"data:%@;base64,%@", mime, [data base64EncodedStringWithOptions:0]];
    NSMutableDictionary *r = reply();
    NSString *form = str(a, @"form");
    r[@"text"] = [form isEqualToString:@"HTML tag"] ? [NSString stringWithFormat:@"<img src=\"%@\" alt=\"\">", uri]
               : [form isEqualToString:@"CSS"] ? [NSString stringWithFormat:@"background-image: url(\"%@\");", uri] : uri;
    return r;
}

static NSDictionary *ascii(NSDictionary *a, NSString **why) {
    int columns = (int)num(a, @"width", 80);
    if (columns < 8 || columns > 400) { *why = @"Use a width from 8 to 400 letters."; return nil; }
    NSString *path = str(a, @"file"), *problem = nil, *style = str(a, @"style");
    CbwImage *p = load(path, 1600, &problem);
    if (!p) { *why = about(path, problem); return nil; }
    // Letters are about twice as tall as they are wide.
    int rows = MAX(1, (int)round((double)CGImageGetHeight(p->image) / CGImageGetWidth(p->image) * columns / 2));
    if (rows > 1000) { *why = @"That picture is too tall for this width."; return nil; }
    BOOL html = [style isEqualToString:@"Colored web page"], dark = yes(a, @"dark");
    CGContextRef c = canvas(columns, rows);
    fill_color(c, dark ? (Rgba){0, 0, 0, 1} : (Rgba){1, 1, 1, 1});
    CGContextFillRect(c, CGRectMake(0, 0, columns, rows));
    CGContextDrawImage(c, CGRectMake(0, 0, columns, rows), p->image);
    CGImageRef small = finished(c);
    Pixels px = pixels_of(small);
    CGImageRelease(small);
    if (!px.b) { *why = @"There is not enough memory."; return nil; }
    NSArray<NSString *> *ramp = [style isEqualToString:@"Blocks"] ? @[@" ", @"░", @"▒", @"▓", @"█"]
                              : @[@" ", @".", @":", @"-", @"=", @"+", @"*", @"#", @"%", @"@"];
    NSMutableString *art = [NSMutableString string];
    if (html) [art appendFormat:@"<pre style=\"font: 8px/8px monospace; background: %@\">\n", dark ? @"#000" : @"#fff"];
    for (int y = 0; y < rows; y++) {
        for (int x = 0; x < columns; x++) {
            const uint8_t *v = px.b + (y * columns + x) * 4;
            double ink = luma(v) / 255;
            if (!dark) ink = 1 - ink;
            NSString *mark = ramp[MIN(ramp.count - 1, (NSUInteger)(ink * ramp.count))];
            if (html) [art appendFormat:@"<span style=\"color:#%02x%02x%02x\">%@</span>", v[0], v[1], v[2], mark];
            else [art appendString:mark];
        }
        [art appendString:@"\n"];
    }
    free(px.b);
    if (html) [art appendString:@"</pre>"];
    NSMutableDictionary *r = reply();
    r[@"text"] = art;
    return r;
}

static NSDictionary *read_codes(NSDictionary *a, NSString **why) {
    NSString *path = str(a, @"file"), *problem = nil;
    CbwImage *p = load(path, 3000, &problem);
    if (!p) { *why = about(path, problem); return nil; }
    VNDetectBarcodesRequest *request = [VNDetectBarcodesRequest new];
    NSError *error = nil;
    if (![[[VNImageRequestHandler alloc] initWithCGImage:p->image options:@{}] performRequests:@[request] error:&error]) {
        *why = @"This Mac could not look for codes in that picture.";
        return nil;
    }
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    for (VNBarcodeObservation *code in request.results) {
        if (code.payloadStringValue && ![found containsObject:code.payloadStringValue]) [found addObject:code.payloadStringValue];
    }
    if (!found.count) { *why = @"No QR code or barcode was found. Try a sharper picture with the whole code in it."; return nil; }
    NSMutableDictionary *r = reply();
    r[@"answer"] = found.count == 1 ? @"1 code found" : [NSString stringWithFormat:@"%lu codes found", (unsigned long)found.count];
    r[@"text"] = [found componentsJoinedByString:@"\n"];
    r[@"note"] = @"Only open a link from a code if you trust where the code came from.";
    return r;
}

// Blurs or pixelates an oval around each place a face was found. The places are fractions of the
// picture, counted from its bottom left corner.
static CGImageRef hidden_at(CGImageRef image, NSArray<NSValue *> *places, BOOL blocks) CF_RETURNS_RETAINED {
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    CGColorSpaceRef space = space_for(image);
    CGContextRef c = canvas_in(w, h, space);
    CGColorSpaceRelease(space);
    if (!c) return NULL;
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
    CIImage *whole = [CIImage imageWithCGImage:image];
    for (NSValue *place in places) {
        @autoreleasepool {
            NSRect found = place.rectValue;
            CGRect r = CGRectMake(found.origin.x * w, found.origin.y * h, found.size.width * w, found.size.height * h);
            r = CGRectInset(r, -r.size.width * 0.2, -r.size.height * 0.25);
            CGRect area = CGRectIntersection(CGRectIntegral(r), CGRectMake(0, 0, w, h));
            CIImage *soft = blocks
                ? [[whole imageByClampingToExtent] imageByApplyingFilter:@"CIPixellate" withInputParameters:@{@"inputScale": @(MAX(4, r.size.width / 8)), @"inputCenter": [CIVector vectorWithX:area.origin.x Y:area.origin.y]}]
                : [[whole imageByClampingToExtent] imageByApplyingGaussianBlurWithSigma:MAX(6, r.size.width / 7)];
            CGImageRef patch = rendered(soft, area);
            if (!patch) { CGContextRelease(c); return NULL; } // Never hand back a face left showing
            CGContextSaveGState(c);
            CGContextAddEllipseInRect(c, r);
            CGContextClip(c);
            CGContextDrawImage(c, area, patch);
            CGContextRestoreGState(c);
            CGImageRelease(patch);
        }
    }
    return finished(c);
}

static NSDictionary *faces(NSDictionary *a, NSString **why) {
    BOOL blocks = [str(a, @"how") isEqualToString:@"Pixelate"];
    __block NSUInteger total = 0;
    NSMutableDictionary *out = each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = load(path, 0, problem);
        if (!p) return nil;
        VNDetectFaceRectanglesRequest *request = [VNDetectFaceRectanglesRequest new];
        NSError *error = nil;
        if (![[[VNImageRequestHandler alloc] initWithCGImage:p->image options:@{}] performRequests:@[request] error:&error]) {
            *problem = @"This Mac could not look for faces.";
            return nil;
        }
        if (!request.results.count) { *problem = @"No face was found, so no copy was made."; return nil; }
        NSMutableArray<NSValue *> *places = [NSMutableArray array];
        for (VNFaceObservation *face in request.results) [places addObject:[NSValue valueWithRect:face.boundingBox]];
        total += places.count;
        CGImageRef image = hidden_at(p->image, places, blocks);
        // Keeping the old details would also keep the old thumbnail, faces and all.
        NSString *made = save(image, keep_type(p, NO), 0.92, nil, folder_for(a, path), named(path, @"faces-hidden"), problem);
        CGImageRelease(image);
        return made ? @[made] : nil;
    });
    if (out) {
        out[@"answer"] = total == 1 ? @"1 face hidden" : [NSString stringWithFormat:@"%lu faces hidden", (unsigned long)total];
        add_note(out, @"Look before you share: a face that is small or turned away can be missed.");
    }
    return out;
}

#pragma mark - See-through backgrounds

static double distance(const uint8_t *p, const uint8_t *q) {
    double r = p[0] - q[0], g = p[1] - q[1], b = p[2] - q[2];
    return sqrt((r * r + g * g + b * b) / 3);
}

// Clears pixels close to `key` that can be reached from the edges, so that the same color inside
// the subject stays.
static BOOL clear_from_edges(Pixels p, const uint8_t *key, double tolerance) {
    size_t n = p.w * p.h, top = 0;
    uint8_t *seen = calloc(n, 1);
    uint32_t *stack = malloc(n * sizeof *stack);
    if (!seen || !stack) { free(seen); free(stack); return NO; }
#define TRY(i) do { size_t at_ = (i); if (!seen[at_]) { seen[at_] = 1; if (p.b[at_ * 4 + 3] == 0 || distance(p.b + at_ * 4, key) <= tolerance) stack[top++] = (uint32_t)at_; } } while (0)
    for (size_t x = 0; x < p.w; x++) { TRY(x); TRY((p.h - 1) * p.w + x); }
    for (size_t y = 0; y < p.h; y++) { TRY(y * p.w); TRY(y * p.w + p.w - 1); }
    while (top) {
        size_t i = stack[--top], x = i % p.w, y = i / p.w;
        p.b[i * 4 + 3] = 0;
        if (x) TRY(i - 1);
        if (x + 1 < p.w) TRY(i + 1);
        if (y) TRY(i - p.w);
        if (y + 1 < p.h) TRY(i + p.w);
    }
#undef TRY
    free(seen);
    free(stack);
    return YES;
}

static NSDictionary *transparent(NSDictionary *a, NSString **why) {
    NSString *kind = str(a, @"kind");
    double tolerance = num(a, @"tolerance", 12);
    if (tolerance < 0 || tolerance > 100) { *why = @"Use a tolerance from 0 to 100."; return nil; }
    Rgba k = {1, 1, 1, 1};
    if ([kind isEqualToString:@"One color everywhere"] && !color_arg(a, @"color", @"white", &k, why)) return nil;
    return each(a, why, ^NSArray *(NSString *path, NSString **problem) {
        CbwImage *p = load(path, 0, problem);
        if (!p) return nil;
        Pixels px = pixels_of(p->image);
        if (!px.b) { *problem = @"There is not enough memory for a picture that large."; return nil; }
        size_t n = px.w * px.h;
        double limit = tolerance * 2.55;
        if ([kind isEqualToString:@"Signature on paper"]) {
            // Paper is the bright end of the picture, ink the dark end.
            size_t histogram[256] = {0};
            for (size_t i = 0; i < n; i++) histogram[clamp8(luma(px.b + i * 4))]++;
            size_t sum = 0;
            int paper = 255;
            while (paper > 0 && (sum += histogram[paper]) < n / 2) paper--;
            double start = paper - MAX(20, limit * 2), full = start - 60;
            size_t x0 = px.w, y0 = px.h, x1 = 0, y1 = 0;
            BOOL any = NO;
            for (size_t i = 0; i < n; i++) {
                uint8_t *c = px.b + i * 4;
                double l = luma(c);
                double ink = l >= start ? 0 : l <= full ? 1 : (start - l) / (start - full);
                c[3] = clamp8(c[3] * ink);
                if (c[3] > 128) {
                    size_t x = i % px.w, y = i / px.w;
                    x0 = MIN(x0, x); x1 = MAX(x1, x); y0 = MIN(y0, y); y1 = MAX(y1, y);
                    any = YES;
                }
            }
            if (!any) { free(px.b); *problem = @"No writing was found. Use a photo of dark ink on light paper."; return nil; }
            size_t pad = MAX(4, px.w / 100);
            size_t left = x0 > pad ? x0 - pad : 0, top = y0 > pad ? y0 - pad : 0;
            size_t right = MIN(px.w, x1 + pad + 1), bottom = MIN(px.h, y1 + pad + 1);
            CGImageRef all = image_of(px);
            CGImageRef ink = CGImageCreateWithImageInRect(all, CGRectMake(left, top, right - left, bottom - top));
            CGImageRelease(all);
            NSString *made = save(ink, @"public.png", 1, nil, folder_for(a, path), named(path, @"signature"), problem);
            CGImageRelease(ink);
            return made ? @[made] : nil;
        }
        size_t before = 0;
        for (size_t i = 0; i < n; i++) if (!px.b[i * 4 + 3]) before++;
        if ([kind isEqualToString:@"Plain background"]) {
            // The color most of the four corners agree on.
            const uint8_t *corners[4] = {px.b, px.b + (px.w - 1) * 4, px.b + (n - px.w) * 4, px.b + (n - 1) * 4};
            int best = 0, votes = -1;
            for (int i = 0; i < 4; i++) {
                int v = 0;
                for (int j = 0; j < 4; j++) if (distance(corners[i], corners[j]) <= MAX(8, limit)) v++;
                if (v > votes) { votes = v; best = i; }
            }
            uint8_t key[4];
            memcpy(key, corners[best], 4);
            if (!clear_from_edges(px, key, limit)) { free(px.b); *problem = @"There is not enough memory for a picture that large."; return nil; }
        } else if ([kind isEqualToString:@"White everywhere"] || [kind isEqualToString:@"One color everywhere"]) {
            uint8_t key[3] = {clamp8(k.r * 255), clamp8(k.g * 255), clamp8(k.b * 255)};
            for (size_t i = 0; i < n; i++) if (distance(px.b + i * 4, key) <= limit) px.b[i * 4 + 3] = 0;
        } else if ([kind isEqualToString:@"Green screen"] || [kind isEqualToString:@"Blue screen"]) {
            int main = [kind isEqualToString:@"Blue screen"] ? 2 : 1;
            double low = 10 + limit * 0.5, high = low + 50;
            for (size_t i = 0; i < n; i++) {
                uint8_t *c = px.b + i * 4;
                int other = MAX(c[0], c[main == 1 ? 2 : 1]);
                double over = c[main] - other;
                if (over <= 0) continue;
                double keep = over <= low ? 1 : over >= high ? 0 : (high - over) / (high - low);
                c[3] = clamp8(c[3] * keep);
                c[main] = (uint8_t)other; // Takes the screen's glow off the edges
            }
        } else { free(px.b); *problem = @"Choose what to remove."; return nil; }
        size_t gone = 0;
        for (size_t i = 0; i < n; i++) if (!px.b[i * 4 + 3]) gone++;
        if (gone == before) { free(px.b); *problem = @"Nothing matched, so no copy was made. Try a higher tolerance."; return nil; }
        if (gone == n) { free(px.b); *problem = @"Everything matched, which would leave nothing. Try a lower tolerance."; return nil; }
        CGImageRef image = image_of(px);
        NSString *made = save(image, @"public.png", 1, nil, folder_for(a, path), named(path, @"see-through"), problem);
        CGImageRelease(image);
        return made ? @[made] : nil;
    });
}

#pragma mark - Made from nothing

static NSString *xml_safe(NSString *s) {
    s = [s stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    s = [s stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    return [s stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
}

static NSString *hex_of(Rgba k) { return [NSString stringWithFormat:@"#%02x%02x%02x", clamp8(k.r * 255), clamp8(k.g * 255), clamp8(k.b * 255)]; }

static NSDictionary *placeholder(NSDictionary *a, NSString **why) {
    double w = round(num(a, @"width", 800)), h = round(num(a, @"height", 600));
    if (w < 1 || h < 1 || w > 10000 || h > 10000 || w * h > MOST_PIXELS / 2) { *why = @"Use a width and height from 1 to 10,000."; return nil; }
    Rgba back, color;
    if (!color_arg(a, @"background", @"#ced4da", &back, why) || !color_arg(a, @"color", @"#495057", &color, why)) return nil;
    NSString *text = str(a, @"text").length ? str(a, @"text") : [NSString stringWithFormat:@"%.0f × %.0f", w, h];
    NSString *format = str(a, @"format").lowercaseString;
    NSString *name = [NSString stringWithFormat:@"placeholder-%.0fx%.0f", w, h];
    double size = MAX(6, MIN(w / 8, h / 4));
    NSString *made = nil;
    if ([format isEqualToString:@"svg"]) {
        NSString *svg = [NSString stringWithFormat:
            @"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%.0f\" height=\"%.0f\" viewBox=\"0 0 %.0f %.0f\">\n"
             "  <rect width=\"100%%\" height=\"100%%\" fill=\"%@\"%@/>\n"
             "  <text x=\"50%%\" y=\"50%%\" fill=\"%@\" font-family=\"sans-serif\" font-size=\"%.0f\" font-weight=\"bold\" text-anchor=\"middle\" dominant-baseline=\"central\">%@</text>\n</svg>\n",
            w, h, w, h, hex_of(back), back.a < 1 ? @" fill-opacity=\"0\"" : @"", hex_of(color), size, xml_safe(text)];
        made = put([svg dataUsingEncoding:NSUTF8StringEncoding], downloads(a), name, @"svg", why);
    } else {
        CGContextRef c = canvas(w, h);
        if (!c) { *why = @"There is not enough memory for a picture that large."; return nil; }
        if (back.a > 0) { fill_color(c, back); CGContextFillRect(c, CGRectMake(0, 0, w, h)); }
        size = fitting_size(text, nil, size, w * 0.9, h * 0.9);
        NSDictionary *at = font_attributes(heavy(size), ns_color(color), NSTextAlignmentCenter);
        double th = text_size(text, at, w * 0.9).height;
        draw_text(c, text, at, CGRectMake(w * 0.05, (h - th) / 2, w * 0.9, th));
        CGImageRef image = finished(c);
        made = save(image, type_of_format(format) ?: @"public.png", 0.92, nil, downloads(a), name, why);
        CGImageRelease(image);
    }
    return made ? one_made(made, @"") : nil;
}

// A headline on a color or a photo, at the exact size a site asks for.
static NSDictionary *card(NSDictionary *a, NSString **why) {
    double w = round(num(a, @"width", 1200)), h = round(num(a, @"height", 630));
    if (w < 16 || h < 16 || w > 6000 || h > 6000) { *why = @"Use a width and height from 16 to 6,000."; return nil; }
    NSString *headline = str(a, @"headline"), *sub = str(a, @"subtitle"), *photo = str(a, @"photo"), *problem = nil;
    Rgba color;
    if (!color_arg(a, @"color", @"white", &color, why)) return nil;
    CGContextRef c = canvas(w, h);
    if (!c) { *why = @"There is not enough memory."; return nil; }
    CGRect all = CGRectMake(0, 0, w, h);
    if (photo.length) {
        CbwImage *facts = peek(photo, NULL, &problem);
        CbwImage *p = facts ? load(photo, (size_t)ceil(MAX(facts->width, facts->height) * MIN(1, MAX(w / facts->width, h / facts->height))), &problem) : nil;
        if (!p) { CGContextRelease(c); *why = about(photo, problem); return nil; }
        draw_cover(c, p->image, all);
        fill_color(c, (Rgba){0, 0, 0, 0.42});
        CGContextFillRect(c, all);
    } else if (!paint_background(c, all, str(a, @"background").length ? str(a, @"background") : @"night", why)) {
        CGContextRelease(c);
        return nil;
    }
    double margin = MIN(w, h) * 0.09 + MAX(0, (w - h) * 0.04), width = w - 2 * margin;
    double big = headline.length ? fitting_size(headline, nil, MIN(h * 0.2, w * 0.11), width, h * (sub.length ? 0.48 : 0.65)) : 0;
    double small = sub.length ? fitting_size(sub, nil, MAX(10, MIN(h * 0.065, w * 0.04)), width, h * 0.2) : 0;
    NSDictionary *top = font_attributes(heavy(MAX(1, big)), ns_color(color), NSTextAlignmentCenter);
    Rgba soft = color;
    soft.a *= 0.85;
    NSDictionary *low = font_attributes([NSFont systemFontOfSize:MAX(1, small) weight:NSFontWeightMedium], ns_color(soft), NSTextAlignmentCenter);
    double th = headline.length ? text_size(headline, top, width).height : 0, sh = sub.length ? text_size(sub, low, width).height : 0;
    double gap = th && sh ? h * 0.04 : 0, y = (h - th - gap - sh) / 2;
    if (sh) draw_text(c, sub, low, CGRectMake(margin, y, width, sh));
    if (th) draw_text(c, headline, top, CGRectMake(margin, y + sh + gap, width, th));
    CGImageRef image = finished(c);
    NSString *folder = str(a, @"folder").length || !photo.length ? downloads(a) : photo.stringByDeletingLastPathComponent;
    NSString *made = save(image, @"public.png", 1, nil, folder, [NSString stringWithFormat:@"post-%.0fx%.0f", w, h], why);
    CGImageRelease(image);
    return made ? one_made(made, @"") : nil;
}

// What differs between two pictures, marked in red over a faded copy of the first.
static NSDictionary *difference(NSDictionary *a, NSString **why) {
    NSString *one = str(a, @"file"), *two = str(a, @"other"), *problem = nil;
    CbwImage *p = load(one, 0, &problem);
    if (!p) { *why = about(one, problem); return nil; }
    CbwImage *q = load(two, 0, &problem);
    if (!q) { *why = about(two, problem); return nil; }
    if (CGImageGetWidth(p->image) != CGImageGetWidth(q->image) || CGImageGetHeight(p->image) != CGImageGetHeight(q->image)) {
        *why = [NSString stringWithFormat:@"The pictures are different sizes (%zu × %zu and %zu × %zu), so they cannot be compared pixel by pixel.",
                p->width, p->height, q->width, q->height];
        return nil;
    }
    Pixels x = pixels_of(p->image), y = pixels_of(q->image);
    if (!x.b || !y.b) { free(x.b); free(y.b); *why = @"There is not enough memory."; return nil; }
    size_t n = x.w * x.h, changed = 0;
    for (size_t i = 0; i < n; i++) {
        uint8_t *u = x.b + i * 4, *v = y.b + i * 4;
        if (memcmp(u, v, 4)) {
            changed++;
            u[0] = 230; u[1] = 0; u[2] = 70;
        } else {
            u[0] = u[1] = u[2] = clamp8(190 + luma(u) * 0.25);
        }
        u[3] = 255;
    }
    free(y.b);
    NSMutableDictionary *r = reply();
    if (!changed) {
        free(x.b);
        r[@"answer"] = @"They look exactly the same";
        return r;
    }
    CGImageRef image = image_of(x);
    NSString *made = save(image, @"public.png", 1, nil, folder_for(a, one), named(one, @"differences"), why);
    CGImageRelease(image);
    if (!made) return nil;
    double share = 100.0 * changed / n;
    r[@"answer"] = share < 0.01 ? @"Less than 0.01% of the pixels differ" : [NSString stringWithFormat:@"%.2f%% of the pixels differ", share];
    add_row(r, @"Different pixels", [NSString stringWithFormat:@"%zu", changed]);
    [r[@"files"] addObject:made];
    return r;
}

NSDictionary *cbw_kit_images(NSString *job, NSDictionary *args, NSString **why) {
    NSDictionary *(*run)(NSDictionary *, NSString **) =
          [job isEqualToString:@"convert"] ? convert
        : [job isEqualToString:@"compress"] ? compress
        : [job isEqualToString:@"resize"] ? resize
        : [job isEqualToString:@"fit"] ? fit
        : [job isEqualToString:@"transform"] ? transform
        : [job isEqualToString:@"effect"] ? effect
        : [job isEqualToString:@"frame"] ? frame
        : [job isEqualToString:@"words"] ? words
        : [job isEqualToString:@"join"] ? join
        : [job isEqualToString:@"split"] ? split
        : [job isEqualToString:@"unpack"] ? unpack
        : [job isEqualToString:@"icons"] ? icons
        : [job isEqualToString:@"letter"] ? letter
        : [job isEqualToString:@"info"] ? info
        : [job isEqualToString:@"strip"] ? strip
        : [job isEqualToString:@"palette"] ? palette
        : [job isEqualToString:@"base64"] ? base64
        : [job isEqualToString:@"ascii"] ? ascii
        : [job isEqualToString:@"codes"] ? read_codes
        : [job isEqualToString:@"faces"] ? faces
        : [job isEqualToString:@"transparent"] ? transparent
        : [job isEqualToString:@"placeholder"] ? placeholder
        : [job isEqualToString:@"card"] ? card
        : [job isEqualToString:@"difference"] ? difference : NULL;
    if (!run) { *why = @"This tool is missing."; return nil; }
    return run(args, why);
}
