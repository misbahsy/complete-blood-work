#include "pdfs_mac.h"
#include "shell_mac.h"

#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>
#import <PDFKit/PDFKit.h>
#import <Quartz/Quartz.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/stat.h>

static NSMutableArray<NSData *> *g_results; // Oldest first; used on the main thread only
static NSMutableDictionary<NSNumber *, PDFDocument *> *g_docs; // Used on the PDF queue only
static NSMutableDictionary<NSNumber *, NSString *> *g_names;   // Same
static uint64_t g_last_id;                                     // Same
static NSMutableDictionary<NSNumber *, NSData *> *g_pixels;    // Guarded by itself
static atomic_bool g_cancel;

// PDFKit objects are not safe to use from several threads, so all of them live on this queue.
static dispatch_queue_t pdf_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("cbw.pdfs", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        g_docs = [NSMutableDictionary dictionary];
        g_names = [NSMutableDictionary dictionary];
        g_pixels = [NSMutableDictionary dictionary];
    });
    return queue;
}

// Work runs off the main thread, so results hop back before the app reads them.
static void finish(NSDictionary *result) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_results) g_results = [NSMutableArray array];
        [g_results addObject:json];
        cbw_shell_send_event(CBW_EV_PDFS);
    });
}

// Every result has every field, so the app can decode them all the same way.
static NSDictionary *result_of(NSString *kind, NSDictionary *more) {
    NSMutableDictionary *r = [@{@"kind": kind, @"token": @0, @"w": @0, @"h": @0, @"files": @[], @"name": @"",
                                @"count": @0, @"before": @0, @"after": @0, @"problem": @""} mutableCopy];
    [r addEntriesFromDictionary:more];
    return r;
}

uint64_t cbw_pdfs_result_len(void) { return g_results.firstObject.length; }

uint64_t cbw_pdfs_take_result(uint8_t *out, uint64_t cap) {
    NSData *first = g_results.firstObject;
    if (!first || first.length > cap) return 0;
    [first getBytes:out length:first.length];
    [g_results removeObjectAtIndex:0];
    return first.length;
}

static NSString *string_from(const uint8_t *bytes, uint64_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

#pragma mark - Opening

static BOOL is_picture(NSString *path) {
    return [@[@"png", @"jpg", @"jpeg", @"heic", @"heif", @"tiff", @"tif", @"gif", @"bmp", @"webp"] containsObject:path.pathExtension.lowercaseString];
}

// A photo format PDF cannot hold would go in unpacked, several times larger, so it goes in as JPEG.
static CGImageRef create_as_jpeg(CGImageRef image) {
    CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
    if (alpha != kCGImageAlphaNone && alpha != kCGImageAlphaNoneSkipFirst && alpha != kCGImageAlphaNoneSkipLast) return CGImageRetain(image);
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef to = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
    CGImageDestinationAddImage(to, image, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.85});
    BOOL ok = CGImageDestinationFinalize(to);
    CFRelease(to);
    CGImageSourceRef source = ok ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
    CGImageRef packed = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
    if (source) CFRelease(source);
    return packed ?: CGImageRetain(image);
}

// One page per picture (every page of a scanned TIFF), the right way up, as long as a sheet of paper.
// JPEG data goes into the PDF as it is.
static NSData *picture_pdf(NSString *path) {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!source) return nil;
    NSString *type = (__bridge NSString *)CGImageSourceGetType(source);
    size_t count = [type isEqual:UTTypeTIFF.identifier] ? CGImageSourceGetCount(source) : MIN(1, CGImageSourceGetCount(source));
    double paper = [[NSLocale.currentLocale objectForKey:NSLocaleUsesMetricSystem] boolValue] ? 842 : 792;
    NSMutableData *out = [NSMutableData data];
    CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData((__bridge CFMutableDataRef)out);
    CGContextRef c = CGPDFContextCreate(consumer, NULL, NULL);
    size_t pages = 0;
    for (size_t i = 0; i < count; i++) @autoreleasepool {
        CGImageRef image = CGImageSourceCreateImageAtIndex(source, i, NULL);
        if (!image) continue;
        if ([@[UTTypeHEIC.identifier, UTTypeHEIF.identifier, UTTypeWebP.identifier] containsObject:type]) {
            CGImageRef packed = create_as_jpeg(image);
            CGImageRelease(image);
            image = packed;
        }
        NSDictionary *info = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, i, NULL));
        int turn = [info[(id)kCGImagePropertyOrientation] intValue];
        double w = CGImageGetWidth(image), h = CGImageGetHeight(image);
        BOOL sideways = turn >= 5;
        double k = paper / MAX(w, h);
        w *= k;
        h *= k;
        CGRect box = CGRectMake(0, 0, sideways ? h : w, sideways ? w : h);
        NSData *media = [NSData dataWithBytes:&box length:sizeof box];
        CGPDFContextBeginPage(c, (__bridge CFDictionaryRef)@{(id)kCGPDFContextMediaBox: media});
        double pw = box.size.width, ph = box.size.height;
        // The eight EXIF orientations, as transforms from the stored picture to the upright page.
        switch (turn) {
            case 2: CGContextConcatCTM(c, CGAffineTransformMake(-1, 0, 0, 1, pw, 0)); break;
            case 3: CGContextConcatCTM(c, CGAffineTransformMake(-1, 0, 0, -1, pw, ph)); break;
            case 4: CGContextConcatCTM(c, CGAffineTransformMake(1, 0, 0, -1, 0, ph)); break;
            case 5: CGContextConcatCTM(c, CGAffineTransformMake(0, -1, -1, 0, pw, ph)); break;
            case 6: CGContextConcatCTM(c, CGAffineTransformMake(0, -1, 1, 0, 0, ph)); break;
            case 7: CGContextConcatCTM(c, CGAffineTransformMake(0, 1, 1, 0, 0, 0)); break;
            case 8: CGContextConcatCTM(c, CGAffineTransformMake(0, 1, -1, 0, pw, 0)); break;
        }
        CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
        CGPDFContextEndPage(c);
        CGImageRelease(image);
        pages++;
    }
    CGPDFContextClose(c);
    CGContextRelease(c);
    CGDataConsumerRelease(consumer);
    CFRelease(source);
    return pages ? out : nil;
}

// Displayed size of a page: its crop box, turned the way the file says.
static NSSize shown_size(PDFPage *page) {
    NSRect box = [page boundsForBox:kPDFDisplayBoxCropBox];
    return page.rotation % 180 ? NSMakeSize(box.size.height, box.size.width) : box.size;
}

static NSDictionary *file_entry(uint64_t source, NSString *name, NSDictionary *more) {
    NSMutableDictionary *e = [@{@"id": @(source), @"name": name, @"locked": @NO, @"restricted": @NO, @"wrong": @NO, @"error": @"", @"sizes": @[]} mutableCopy];
    [e addEntriesFromDictionary:more];
    return e;
}

// What the app needs to know about an opened document, without ever touching PDFKit itself.
static NSDictionary *describe(uint64_t source) {
    PDFDocument *doc = g_docs[@(source)];
    NSString *name = g_names[@(source)];
    if (doc.isLocked) return file_entry(source, name, @{@"locked": @YES});
    // The author locked it against rearranging; only their owner password lifts that, as in Preview.
    if (doc.isEncrypted && !doc.allowsDocumentAssembly) return file_entry(source, name, @{@"locked": @YES, @"restricted": @YES});
    NSMutableArray *sizes = [NSMutableArray array];
    for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
        NSSize s = shown_size([doc pageAtIndex:i]);
        [sizes addObject:@(s.width)];
        [sizes addObject:@(s.height)];
    }
    return file_entry(source, name, @{@"sizes": sizes});
}

static NSDictionary *open_file(NSString *path) {
    NSString *name = path.lastPathComponent;
    PDFDocument *doc = nil;
    BOOL picture = is_picture(path);
    NSData *data = picture ? picture_pdf(path) : [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (data.length) doc = [[PDFDocument alloc] initWithData:data];
    if (!doc || (!doc.isLocked && !doc.pageCount)) {
        BOOL exists = [NSFileManager.defaultManager fileExistsAtPath:path];
        NSString *why = !exists ? @"missing" : picture ? @"picture" : @"damaged";
        return file_entry(0, name, @{@"error": why});
    }
    uint64_t source = ++g_last_id;
    g_docs[@(source)] = doc;
    g_names[@(source)] = name;
    return describe(source);
}

static NSDictionary *unlock(uint64_t source, NSString *password) {
    PDFDocument *doc = g_docs[@(source)];
    if (!doc) return nil;
    BOOL was_shut = doc.isLocked;
    BOOL ok = password && [doc unlockWithPassword:password];
    NSMutableDictionary *entry = [describe(source) mutableCopy];
    // A JSON true or false, not 1 or 0, which the app would refuse.
    // A password that opens a shut file is right even when the file then stays locked against changes.
    entry[@"wrong"] = !ok || (!was_shut && [entry[@"locked"] boolValue]) ? @YES : @NO;
    return entry;
}

void cbw_pdfs_add(const uint8_t *bytes, uint64_t len) {
    NSArray<NSString *> *paths = [string_from(bytes, len) componentsSeparatedByString:@"\0"];
    dispatch_async(pdf_queue(), ^{
        NSMutableArray *files = [NSMutableArray array];
        for (NSString *path in paths) @autoreleasepool {
            if (path.length) [files addObject:open_file(path)];
        }
        finish(result_of(@"opened", @{@"files": files}));
    });
}

void cbw_pdfs_unlock(uint64_t source, const uint8_t *bytes, uint64_t len) {
    NSString *password = string_from(bytes, len);
    dispatch_async(pdf_queue(), ^{
        NSDictionary *entry = unlock(source, password);
        finish(result_of(@"opened", @{@"files": entry ? @[entry] : @[]}));
    });
}

void cbw_pdfs_reset(void) {
    dispatch_async(pdf_queue(), ^{
        [g_docs removeAllObjects];
        [g_names removeAllObjects];
        @synchronized (g_pixels) { [g_pixels removeAllObjects]; }
    });
}

#pragma mark - Marks

static NSFont *mark_font(BOOL script, double size) {
    NSFont *font = script ? [NSFont fontWithName:@"SnellRoundhand" size:size] : [NSFont fontWithName:@"Helvetica" size:size];
    return font ?: [NSFont systemFontOfSize:size];
}

static NSDictionary *text_style(BOOL script, double size, NSColor *color) {
    return @{NSFontAttributeName: mark_font(script, size), NSForegroundColorAttributeName: color};
}

double cbw_pdfs_text_shape(uint64_t script, const uint8_t *bytes, uint64_t len) {
    NSString *text = string_from(bytes, len);
    NSSize s = [text.length ? text : @" " sizeWithAttributes:text_style(script != 0, 100, NSColor.blackColor)];
    return s.height > 0 ? s.width / s.height : 1;
}

// One mark in its own upright frame, centered on 0,0 with y pointing down.
static void draw_mark(CGContextRef c, NSDictionary *m) {
    double w = [m[@"w"] doubleValue], h = [m[@"h"] doubleValue];
    NSString *kind = m[@"kind"];
    NSColor *ink = [NSColor colorWithSRGBRed:0.05 green:0.07 blue:0.25 alpha:1];
    if ([kind isEqual:@"draw"]) {
        CGContextSetStrokeColorWithColor(c, ink.CGColor);
        CGContextSetLineWidth(c, MAX(0.8, MIN(h, w) * 0.035));
        CGContextSetLineCap(c, kCGLineCapRound);
        CGContextSetLineJoin(c, kCGLineJoinRound);
        for (NSArray<NSNumber *> *p in m[@"strokes"]) {
            if (p.count < 2) continue;
            double x = p[0].doubleValue * w - w / 2, y = p[1].doubleValue * h - h / 2;
            CGContextMoveToPoint(c, x, y);
            // Curves through the middle of each step, with the drawn points as handles.
            for (NSUInteger i = 2; i + 1 < p.count; i += 2) {
                double nx = p[i].doubleValue * w - w / 2, ny = p[i + 1].doubleValue * h - h / 2;
                CGContextAddQuadCurveToPoint(c, x, y, (x + nx) / 2, (y + ny) / 2);
                x = nx;
                y = ny;
            }
            CGContextAddLineToPoint(c, x, y);
            CGContextStrokePath(c);
        }
        return;
    }
    NSString *text = m[@"text"];
    if (!text.length) return;
    BOOL script = [kind isEqual:@"script"];
    NSColor *color = script ? ink : NSColor.blackColor;
    double tall = [text sizeWithAttributes:text_style(script, 100, color)].height;
    NSDictionary *style = text_style(script, h * 100 / tall, color);
    NSSize s = [text sizeWithAttributes:style];
    NSGraphicsContext *old = NSGraphicsContext.currentContext;
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:YES];
    [text drawAtPoint:NSMakePoint(-s.width / 2, -s.height / 2) withAttributes:style];
    NSGraphicsContext.currentContext = old;
}

// Marks are placed in the space of the page as the file shows it, from its top left. This draws them
// in the page's own space, so they turn with the page later.
static void draw_marks(CGContextRef c, NSArray *marks, CGRect crop, NSInteger rotation) {
    double x = crop.origin.x, y = crop.origin.y, w = crop.size.width, h = crop.size.height;
    CGAffineTransform place;
    switch ((rotation % 360 + 360) % 360) {
        case 90: place = CGAffineTransformMake(0, 1, 1, 0, x, y); break;
        case 180: place = CGAffineTransformMake(-1, 0, 0, 1, x + w, y); break;
        case 270: place = CGAffineTransformMake(0, -1, -1, 0, x + w, y + h); break;
        default: place = CGAffineTransformMake(1, 0, 0, -1, x, y + h); break;
    }
    for (NSDictionary *m in marks) {
        CGContextSaveGState(c);
        CGContextConcatCTM(c, place);
        CGContextTranslateCTM(c, [m[@"cx"] doubleValue], [m[@"cy"] doubleValue]);
        CGContextRotateCTM(c, -[m[@"turn"] intValue] * M_PI_2);
        draw_mark(c, m);
        CGContextRestoreGState(c);
    }
}

#pragma mark - Building pages

// A one-page PDF of `size` points, drawn by `draw`.
static PDFDocument *one_page(CGRect media, void (^draw)(CGContextRef)) {
    NSMutableData *data = [NSMutableData data];
    CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData((__bridge CFMutableDataRef)data);
    CGContextRef c = CGPDFContextCreate(consumer, &media, NULL);
    CGPDFContextBeginPage(c, NULL);
    draw(c);
    CGPDFContextEndPage(c);
    CGPDFContextClose(c);
    CGContextRelease(c);
    CGDataConsumerRelease(consumer);
    return [[PDFDocument alloc] initWithData:data];
}

// A copy of page `spec` with its marks on it and its turn applied. Preview and saved file both come
// from here. `keep` holds documents that the returned page still needs.
static PDFPage *built_page(NSDictionary *spec, NSMutableArray *keep) {
    PDFPage *page = nil;
    NSArray *marks = spec[@"marks"];
    uint64_t source = [spec[@"source"] unsignedLongLongValue];
    if (!source) {
        // A blank sheet, to preview a mark on its own.
        CGRect media = CGRectMake(0, 0, [spec[@"w"] doubleValue], [spec[@"h"] doubleValue]);
        PDFDocument *blank = one_page(media, ^(CGContextRef c) { draw_marks(c, marks, media, 0); });
        [keep addObject:blank];
        return [blank pageAtIndex:0];
    }
    PDFDocument *doc = g_docs[@(source)];
    NSUInteger index = [spec[@"index"] unsignedIntegerValue];
    if (!doc || doc.isLocked || index >= doc.pageCount) return nil;
    PDFPage *original = [doc pageAtIndex:index];
    NSInteger rotation = original.rotation;
    if (!marks.count) {
        page = [original copy];
    } else {
        CGRect media = [original boundsForBox:kPDFDisplayBoxMediaBox], crop = [original boundsForBox:kPDFDisplayBoxCropBox];
        // Redrawn rather than annotated, so a signature cannot be dragged off. Text stays text.
        PDFDocument *drawn = one_page(media, ^(CGContextRef c) {
            CGContextSaveGState(c);
            CGContextDrawPDFPage(c, original.pageRef);
            CGContextRestoreGState(c);
            draw_marks(c, marks, crop, rotation);
        });
        [keep addObject:drawn];
        page = [drawn pageAtIndex:0];
        for (PDFDisplayBox box = kPDFDisplayBoxMediaBox; box <= kPDFDisplayBoxArtBox; box++)
            [page setBounds:[original boundsForBox:box] forBox:box];
        // Links, form fields and comments are not part of the drawing, so they move over.
        PDFPage *copy = [original copy];
        [keep addObject:copy];
        for (PDFAnnotation *a in copy.annotations.copy) {
            [copy removeAnnotation:a];
            [page addAnnotation:a];
        }
    }
    page.rotation = (rotation + [spec[@"turn"] integerValue] * 90) % 360;
    return page;
}

#pragma mark - Drawing

// RGBA pixels of a page fitted into max_w by max_h.
static NSData *draw_page(PDFPage *page, double max_w, double max_h, size_t *out_w, size_t *out_h) {
    NSSize s = shown_size(page);
    if (s.width <= 0 || s.height <= 0) return nil;
    double k = MIN(max_w / s.width, max_h / s.height);
    size_t w = (size_t)MAX(1, round(s.width * k)), h = (size_t)MAX(1, round(s.height * k));
    NSMutableData *pixels = [NSMutableData dataWithLength:w * h * 4];
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!c) return nil;
    // Opaque white first, so premultiplied and straight alpha are the same.
    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, w, h));
    CGContextScaleCTM(c, w / s.width, h / s.height);
    [page drawWithBox:kPDFDisplayBoxCropBox toContext:c];
    CGContextRelease(c);
    *out_w = w;
    *out_h = h;
    return pixels;
}

void cbw_pdfs_render(uint64_t token, uint64_t max_w, uint64_t max_h, const uint8_t *bytes, uint64_t len) {
    NSData *json = [NSData dataWithBytes:bytes length:len];
    dispatch_async(pdf_queue(), ^{
        @autoreleasepool {
            NSDictionary *spec = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
            NSMutableArray *keep = [NSMutableArray array];
            size_t w = 0, h = 0;
            PDFPage *page = built_page(spec, keep);
            NSData *pixels = page ? draw_page(page, max_w, max_h, &w, &h) : nil;
            if (pixels) @synchronized (g_pixels) { g_pixels[@(token)] = pixels; }
            finish(result_of(@"drawn", @{@"token": @(token), @"w": @(w), @"h": @(h)}));
        }
    });
}

uint64_t cbw_pdfs_take_pixels(uint64_t token, uint8_t *out, uint64_t cap) {
    pdf_queue();
    @synchronized (g_pixels) {
        NSData *pixels = g_pixels[@(token)];
        if (!pixels || pixels.length > cap) return 0;
        [pixels getBytes:out length:pixels.length];
        [g_pixels removeObjectForKey:@(token)];
        return pixels.length;
    }
}

#pragma mark - Saving

// Links that jump inside a file have to point at the new pages, or go away with the page they led to.
static void relink(PDFDocument *out, NSArray<NSDictionary *> *specs, NSDictionary<NSString *, PDFPage *> *moved) {
    for (NSUInteger i = 0; i < out.pageCount; i++) {
        uint64_t source = [specs[i][@"source"] unsignedLongLongValue];
        PDFDocument *doc = g_docs[@(source)];
        PDFPage *original = [doc pageAtIndex:[specs[i][@"index"] unsignedIntegerValue]];
        NSArray<PDFAnnotation *> *before = original.annotations, *after = [out pageAtIndex:i].annotations.copy;
        if (before.count != after.count) continue;
        for (NSUInteger a = 0; a < before.count; a++) {
            PDFDestination *to = [before[a].action isKindOfClass:PDFActionGoTo.class]
                ? ((PDFActionGoTo *)before[a].action).destination : before[a].destination;
            if (!to.page) continue;
            PDFPage *page = moved[[NSString stringWithFormat:@"%llu/%lu", source, [doc indexForPage:to.page]]];
            if (page) after[a].action = [[PDFActionGoTo alloc] initWithDestination:[[PDFDestination alloc] initWithPage:page atPoint:to.point]];
            else [[out pageAtIndex:i] removeAnnotation:after[a]];
        }
    }
}

static void copy_outline(PDFOutline *from, PDFOutline *to, PDFDocument *doc, uint64_t source, NSDictionary<NSString *, PDFPage *> *moved) {
    for (NSUInteger i = 0; i < from.numberOfChildren; i++) {
        PDFOutline *child = [from childAtIndex:i];
        PDFDestination *d = child.destination;
        PDFPage *page = d.page ? moved[[NSString stringWithFormat:@"%llu/%lu", source, [doc indexForPage:d.page]]] : nil;
        if (page) {
            PDFOutline *item = [PDFOutline new];
            item.label = child.label;
            item.destination = [[PDFDestination alloc] initWithPage:page atPoint:d.point];
            [to insertChild:item atIndex:to.numberOfChildren];
            copy_outline(child, item, doc, source, moved);
        } else {
            copy_outline(child, to, doc, source, moved);
        }
    }
}

// The new document, or nil when a page is missing or the user cancelled.
static PDFDocument *assemble(NSArray<NSDictionary *> *specs, NSMutableArray *keep) {
    PDFDocument *out = [PDFDocument new];
    NSMutableDictionary<NSString *, PDFPage *> *moved = [NSMutableDictionary dictionary];
    NSMutableSet *sources = [NSMutableSet set];
    for (NSDictionary *spec in specs) @autoreleasepool {
        if (atomic_load(&g_cancel)) return nil;
        PDFPage *page = built_page(spec, keep);
        if (!page) return nil;
        [out insertPage:page atIndex:out.pageCount];
        moved[[NSString stringWithFormat:@"%llu/%@", [spec[@"source"] unsignedLongLongValue], spec[@"index"]]] = [out pageAtIndex:out.pageCount - 1];
        [sources addObject:spec[@"source"]];
    }
    relink(out, specs, moved);
    if (sources.count == 1) {
        uint64_t source = [sources.anyObject unsignedLongLongValue];
        PDFDocument *doc = g_docs[@(source)];
        if (doc.outlineRoot.numberOfChildren) {
            PDFOutline *root = [PDFOutline new];
            copy_outline(doc.outlineRoot, root, doc, source, moved);
            if (root.numberOfChildren) out.outlineRoot = root;
        }
    }
    return out;
}

static NSString *temp_in(NSString *folder) {
    return [folder stringByAppendingPathComponent:[@".cbw-" stringByAppendingString:NSUUID.UUID.UUIDString]];
}

// Moves `temp` to "stem.ext", "stem 2.ext"... without ever replacing anything. Returns the path.
static NSString *place(NSString *temp, NSString *folder, NSString *stem, NSString *ext) {
    for (int n = 1; n < 1000; n++) {
        NSString *name = n == 1 ? [NSString stringWithFormat:@"%@.%@", stem, ext] : [NSString stringWithFormat:@"%@ %d.%@", stem, n, ext];
        NSString *path = [folder stringByAppendingPathComponent:name];
        if (renamex_np(temp.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_EXCL) == 0) return path;
        if (errno == ENOTSUP) {
            // Some disks cannot refuse to replace in one step, so look first.
            struct stat st;
            if (lstat(path.fileSystemRepresentation, &st) == 0) continue;
            return rename(temp.fileSystemRepresentation, path.fileSystemRepresentation) == 0 ? path : nil;
        }
        if (errno != EEXIST) return nil;
    }
    return nil;
}

static void drop_files(NSArray<NSString *> *paths) {
    for (NSString *path in paths) unlink(path.fileSystemRepresentation);
}

// Smaller pictures inside the PDF; text and drawings are left exactly as they are.
static QuartzFilter *shrink_filter(int level) {
    double quality = level == 1 ? 0.6 : level == 2 ? 0.4 : 0.25;
    int longest = level == 1 ? 2400 : level == 2 ? 1650 : 1100;
    return [QuartzFilter quartzFilterWithProperties:@{
        @"Name": @"Make smaller", @"FilterType": @1, @"Domains": @{@"Applications": @YES},
        @"FilterData": @{@"ColorSettings": @{@"ImageSettings": @{
            @"Compression Quality": @(quality), @"ImageCompression": @"ImageJPEGCompress",
            @"ImageScaleSettings": @{@"ImageScaleFactor": @0.0, @"ImageScaleInterpolate": @YES, @"ImageSizeMax": @(longest), @"ImageSizeMin": @0}}}}}];
}

static uint64_t file_size(NSString *path) {
    return [[NSFileManager.defaultManager attributesOfItemAtPath:path error:nil] fileSize];
}

static NSDictionary *failed(NSString *why) { return result_of(@"failed", @{@"problem": why}); }

static NSDictionary *stopped(void) { return atomic_load(&g_cancel) ? result_of(@"cancelled", @{}) : failed(@"page"); }

static NSDictionary *save_pdf(NSDictionary *job, NSString *path, NSString *password) {
    NSString *folder = path.stringByDeletingLastPathComponent, *stem = path.lastPathComponent;
    if ([stem.pathExtension.lowercaseString isEqual:@"pdf"]) stem = stem.stringByDeletingPathExtension;
    NSArray *specs = job[@"pages"];
    NSMutableArray *keep = [NSMutableArray array];
    PDFDocument *out = assemble(specs, keep);
    if (!out) return stopped();
    int level = [job[@"level"] intValue];
    uint64_t before = level ? out.dataRepresentation.length : 0;
    NSDictionary *options = @{};
    if (level) options = @{@"QuartzFilter": shrink_filter(level)};
    else if (password.length) options = @{PDFDocumentUserPasswordOption: password, PDFDocumentOwnerPasswordOption: password};
    NSString *temp = temp_in(folder);
    if (![out writeToURL:[NSURL fileURLWithPath:temp] withOptions:options] || !file_size(temp)) {
        drop_files(@[temp]);
        return failed(@"write");
    }
    uint64_t after = file_size(temp);
    // Under three in a hundred is not worth calling smaller.
    if (level && after * 100 >= before * 97) {
        drop_files(@[temp]);
        return result_of(@"not_smaller", @{@"before": @(before), @"after": @(after)});
    }
    NSString *placed = atomic_load(&g_cancel) ? nil : place(temp, folder, stem, @"pdf");
    if (!placed) {
        drop_files(@[temp]);
        return atomic_load(&g_cancel) ? result_of(@"cancelled", @{}) : failed(@"write");
    }
    return result_of(@"saved", @{@"name": placed.lastPathComponent, @"count": @1, @"before": @(before), @"after": @(after)});
}

// Writes one temporary file per part first, so a failure or cancel leaves nothing behind.
static NSDictionary *save_parts(NSDictionary *job, NSString *folder) {
    BOOL pictures = [job[@"mode"] isEqual:@"images"];
    BOOL jpeg = [job[@"format"] isEqual:@"jpg"];
    NSString *base = job[@"base"], *ext = !pictures ? @"pdf" : jpeg ? @"jpg" : @"png";
    NSArray *specs = job[@"pages"];
    NSUInteger every = pictures ? 1 : MAX(1, [job[@"every"] unsignedIntegerValue]);
    NSUInteger parts = (specs.count + every - 1) / every;
    int digits = (int)[NSString stringWithFormat:@"%lu", parts].length;
    NSMutableArray<NSString *> *temps = [NSMutableArray array], *stems = [NSMutableArray array], *done = [NSMutableArray array];
    for (NSUInteger i = 0; i < parts; i++) @autoreleasepool {
        NSArray *chunk = [specs subarrayWithRange:NSMakeRange(i * every, MIN(every, specs.count - i * every))];
        NSString *temp = temp_in(folder);
        [temps addObject:temp];
        [stems addObject:[NSString stringWithFormat:@"%@ %@ %0*lu", base, pictures || every == 1 ? @"page" : @"part", digits, i + 1]];
        NSMutableArray *keep = [NSMutableArray array];
        BOOL ok = NO;
        if (atomic_load(&g_cancel)) {
        } else if (!pictures) {
            PDFDocument *out = assemble(chunk, keep);
            ok = out && [out writeToURL:[NSURL fileURLWithPath:temp]] && file_size(temp);
        } else {
            PDFPage *page = built_page(chunk[0], keep);
            // 150 dots per inch, but never more than 5000 pixels on a side.
            NSSize s = page ? shown_size(page) : NSZeroSize;
            double k = MIN(150.0 / 72, 5000 / MAX(1, MAX(s.width, s.height)));
            size_t w = 0, h = 0;
            NSData *pixels = page ? draw_page(page, s.width * k, s.height * k, &w, &h) : nil;
            if (pixels) {
                CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
                CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                CGImageRef image = CGImageCreate(w, h, 8, 32, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast, provider, NULL, NO, kCGRenderingIntentDefault);
                CFStringRef type = (__bridge CFStringRef)(jpeg ? UTTypeJPEG : UTTypePNG).identifier;
                CGImageDestinationRef to = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:temp], type, 1, NULL);
                if (to) {
                    CGImageDestinationAddImage(to, image, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.9});
                    ok = CGImageDestinationFinalize(to) && file_size(temp);
                    CFRelease(to);
                }
                CGImageRelease(image);
                CGColorSpaceRelease(space);
                CGDataProviderRelease(provider);
            }
        }
        if (!ok) {
            drop_files(temps);
            return atomic_load(&g_cancel) ? result_of(@"cancelled", @{}) : failed(@"write");
        }
    }
    for (NSUInteger i = 0; i < parts; i++) {
        NSString *placed = atomic_load(&g_cancel) ? nil : place(temps[i], folder, stems[i], ext);
        if (!placed) {
            drop_files(done);
            drop_files(temps);
            return atomic_load(&g_cancel) ? result_of(@"cancelled", @{}) : failed(@"write");
        }
        [done addObject:placed];
    }
    return result_of(@"saved", @{@"name": folder.lastPathComponent, @"count": @(parts)});
}

static NSDictionary *run_save(NSDictionary *job, NSString *password) {
    if (![job[@"pages"] count]) return failed(@"page");
    return [job[@"mode"] isEqual:@"one"] ? save_pdf(job, job[@"path"], password) : save_parts(job, job[@"path"]);
}

void cbw_pdfs_save(const uint8_t *bytes, uint64_t len, const uint8_t *secret, uint64_t secret_len) {
    NSData *json = [NSData dataWithBytes:bytes length:len];
    NSString *password = secret_len ? string_from(secret, secret_len) : @"";
    atomic_store(&g_cancel, false);
    dispatch_async(pdf_queue(), ^{
        @autoreleasepool {
            finish(run_save([NSJSONSerialization JSONObjectWithData:json options:0 error:nil], password));
        }
    });
}

void cbw_pdfs_cancel(void) { atomic_store(&g_cancel, true); }

#pragma mark - Small things

static uint64_t copy_string(NSString *text, uint8_t *out, uint64_t cap) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length || data.length > cap) return 0;
    [data getBytes:out length:data.length];
    return data.length;
}

uint64_t cbw_pdfs_today(uint8_t *out, uint64_t cap) {
    return copy_string([NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterNoStyle], out, cap);
}

uint64_t cbw_pdfs_clipboard(uint8_t *out, uint64_t cap) {
    return copy_string([NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString], out, cap);
}
