#include "shots_mac.h"
#include "shell_mac.h"

#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Vision/Vision.h>

static NSMutableArray *g_stills;       // CGImage per screen
static NSMutableArray *g_still_frames; // CVPixelBuffer per screen
static NSArray<NSNumber *> *g_still_scales;
static CGImageRef g_picture;
static NSString *g_original;            // The file the picture came from
static CGImageRef g_hidden;            // The picture with its hidden areas, kept between draws
static NSArray *g_hidden_marks;
static CVPixelBufferRef g_rendered;
static NSData *g_result;

static CIContext *ci_context(void) {
    static CIContext *context;
    if (!context) context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
    return context;
}

static NSString *string_from(const uint8_t *bytes, uint64_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

static void finish(uint8_t event, NSData *result) {
    dispatch_async(dispatch_get_main_queue(), ^{
        g_result = result;
        cbw_shell_send_event(event);
    });
}

static void fail(NSString *why) { finish(CBW_EV_FAILED, [why dataUsingEncoding:NSUTF8StringEncoding]); }

static CVPixelBufferRef new_frame(size_t w, size_t h) {
    CVPixelBufferRef frame = NULL;
    NSDictionary *options = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES,
                              (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES};
    CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)options, &frame);
    return frame;
}

static CGContextRef draw_into(CVPixelBufferRef frame) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(frame), CVPixelBufferGetWidth(frame),
        CVPixelBufferGetHeight(frame), 8, CVPixelBufferGetBytesPerRow(frame), space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    return c;
}

static void set_picture(CGImageRef image, NSString *original) {
    g_original = original;
    CGImageRelease(g_hidden);
    g_hidden = NULL;
    CGImageRef old = g_picture;
    g_picture = CGImageRetain(image);
    CGImageRelease(old);
}

uint32_t cbw_shots_allowed(void) { return CGPreflightScreenCaptureAccess(); }
void cbw_shots_ask(void) { (void)CGRequestScreenCaptureAccess(); }
void cbw_shots_open_privacy_settings(void) {
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:
        @"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]];
}

static NSDictionary *box_of(CGRect r) {
    return @{@"x": @(r.origin.x), @"y": @(r.origin.y), @"w": @(r.size.width), @"h": @(r.size.height)};
}

void cbw_shots_freeze(void) {
    cbw_shots_thaw();
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
        if (!content.displays.count) { fail(error.localizedDescription ?: @"No screen was found."); return; }
        pid_t me = getpid();
        NSMutableArray *mine = [NSMutableArray array], *windows = [NSMutableArray array];
        for (SCRunningApplication *app in content.applications) if (app.processID == me) [mine addObject:app];
        for (SCWindow *w in content.windows) {
            if (w.windowLayer != 0 || w.owningApplication.processID == me || w.frame.size.width < 40 || w.frame.size.height < 40) continue;
            NSMutableDictionary *entry = [box_of(w.frame) mutableCopy];
            entry[@"id"] = @(w.windowID);
            entry[@"name"] = w.owningApplication.applicationName ?: @"";
            [windows addObject:entry];
        }
        NSUInteger count = content.displays.count;
        NSMutableArray *screens = [NSMutableArray array], *scales = [NSMutableArray array], *images = [NSMutableArray array];
        for (NSUInteger i = 0; i < count; i++) { [images addObject:NSNull.null]; }
        dispatch_group_t group = dispatch_group_create();
        for (NSUInteger i = 0; i < count; i++) {
            SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:content.displays[i] excludingApplications:mine exceptingWindows:@[]];
            SCStreamConfiguration *config = [SCStreamConfiguration new];
            double scale = filter.pointPixelScale;
            config.width = (size_t)(filter.contentRect.size.width * scale);
            config.height = (size_t)(filter.contentRect.size.height * scale);
            config.showsCursor = NO;
            NSMutableDictionary *screen = [box_of(content.displays[i].frame) mutableCopy];
            screen[@"scale"] = @(scale);
            [screens addObject:screen];
            [scales addObject:@(scale)];
            dispatch_group_enter(group);
            [SCScreenshotManager captureImageWithFilter:filter configuration:config completionHandler:^(CGImageRef image, NSError *e) {
                (void)e;
                if (image) @synchronized (images) { images[i] = (__bridge id)image; }
                dispatch_group_leave(group);
            }];
        }
        dispatch_group_notify(group, dispatch_get_main_queue(), ^{
            if ([images containsObject:NSNull.null]) { fail(@"The screen could not be captured."); return; }
            g_stills = images;
            g_still_scales = scales;
            g_still_frames = [NSMutableArray array];
            for (id image in images) {
                CGImageRef cg = (__bridge CGImageRef)image;
                CVPixelBufferRef frame = new_frame(CGImageGetWidth(cg), CGImageGetHeight(cg));
                CVPixelBufferLockBaseAddress(frame, 0);
                CGContextRef c = draw_into(frame);
                CGContextDrawImage(c, CGRectMake(0, 0, CGImageGetWidth(cg), CGImageGetHeight(cg)), cg);
                CGContextRelease(c);
                CVPixelBufferUnlockBaseAddress(frame, 0);
                [g_still_frames addObject:(__bridge_transfer id)frame];
            }
            finish(CBW_EV_SCREENS, [NSJSONSerialization dataWithJSONObject:@{@"screens": screens, @"windows": windows} options:0 error:nil]);
        });
    }];
}

uint64_t cbw_shots_still(uint64_t screen) {
    return screen < g_still_frames.count ? (uint64_t)(__bridge void *)g_still_frames[screen] : 0;
}

void cbw_shots_thaw(void) { g_stills = nil; g_still_frames = nil; g_still_scales = nil; }

static CGImageRef create_cut(uint64_t screen, double x, double y, double w, double h) {
    if (screen >= g_stills.count) return NULL;
    double s = g_still_scales[screen].doubleValue;
    return CGImageCreateWithImageInRect((__bridge CGImageRef)g_stills[screen], CGRectIntegral(CGRectMake(x * s, y * s, w * s, h * s)));
}

static CGImageSourceRef source_at(NSString *path) {
    return path ? CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL) : NULL;
}

// The first picture in `source`, turned the right way up. Releases `source`.
static CGImageRef create_from_source(CGImageSourceRef source) {
    if (!source) return NULL;
    NSDictionary *options = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                              (id)kCGImageSourceThumbnailMaxPixelSize: @8192};
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    return image;
}

// Releases `image`. 1 if there was one.
static uint32_t adopt(CGImageRef image, NSString *original) {
    if (!image) return 0;
    set_picture(image, original);
    CGImageRelease(image);
    return 1;
}

uint32_t cbw_shots_use_area(uint64_t screen, double x, double y, double w, double h) {
    return adopt(create_cut(screen, x, y, w, h), nil);
}

uint32_t cbw_shots_use_file(const uint8_t *path, uint64_t len) {
    NSString *name = string_from(path, len);
    return adopt(create_from_source(source_at(name)), name);
}

uint32_t cbw_shots_use_clipboard(void) {
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    NSData *data = [board dataForType:NSPasteboardTypePNG] ?: [board dataForType:NSPasteboardTypeTIFF];
    return data ? adopt(create_from_source(CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL)), nil) : 0;
}

void cbw_shots_use_window(uint64_t window) {
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
        SCWindow *target = nil;
        for (SCWindow *w in content.windows) if (w.windowID == window) target = w;
        if (!target) { fail(error.localizedDescription ?: @"That window has closed."); return; }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
        SCStreamConfiguration *config = [SCStreamConfiguration new];
        config.width = (size_t)(filter.contentRect.size.width * filter.pointPixelScale);
        config.height = (size_t)(filter.contentRect.size.height * filter.pointPixelScale);
        config.showsCursor = NO;
        config.ignoreShadowsSingleWindow = YES;
        config.backgroundColor = CGColorGetConstantColor(kCGColorClear);
        [SCScreenshotManager captureImageWithFilter:filter configuration:config completionHandler:^(CGImageRef image, NSError *e) {
            if (!image) { fail(e.localizedDescription ?: @"That window could not be captured."); return; }
            CGImageRetain(image);
            dispatch_async(dispatch_get_main_queue(), ^{
                set_picture(image, nil);
                CGImageRelease(image);
                finish(CBW_EV_PICTURE, nil);
            });
        }];
    }];
}

uint64_t cbw_shots_size(void) {
    return g_picture ? (uint64_t)CGImageGetWidth(g_picture) << 32 | CGImageGetHeight(g_picture) : 0;
}

static NSColor *color_from(id value) {
    unsigned rgb = [value unsignedIntValue];
    return [NSColor colorWithSRGBRed:(rgb >> 16 & 255) / 255.0 green:(rgb >> 8 & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1];
}

static double number(NSDictionary *d, NSString *key) { return [d[key] doubleValue]; }

static NSBezierPath *smooth_path(NSArray<NSNumber *> *p) {
    NSBezierPath *path = [NSBezierPath bezierPath];
    if (p.count < 2) return path;
    NSPoint last = NSMakePoint(p[0].doubleValue, p[1].doubleValue);
    [path moveToPoint:last];
    for (NSUInteger i = 2; i + 1 < p.count; i += 2) {
        NSPoint at = NSMakePoint(p[i].doubleValue, p[i + 1].doubleValue);
        NSPoint mid = NSMakePoint((last.x + at.x) / 2, (last.y + at.y) / 2);
        [path curveToPoint:mid controlPoint:last];
        last = at;
    }
    [path lineToPoint:last];
    return path;
}

static void draw_arrow(NSPoint a, NSPoint b, double size) {
    double length = hypot(b.x - a.x, b.y - a.y);
    if (length < 1) return;
    double head = MIN(size * 4.2, length * 0.6), ux = (b.x - a.x) / length, uy = (b.y - a.y) / length;
    NSPoint neck = NSMakePoint(b.x - ux * head * 0.82, b.y - uy * head * 0.82), root = NSMakePoint(b.x - ux * head, b.y - uy * head);
    NSBezierPath *path = [NSBezierPath bezierPath];
    double thin = size * 0.28, thick = size * 0.62, wing = head * 0.52;
    [path moveToPoint:NSMakePoint(a.x - uy * thin, a.y + ux * thin)];
    [path lineToPoint:NSMakePoint(neck.x - uy * thick, neck.y + ux * thick)];
    [path lineToPoint:NSMakePoint(root.x - uy * wing, root.y + ux * wing)];
    [path lineToPoint:b];
    [path lineToPoint:NSMakePoint(root.x + uy * wing, root.y - ux * wing)];
    [path lineToPoint:NSMakePoint(neck.x + uy * thick, neck.y - ux * thick)];
    [path lineToPoint:NSMakePoint(a.x + uy * thin, a.y - ux * thin)];
    [path closePath];
    path.lineJoinStyle = NSLineJoinStyleRound;
    path.lineWidth = size * 0.3;
    [path stroke];
    [path fill];
}

// Draws in a flipped context whose units are pixels of the picture.
static void draw_mark(NSDictionary *m) {
    NSString *kind = m[@"kind"];
    double size = number(m, @"size");
    NSPoint a = NSMakePoint(number(m, @"x0"), number(m, @"y0")), b = NSMakePoint(number(m, @"x1"), number(m, @"y1"));
    NSRect box = NSMakeRect(MIN(a.x, b.x), MIN(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
    NSColor *color = color_from(m[@"color"]);
    [color set];
    if ([kind isEqual:@"arrow"]) {
        draw_arrow(a, b, size);
    } else if ([kind isEqual:@"line"]) {
        NSBezierPath *path = [NSBezierPath bezierPath];
        [path moveToPoint:a];
        [path lineToPoint:b];
        path.lineWidth = size;
        path.lineCapStyle = NSLineCapStyleRound;
        [path stroke];
    } else if ([kind isEqual:@"box"] || [kind isEqual:@"oval"]) {
        NSBezierPath *path = [kind isEqual:@"box"]
            ? [NSBezierPath bezierPathWithRoundedRect:box xRadius:MIN(size, box.size.width / 2) yRadius:MIN(size, box.size.height / 2)]
            : [NSBezierPath bezierPathWithOvalInRect:box];
        path.lineWidth = size;
        [path stroke];
    } else if ([kind isEqual:@"pen"] || [kind isEqual:@"marker"]) {
        NSBezierPath *path = smooth_path(m[@"points"]);
        BOOL marker = [kind isEqual:@"marker"];
        path.lineWidth = marker ? size * 4 : size;
        path.lineCapStyle = marker ? NSLineCapStyleButt : NSLineCapStyleRound;
        path.lineJoinStyle = NSLineJoinStyleRound;
        [NSGraphicsContext saveGraphicsState];
        if (marker) {
            CGContextSetBlendMode(NSGraphicsContext.currentContext.CGContext, kCGBlendModeMultiply);
            [[color colorWithAlphaComponent:0.55] set];
        }
        [path stroke];
        [NSGraphicsContext restoreGraphicsState];
    } else if ([kind isEqual:@"cover"]) {
        NSRectFill(box);
    } else if ([kind isEqual:@"number"]) {
        double r = size * 3.2;
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(a.x - r, a.y - r, r * 2, r * 2)] fill];
        NSDictionary *style = @{NSFontAttributeName: [NSFont systemFontOfSize:r * 1.15 weight:NSFontWeightBold], NSForegroundColorAttributeName: NSColor.whiteColor};
        NSSize s = [m[@"text"] sizeWithAttributes:style];
        [m[@"text"] drawAtPoint:NSMakePoint(a.x - s.width / 2, a.y - s.height / 2) withAttributes:style];
    } else if ([kind isEqual:@"text"]) {
        NSMutableDictionary *style = [@{NSFontAttributeName: [NSFont systemFontOfSize:size * 7 weight:NSFontWeightSemibold]} mutableCopy];
        double white = color.redComponent * 0.3 + color.greenComponent * 0.59 + color.blueComponent * 0.11;
        style[NSStrokeColorAttributeName] = white > 0.6 ? NSColor.blackColor : NSColor.whiteColor;
        style[NSStrokeWidthAttributeName] = @14;
        style[NSForegroundColorAttributeName] = style[NSStrokeColorAttributeName];
        [m[@"text"] drawAtPoint:a withAttributes:style];
        [style removeObjectForKey:NSStrokeWidthAttributeName];
        style[NSForegroundColorAttributeName] = color;
        [m[@"text"] drawAtPoint:a withAttributes:style];
    }
}

// Blocks that look like a blurred picture. All they take from the real one is its average color, so
// nothing can be worked out from them.
static CIImage *fake_blur(CIImage *source, CGRect area) {
    uint8_t mean[4] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CIImage *average = [source imageByApplyingFilter:@"CIAreaAverage" withInputParameters:@{kCIInputExtentKey: [CIVector vectorWithCGRect:area]}];
    [ci_context() render:average toBitmap:mean rowBytes:4 bounds:CGRectMake(0, 0, 1, 1) format:kCIFormatBGRA8 colorSpace:space];
    double block = MAX(12, MIN(area.size.width, area.size.height) / 4);
    size_t cols = (size_t)ceil(area.size.width / block), rows = (size_t)ceil(area.size.height / block);
    NSMutableData *pixels = [NSMutableData dataWithLength:cols * rows * 4];
    uint8_t *out = pixels.mutableBytes;
    uint32_t noise = 2463534242;
    for (size_t i = 0; i < cols * rows; i++) {
        noise ^= noise << 13; noise ^= noise >> 17; noise ^= noise << 5;
        int shift = (int)(noise % 61) - 30;
        for (int c = 0; c < 3; c++) out[i * 4 + c] = (uint8_t)MAX(0, MIN(255, mean[c] + shift));
        out[i * 4 + 3] = 255;
    }
    CIImage *blocks = [[CIImage imageWithBitmapData:pixels bytesPerRow:cols * 4 size:CGSizeMake(cols, rows) format:kCIFormatBGRA8 colorSpace:space] imageBySamplingNearest];
    CGColorSpaceRelease(space);
    CGAffineTransform place = CGAffineTransformScale(CGAffineTransformMakeTranslation(area.origin.x, area.origin.y), block, block);
    blocks = [[blocks imageByApplyingTransform:place] imageByClampingToExtent];
    return [[blocks imageByApplyingGaussianBlurWithSigma:block * 0.3] imageByCroppingToRect:area];
}

// The picture with its hidden areas painted over.
static CGImageRef copy_hidden(NSArray<NSDictionary *> *all) {
    NSArray *marks = [all filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"kind == 'blur'"]];
    if (g_hidden && [marks isEqual:g_hidden_marks]) return CGImageRetain(g_hidden);
    size_t w = CGImageGetWidth(g_picture), h = CGImageGetHeight(g_picture);
    CIImage *source = [CIImage imageWithCGImage:g_picture], *result = source;
    for (NSDictionary *m in marks) {
        double x0 = MIN(number(m, @"x0"), number(m, @"x1")), x1 = MAX(number(m, @"x0"), number(m, @"x1"));
        double y0 = MIN(number(m, @"y0"), number(m, @"y1")), y1 = MAX(number(m, @"y0"), number(m, @"y1"));
        CGRect area = CGRectIntersection(CGRectIntegral(CGRectMake(x0, h - y1, x1 - x0, y1 - y0)), source.extent);
        if (CGRectIsEmpty(area)) continue;
        // The solid color keeps soft edges from letting the original through.
        CIImage *solid = [[CIImage imageWithColor:CIColor.grayColor] imageByCroppingToRect:area];
        result = [[fake_blur(source, area) imageByCompositingOverImage:solid] imageByCompositingOverImage:result];
    }
    if (result == source) return CGImageRetain(g_picture);
    CGImageRelease(g_hidden);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    g_hidden = [ci_context() createCGImage:result fromRect:CGRectMake(0, 0, w, h) format:kCIFormatBGRA8 colorSpace:space];
    g_hidden_marks = marks;
    CGColorSpaceRelease(space);
    return CGImageRetain(g_hidden);
}

static void fill_background(NSArray *colors, double w, double h) {
    // Plain NSGradient blends in another color space, which shifts the colors.
    NSGradient *gradient = [[NSGradient alloc] initWithColors:@[color_from(colors[0]), color_from(colors[1])]
        atLocations:(const CGFloat[]){0, 1} colorSpace:NSColorSpace.sRGBColorSpace];
    [gradient drawInRect:NSMakeRect(0, 0, w, h) angle:45];
}

static CVPixelBufferRef create_render(const uint8_t *bytes, uint64_t len) {
    NSDictionary *doc = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:len] options:0 error:nil];
    if (!g_picture || ![doc isKindOfClass:NSDictionary.class]) return NULL;
    CGRect all = CGRectMake(0, 0, CGImageGetWidth(g_picture), CGImageGetHeight(g_picture));
    CGRect crop = CGRectIntersection(CGRectIntegral(CGRectMake(number(doc, @"cx"), number(doc, @"cy"), number(doc, @"cw"), number(doc, @"ch"))), all);
    if (CGRectIsEmpty(crop)) crop = all;
    double pad = number(doc, @"padding"), corner = number(doc, @"corner"), shadow = number(doc, @"shadow");
    double w = crop.size.width + pad * 2, h = crop.size.height + pad * 2;
    double scale = doc[@"scale"] ? number(doc, @"scale") : 1;
    size_t out_w = (size_t)MAX(1, round(w * scale)), out_h = (size_t)MAX(1, round(h * scale));
    CVPixelBufferRef frame = new_frame(out_w, out_h);
    if (!frame) return NULL;
    CGImageRef base = copy_hidden(doc[@"marks"]);
    CVPixelBufferLockBaseAddress(frame, 0);
    CGContextRef c = draw_into(frame);
    CGContextClearRect(c, CGRectMake(0, 0, out_w, out_h));
    CGContextScaleCTM(c, out_w / w, out_h / h);
    CGContextTranslateCTM(c, 0, h);
    CGContextScaleCTM(c, 1, -1);
    NSGraphicsContext *old = NSGraphicsContext.currentContext;
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:YES];
    NSArray *back = doc[@"background"];
    if (back.count == 2) fill_background(back, w, h);
    NSRect card = NSMakeRect(pad, pad, crop.size.width, crop.size.height);
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:card xRadius:corner yRadius:corner];
    if (shadow > 0 && pad > 0) {
        [NSGraphicsContext saveGraphicsState];
        NSShadow *s = [NSShadow new];
        s.shadowBlurRadius = shadow * scale; // Shadows ignore the drawing scale.
        s.shadowOffset = NSMakeSize(0, -shadow * 0.3 * scale);
        s.shadowColor = [NSColor colorWithWhite:0 alpha:0.45];
        [s set];
        [NSColor.blackColor setFill];
        [shape fill];
        [NSGraphicsContext restoreGraphicsState];
        // Clear pixels in a captured window must show the background, not the shape that cast the shadow.
        if (back.count == 2 && CGImageGetAlphaInfo(base) != kCGImageAlphaNone && CGImageGetAlphaInfo(base) != kCGImageAlphaNoneSkipLast && CGImageGetAlphaInfo(base) != kCGImageAlphaNoneSkipFirst) {
            [NSGraphicsContext saveGraphicsState];
            [shape addClip];
            fill_background(back, w, h);
            [NSGraphicsContext restoreGraphicsState];
        }
    }
    [NSGraphicsContext saveGraphicsState];
    [shape addClip];
    CGContextTranslateCTM(c, pad - crop.origin.x, pad - crop.origin.y);
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, 0, all.size.height);
    CGContextScaleCTM(c, 1, -1);
    CGContextDrawImage(c, all, base);
    CGContextRestoreGState(c);
    for (NSDictionary *m in doc[@"marks"]) draw_mark(m);
    [NSGraphicsContext restoreGraphicsState];
    NSGraphicsContext.currentContext = old;
    CGContextRelease(c);
    CVPixelBufferUnlockBaseAddress(frame, 0);
    CGImageRelease(base);
    return frame;
}

uint64_t cbw_shots_render(const uint8_t *doc, uint64_t len) {
    @autoreleasepool {
        CVPixelBufferRef frame = create_render(doc, len);
        if (g_rendered) CVPixelBufferRelease(g_rendered);
        g_rendered = frame;
        return (uint64_t)frame;
    }
}

// What `doc` looks like at full size, exactly as it is copied and saved.
static CGImageRef create_final(const uint8_t *doc, uint64_t len) {
    CVPixelBufferRef frame = create_render(doc, len);
    if (!frame) return NULL;
    CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    CGContextRef c = draw_into(frame);
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(frame);
    return image;
}

static NSData *encoded(const uint8_t *doc, uint64_t len, UTType *type) {
    CGImageRef image = create_final(doc, len);
    if (!image) return nil;
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef out = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)type.identifier, 1, NULL);
    CGImageDestinationAddImage(out, image, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.9});
    BOOL ok = CGImageDestinationFinalize(out);
    CFRelease(out);
    CGImageRelease(image);
    return ok ? data : nil;
}

uint32_t cbw_shots_copy(const uint8_t *doc, uint64_t len) {
    NSData *data = encoded(doc, len, UTTypePNG);
    if (!data) return 0;
    [NSPasteboard.generalPasteboard clearContents];
    return [NSPasteboard.generalPasteboard setData:data forType:NSPasteboardTypePNG];
}

static BOOL same_file(NSString *a, NSString *b) {
    id ia = nil, ib = nil;
    [[NSURL fileURLWithPath:a].URLByResolvingSymlinksInPath getResourceValue:&ia forKey:NSURLFileResourceIdentifierKey error:nil];
    [[NSURL fileURLWithPath:b].URLByResolvingSymlinksInPath getResourceValue:&ib forKey:NSURLFileResourceIdentifierKey error:nil];
    return [ia isEqual:ib];
}

uint32_t cbw_shots_save(const uint8_t *doc, uint64_t len, const uint8_t *path, uint64_t path_len) {
    NSString *name = string_from(path, path_len);
    if (g_original && same_file(name, g_original)) return 2;
    NSString *ext = name.pathExtension.lowercaseString;
    NSData *data = encoded(doc, len, [ext isEqual:@"jpg"] || [ext isEqual:@"jpeg"] ? UTTypeJPEG : UTTypePNG);
    return name && [data writeToFile:name options:NSDataWritingAtomic error:nil];
}

static void read_words(CGImageRef image) {
    CGImageRetain(image);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.usesLanguageCorrection = YES;
        request.automaticallyDetectsLanguage = YES;
        NSError *error = nil;
        BOOL ok = [[[VNImageRequestHandler alloc] initWithCGImage:image options:@{}] performRequests:@[request] error:&error];
        CGImageRelease(image);
        if (!ok) { fail(error.localizedDescription ?: @"The words could not be read."); return; }
        NSMutableArray *lines = [NSMutableArray array];
        for (VNRecognizedTextObservation *found in request.results) {
            NSString *line = [found topCandidates:1].firstObject.string;
            if (line) [lines addObject:line];
        }
        finish(CBW_EV_TEXT, [[lines componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]);
    });
}

uint32_t cbw_shots_read_text(const uint8_t *doc, uint64_t len) {
    CGImageRef image = create_final(doc, len);
    if (!image) return 0;
    read_words(image);
    CGImageRelease(image);
    return 1;
}

uint32_t cbw_shots_read_area(uint64_t screen, double x, double y, double w, double h) {
    CGImageRef cut = create_cut(screen, x, y, w, h);
    if (!cut) return 0;
    read_words(cut);
    CGImageRelease(cut);
    return 1;
}

uint32_t cbw_shots_read_file(const uint8_t *path, uint64_t len) {
    CGImageRef image = create_from_source(source_at(string_from(path, len)));
    if (!image) return 0;
    read_words(image);
    CGImageRelease(image);
    return 1;
}

uint64_t cbw_shots_result_len(void) { return g_result.length; }

uint64_t cbw_shots_take_result(uint8_t *out, uint64_t cap) {
    uint64_t len = g_result.length;
    if (len == 0 || cap < len) return 0;
    memcpy(out, g_result.bytes, len);
    g_result = nil;
    return len;
}
