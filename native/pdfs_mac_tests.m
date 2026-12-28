// Run: clang -fobjc-arc -Wall -Wextra -framework AppKit -framework IOKit -framework ImageIO -framework PDFKit -framework Quartz -framework UniformTypeIdentifiers native/pdfs_mac_tests.m -o build/pdfs_tests && build/pdfs_tests DIR
#include "shell_mac.m"
#include "pdfs_mac.m"
#include <mach/mach.h>

#define CHECK(...) do { if (!(__VA_ARGS__)) { fprintf(stderr, "failed: %s (line %d)\n", #__VA_ARGS__, __LINE__); exit(1); } } while (0)

static NSString *g_dir;

static NSString *at(NSString *name) { return [g_dir stringByAppendingPathComponent:name]; }

static void words(CGContextRef c, NSString *s, double x, double y, double size) {
    NSGraphicsContext *old = NSGraphicsContext.currentContext;
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:NO];
    [s drawAtPoint:NSMakePoint(x, y) withAttributes:@{NSFontAttributeName: [NSFont systemFontOfSize:size]}];
    NSGraphicsContext.currentContext = old;
}

// Pages that say "name page n", with a red square at the top left of the crop box.
static NSString *make_pdf(NSString *name, int pages, CGRect media, CGRect crop) {
    NSString *path = at([name stringByAppendingString:@".pdf"]);
    CGContextRef c = CGPDFContextCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], &media, NULL);
    for (int i = 0; i < pages; i++) @autoreleasepool {
        NSDictionary *info = @{(id)kCGPDFContextMediaBox: [NSData dataWithBytes:&media length:sizeof media],
                               (id)kCGPDFContextCropBox: [NSData dataWithBytes:&crop length:sizeof crop]};
        CGPDFContextBeginPage(c, (__bridge CFDictionaryRef)info);
        CGContextSetRGBFillColor(c, 1, 0, 0, 1);
        CGContextFillRect(c, CGRectMake(crop.origin.x, CGRectGetMaxY(crop) - 20, 20, 20));
        CGContextSetRGBFillColor(c, 0, 0, 0, 1);
        words(c, [NSString stringWithFormat:@"%@ page %d", name, i + 1], crop.origin.x + 40, crop.origin.y + 100, 14);
        CGPDFContextEndPage(c);
    }
    CGPDFContextClose(c);
    CGContextRelease(c);
    return path;
}

static void set_rotation(NSString *path, int degrees) {
    PDFDocument *d = [[PDFDocument alloc] initWithData:[NSData dataWithContentsOfFile:path]];
    [d pageAtIndex:0].rotation = degrees;
    CHECK([d writeToFile:path]);
}

// A sheet of scanned text at 300 dots per inch, saved without much compression.
static NSString *make_scan(void) {
    size_t w = 2550, h = 3300;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef b = CGBitmapContextCreate(NULL, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGContextSetRGBFillColor(b, 0.97, 0.96, 0.93, 1);
    CGContextFillRect(b, CGRectMake(0, 0, w, h));
    srandom(1);
    CGContextSetRGBFillColor(b, 0.5, 0.5, 0.45, 0.25);
    for (int i = 0; i < 40000; i++) CGContextFillRect(b, CGRectMake(random() % w, random() % h, 2, 2));
    CGContextSetRGBFillColor(b, 0, 0, 0, 1);
    for (int i = 0; i < 50; i++) words(b, [NSString stringWithFormat:@"Scanned line %d of an invoice, total 1234.56", i], 150, h - 200 - i * 60, 36);
    // Scanners write JPEG, so the sheet goes into the PDF as one.
    CGImageRef raw = CGBitmapContextCreateImage(b);
    NSMutableData *jpeg = [NSMutableData data];
    CGImageDestinationRef to = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)jpeg, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
    CGImageDestinationAddImage(to, raw, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.85});
    CHECK(CGImageDestinationFinalize(to));
    CFRelease(to);
    CGImageSourceRef reader = CGImageSourceCreateWithData((__bridge CFDataRef)jpeg, NULL);
    CGImageRef image = CGImageSourceCreateImageAtIndex(reader, 0, NULL);
    CFRelease(reader);
    CGImageRelease(raw);
    NSString *path = at(@"scan.pdf");
    CGRect media = CGRectMake(0, 0, 612, 792);
    CGContextRef c = CGPDFContextCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], &media, NULL);
    CGPDFContextBeginPage(c, NULL);
    CGContextDrawImage(c, media, image);
    words(c, @"Selectable caption", 50, 30, 12);
    CGPDFContextEndPage(c);
    CGPDFContextClose(c);
    CGContextRelease(c);
    CGImageRelease(image);
    CGContextRelease(b);
    CGColorSpaceRelease(space);
    return path;
}

// 40 by 20 as stored, red on the left; `orientation` says how to turn it.
static NSString *make_picture(NSString *name, int orientation) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef b = CGBitmapContextCreate(NULL, 40, 20, 8, 160, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGContextSetRGBFillColor(b, 0, 0, 1, 1);
    CGContextFillRect(b, CGRectMake(0, 0, 40, 20));
    CGContextSetRGBFillColor(b, 1, 0, 0, 1);
    CGContextFillRect(b, CGRectMake(0, 10, 10, 10)); // Top left of the stored picture.
    CGImageRef image = CGBitmapContextCreateImage(b);
    NSString *path = at(name);
    CGImageDestinationRef to = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
        (__bridge CFStringRef)([name hasSuffix:@"png"] ? UTTypePNG : UTTypeJPEG).identifier, 1, NULL);
    CGImageDestinationAddImage(to, image, (__bridge CFDictionaryRef)@{(id)kCGImagePropertyOrientation: @(orientation)});
    CHECK(CGImageDestinationFinalize(to));
    CFRelease(to);
    CGImageRelease(image);
    CGContextRelease(b);
    CGColorSpaceRelease(space);
    return path;
}

#define ON_QUEUE(...) dispatch_sync(pdf_queue(), ^{ __VA_ARGS__; })

static NSDictionary *open_now(NSString *path) {
    __block NSDictionary *entry;
    ON_QUEUE(entry = open_file(path));
    return entry;
}

static NSDictionary *unlock_now(NSNumber *source, NSString *password) {
    __block NSDictionary *entry;
    ON_QUEUE(entry = unlock(source.unsignedLongLongValue, password));
    return entry;
}

static NSDictionary *spec(NSNumber *source, int index, int turn, NSArray *marks) {
    return @{@"source": source, @"index": @(index), @"turn": @(turn), @"w": @0, @"h": @0, @"marks": marks};
}

static NSDictionary *mark(NSString *kind, double cx, double cy, double w, double h, int turn, NSString *text) {
    NSArray *strokes = [kind isEqual:@"draw"] ? @[@[@0, @0, @1, @1], @[@0, @1, @1, @0]] : @[];
    return @{@"id": @1, @"kind": kind, @"cx": @(cx), @"cy": @(cy), @"w": @(w), @"h": @(h), @"turn": @(turn), @"strokes": strokes, @"text": text};
}

static NSDictionary *save_now(NSString *mode, NSString *path, NSArray *pages, NSDictionary *more, NSString *password) {
    NSMutableDictionary *job = [@{@"mode": mode, @"path": path, @"base": @"Doc", @"format": @"png", @"level": @0, @"every": @1, @"pages": pages} mutableCopy];
    [job addEntriesFromDictionary:more];
    atomic_store(&g_cancel, false);
    __block NSDictionary *r;
    ON_QUEUE(r = run_save(job, password));
    return r;
}

static PDFDocument *read_pdf(NSString *path) { return [[PDFDocument alloc] initWithData:[NSData dataWithContentsOfFile:path]]; }

static NSString *text_of(PDFDocument *d, int i) {
    return [[d pageAtIndex:i].string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSSet *listing(NSString *folder) {
    return [NSSet setWithArray:[NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil]];
}

static NSString *folder(NSString *name) {
    NSString *path = at(name);
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]);
    return path;
}

// Pixels of a page spec, drawn the way the app's preview is.
static NSData *preview(NSDictionary *page, size_t *w, size_t *h, double box) {
    __block NSData *pixels;
    ON_QUEUE(
        NSMutableArray *keep = [NSMutableArray array];
        PDFPage *built = built_page(page, keep);
        pixels = built ? draw_page(built, box, box, w, h) : nil;
    );
    return pixels;
}

static NSData *pixels_of_file(NSString *path, int index, size_t *w, size_t *h, double box) {
    PDFDocument *d = read_pdf(path);
    return draw_page([d pageAtIndex:index], box, box, w, h);
}

static uint32_t rgb(NSData *pixels, size_t w, size_t x, size_t y) {
    const uint8_t *p = (const uint8_t *)pixels.bytes + (y * w + x) * 4;
    return (uint32_t)p[0] << 16 | p[1] << 8 | p[2];
}

// Pixels that differ by more than a little.
static size_t differences(NSData *a, NSData *b) {
    CHECK(a.length == b.length);
    const uint8_t *x = a.bytes, *y = b.bytes;
    size_t n = 0;
    for (size_t i = 0; i < a.length; i += 4)
        if (abs(x[i] - y[i]) > 40 || abs(x[i + 1] - y[i + 1]) > 40 || abs(x[i + 2] - y[i + 2]) > 40) n++;
    return n;
}

static uint64_t footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    CHECK(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS);
    return info.phys_footprint;
}

static NSDictionary *next_result(void) {
    for (int i = 0; i < 1200; i++) {
        if (cbw_shell_next_event() == CBW_EV_PDFS) {
            NSMutableData *out = [NSMutableData dataWithLength:cbw_pdfs_result_len()];
            CHECK(cbw_pdfs_take_result(out.mutableBytes, out.length) == out.length);
            return [NSJSONSerialization JSONObjectWithData:out options:0 error:nil];
        }
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    CHECK(!"no result");
    return nil;
}

static BOOL is_red(uint32_t c) { return (c >> 16) > 200 && (c >> 8 & 255) < 80 && (c & 255) < 80; }
static BOOL is_blue(uint32_t c) { return (c >> 16) < 80 && (c >> 8 & 255) < 80 && (c & 255) > 180; }

int main(int argc, char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        CHECK(cbw_shell_start() >= 0);
        CHECK(argc > 1);
        g_dir = @(argv[1]);
        [NSFileManager.defaultManager removeItemAtPath:g_dir error:nil];
        folder(@"");

        CGRect letter = CGRectMake(0, 0, 612, 792), cropped = CGRectMake(50, 70, 400, 600);
        NSString *a = make_pdf(@"alpha", 3, letter, letter);
        NSString *b = make_pdf(@"beta", 2, CGRectMake(0, 0, 300, 200), CGRectMake(0, 0, 300, 200));
        NSString *odd = make_pdf(@"odd", 1, letter, cropped);
        set_rotation(odd, 90);
        NSString *scan = make_scan();
        NSData *a_before = [NSData dataWithContentsOfFile:a], *b_before = [NSData dataWithContentsOfFile:b];
        NSData *odd_before = [NSData dataWithContentsOfFile:odd], *scan_before = [NSData dataWithContentsOfFile:scan];

        // A link to another page, a web link and an outline.
        NSString *linked = at(@"linked.pdf");
        {
            PDFDocument *d = read_pdf(a);
            PDFAnnotation *jump = [[PDFAnnotation alloc] initWithBounds:CGRectMake(40, 300, 100, 20) forType:PDFAnnotationSubtypeLink withProperties:nil];
            jump.action = [[PDFActionGoTo alloc] initWithDestination:[[PDFDestination alloc] initWithPage:[d pageAtIndex:2] atPoint:CGPointMake(0, 700)]];
            [[d pageAtIndex:0] addAnnotation:jump];
            PDFAnnotation *web = [[PDFAnnotation alloc] initWithBounds:CGRectMake(40, 260, 100, 20) forType:PDFAnnotationSubtypeLink withProperties:nil];
            web.URL = [NSURL URLWithString:@"https://example.com/"];
            [[d pageAtIndex:0] addAnnotation:web];
            PDFOutline *root = [PDFOutline new];
            for (int i = 0; i < 3; i++) {
                PDFOutline *item = [PDFOutline new];
                item.label = [NSString stringWithFormat:@"Chapter %d", i + 1];
                item.destination = [[PDFDestination alloc] initWithPage:[d pageAtIndex:i] atPoint:CGPointMake(0, 700)];
                [root insertChild:item atIndex:i];
            }
            d.outlineRoot = root;
            CHECK([d writeToFile:linked]);
        }

        NSDictionary *fa = open_now(a), *fb = open_now(b), *fodd = open_now(odd), *fl = open_now(linked), *fs = open_now(scan);
        CHECK([fa[@"sizes"] count] == 6 && [fa[@"error"] length] == 0 && ![fa[@"locked"] boolValue]);
        CHECK([fodd[@"sizes"] isEqual:(@[@600, @400])]);
        CHECK([fb[@"sizes"] isEqual:(@[@300, @200, @300, @200])]);

        // Order, turns and deletion, checked by the words on each page.
        NSString *out = folder(@"out");
        NSDictionary *r = save_now(@"one", [out stringByAppendingPathComponent:@"mixed.pdf"],
            @[spec(fb[@"id"], 1, 0, @[]), spec(fa[@"id"], 2, 1, @[]), spec(fa[@"id"], 0, 0, @[])], @{}, @"");
        CHECK([r[@"kind"] isEqual:@"saved"] && [r[@"name"] isEqual:@"mixed.pdf"]);
        PDFDocument *d = read_pdf([out stringByAppendingPathComponent:@"mixed.pdf"]);
        CHECK(d.pageCount == 3 && !d.isEncrypted);
        CHECK([text_of(d, 0) isEqual:@"beta page 2"] && [text_of(d, 1) isEqual:@"alpha page 3"] && [text_of(d, 2) isEqual:@"alpha page 1"]);
        CHECK([d pageAtIndex:1].rotation == 90 && [d pageAtIndex:0].rotation == 0);
        CHECK(NSEqualSizes([[d pageAtIndex:0] boundsForBox:kPDFDisplayBoxMediaBox].size, NSMakeSize(300, 200)));

        // Saving again never replaces: it takes the next name. The same goes for a source's own name,
        // and for a link that points at a source.
        NSData *first = [NSData dataWithContentsOfFile:[out stringByAppendingPathComponent:@"mixed.pdf"]];
        r = save_now(@"one", [out stringByAppendingPathComponent:@"mixed.pdf"], @[spec(fa[@"id"], 0, 0, @[])], @{}, @"");
        CHECK([r[@"name"] isEqual:@"mixed 2.pdf"] && [[NSData dataWithContentsOfFile:[out stringByAppendingPathComponent:@"mixed.pdf"]] isEqual:first]);
        r = save_now(@"one", a, @[spec(fa[@"id"], 1, 0, @[])], @{}, @"");
        CHECK([r[@"name"] isEqual:@"alpha 2.pdf"] && [[NSData dataWithContentsOfFile:a] isEqual:a_before]);
        CHECK(symlink(a.fileSystemRepresentation, [out stringByAppendingPathComponent:@"link.pdf"].fileSystemRepresentation) == 0);
        CHECK(link(a.fileSystemRepresentation, [out stringByAppendingPathComponent:@"hard.pdf"].fileSystemRepresentation) == 0);
        CHECK(symlink("/nowhere", [out stringByAppendingPathComponent:@"dangling.pdf"].fileSystemRepresentation) == 0);
        for (NSString *name in @[@"link", @"hard", @"dangling"]) {
            r = save_now(@"one", [out stringByAppendingPathComponent:[name stringByAppendingString:@".pdf"]], @[spec(fb[@"id"], 0, 0, @[])], @{}, @"");
            CHECK([r[@"name"] isEqual:[name stringByAppendingString:@" 2.pdf"]]);
        }
        CHECK([[NSData dataWithContentsOfFile:a] isEqual:a_before]);

        // Links follow their pages, or go away with them; the outline is kept for one file.
        r = save_now(@"one", [out stringByAppendingPathComponent:@"links.pdf"],
            @[spec(fl[@"id"], 2, 0, @[]), spec(fl[@"id"], 0, 0, @[]), spec(fl[@"id"], 1, 0, @[])], @{}, @"");
        d = read_pdf([out stringByAppendingPathComponent:@"links.pdf"]);
        NSArray<PDFAnnotation *> *links = [d pageAtIndex:1].annotations;
        CHECK(links.count == 2);
        PDFDestination *to = [links[0].action isKindOfClass:PDFActionGoTo.class] ? ((PDFActionGoTo *)links[0].action).destination : links[0].destination;
        CHECK([d indexForPage:to.page] == 0 && [links[1].URL.absoluteString isEqual:@"https://example.com/"]);
        CHECK(d.outlineRoot.numberOfChildren == 3 && [d indexForPage:[d.outlineRoot childAtIndex:2].destination.page] == 0);
        r = save_now(@"one", [out stringByAppendingPathComponent:@"cut.pdf"], @[spec(fl[@"id"], 0, 0, @[]), spec(fl[@"id"], 1, 0, @[])], @{}, @"");
        d = read_pdf([out stringByAppendingPathComponent:@"cut.pdf"]);
        CHECK([d pageAtIndex:0].annotations.count == 1 && d.outlineRoot.numberOfChildren == 2);

        // Marks land in the saved file where the preview shows them, on a turned and cropped page too.
        NSArray *sources = @[fa[@"id"], fodd[@"id"]];
        for (NSNumber *source in sources) for (int turn = 0; turn < 4; turn++) for (int made = 0; made < 4; made += 3) @autoreleasepool {
            NSArray *marks = @[mark(@"draw", 150, 100, 120, 60, made, @""), mark(@"text", 200, 250, 150, 30, made, @"Signed here"),
                               mark(@"script", 120, 320, 150, 40, made, @"Ada Lovelace")];
            NSDictionary *page = spec(source, 0, turn, marks);
            NSString *name = [NSString stringWithFormat:@"m %@ %d %d.pdf", source, turn, made];
            CHECK([save_now(@"one", [out stringByAppendingPathComponent:name], @[page], @{}, @"")[@"kind"] isEqual:@"saved"]);
            size_t w = 0, h = 0, w2 = 0, h2 = 0, w3 = 0, h3 = 0;
            NSData *shown = preview(page, &w, &h, 800), *saved = pixels_of_file([out stringByAppendingPathComponent:name], 0, &w2, &h2, 800);
            NSData *plain = preview(spec(source, 0, turn, @[]), &w3, &h3, 800);
            CHECK(w == w2 && h == h2 && w == w3 && h == h3);
            CHECK(differences(shown, saved) < 40 && differences(shown, plain) > 800);
            PDFDocument *m = read_pdf([out stringByAppendingPathComponent:name]);
            CHECK([text_of(m, 0) containsString:@"page 1"] && [text_of(m, 0) containsString:@"Signed here"]);
            CHECK(NSEqualRects([[m pageAtIndex:0] boundsForBox:kPDFDisplayBoxCropBox], [[read_pdf(source == fa[@"id"] ? a : odd) pageAtIndex:0] boundsForBox:kPDFDisplayBoxCropBox]));
        }
        // And in the right place: a cross drawn at a known spot of the page as the file shows it. The
        // odd page is 600 by 400 as shown; turned once more here, (150,100) is at (300,150).
        {
            NSString *path = [out stringByAppendingPathComponent:@"spot.pdf"];
            save_now(@"one", path, @[spec(fodd[@"id"], 0, 1, @[mark(@"draw", 150, 100, 100, 60, 0, @"")])], @{}, @"");
            size_t w = 0, h = 0;
            NSData *p = pixels_of_file(path, 0, &w, &h, 600);
            CHECK(w == 400 && h == 600);
            BOOL ink = NO;
            for (int dx = -2; dx <= 2; dx++) ink |= (rgb(p, w, 300 + dx, 150) & 255) < 150 && (rgb(p, w, 300 + dx, 150) >> 16) < 100;
            CHECK(ink && rgb(p, w, 300, 250) == 0xffffff);
        }

        // The changed pixels are inside the box the app outlines, on every turn, and keep their shape.
        for (NSDictionary *file in @[fa, fodd]) for (int turn = 0; turn < 4; turn++) for (int made = 0; made < 4; made++) @autoreleasepool {
            double pw = [file[@"sizes"][0] doubleValue], ph = [file[@"sizes"][1] doubleValue], cx = 150, cy = 100, mw = 120, mh = 40;
            size_t w = 0, h = 0, w2 = 0, h2 = 0;
            NSData *with = preview(spec(file[@"id"], 0, turn, @[mark(@"draw", cx, cy, mw, mh, made, @"")]), &w, &h, 800);
            NSData *without = preview(spec(file[@"id"], 0, turn, @[]), &w2, &h2, 800);
            // Page.to_view and Page.box_of in pdfs.blood.
            double x = turn == 1 ? ph - cy : turn == 2 ? pw - cx : turn == 3 ? cy : cx;
            double y = turn == 1 ? cx : turn == 2 ? ph - cy : turn == 3 ? pw - cx : cy;
            double bw = (turn + 4 - made) % 2 ? mh : mw, bh = (turn + 4 - made) % 2 ? mw : mh;
            double k = (double)w / (turn % 2 ? ph : pw);
            double l = 1e9, t = 1e9, r2 = 0, b2 = 0;
            const uint8_t *p = with.bytes, *q = without.bytes;
            for (size_t j = 0; j < h; j++) for (size_t i = 0; i < w; i++) {
                size_t at4 = (j * w + i) * 4;
                if (abs(p[at4] - q[at4]) < 60 && abs(p[at4 + 1] - q[at4 + 1]) < 60) continue;
                l = MIN(l, i); t = MIN(t, j); r2 = MAX(r2, i); b2 = MAX(b2, j);
            }
            CHECK(l >= (x - bw / 2) * k - 4 && r2 <= (x + bw / 2) * k + 4 && t >= (y - bh / 2) * k - 4 && b2 <= (y + bh / 2) * k + 4);
            CHECK(r2 - l > bw * k * 0.9 && b2 - t > bh * k * 0.9);
        }

        // Links survive on a page that was signed.
        r = save_now(@"one", [out stringByAppendingPathComponent:@"signed links.pdf"],
            @[spec(fl[@"id"], 0, 0, @[mark(@"text", 200, 250, 150, 30, 0, @"Seen")]), spec(fl[@"id"], 2, 0, @[])], @{}, @"");
        d = read_pdf([out stringByAppendingPathComponent:@"signed links.pdf"]);
        links = [d pageAtIndex:0].annotations;
        CHECK(links.count == 2);
        to = [links[0].action isKindOfClass:PDFActionGoTo.class] ? ((PDFActionGoTo *)links[0].action).destination : links[0].destination;
        CHECK([d indexForPage:to.page] == 1 && links[0].userName.length == 0);

        // Form fields keep their values, also on a signed page.
        NSString *form = at(@"form.pdf");
        {
            PDFDocument *fd = read_pdf(a);
            PDFAnnotation *field = [[PDFAnnotation alloc] initWithBounds:CGRectMake(100, 300, 150, 24) forType:PDFAnnotationSubtypeWidget withProperties:nil];
            field.widgetFieldType = PDFAnnotationWidgetSubtypeText;
            field.fieldName = @"name";
            field.widgetStringValue = @"Ada";
            [[fd pageAtIndex:0] addAnnotation:field];
            CHECK([fd writeToFile:form]);
        }
        NSDictionary *fform = open_now(form);
        for (NSArray *marks in @[@[], @[mark(@"text", 200, 250, 150, 30, 0, @"Seen")]]) {
            r = save_now(@"one", [out stringByAppendingPathComponent:@"form out.pdf"], @[spec(fform[@"id"], 0, 0, marks)], @{}, @"");
            PDFDocument *fd = read_pdf([out stringByAppendingPathComponent:r[@"name"]]);
            CHECK([fd pageAtIndex:0].annotations.count == 1 && [[fd pageAtIndex:0].annotations[0].widgetStringValue isEqual:@"Ada"]);
        }

        // Passwords: AES, needed to open, and a wrong one fails.
        r = save_now(@"one", [out stringByAppendingPathComponent:@"locked.pdf"], @[spec(fa[@"id"], 0, 0, @[])], @{}, @"tr0ub4dor 3&");
        CHECK([r[@"kind"] isEqual:@"saved"]);
        NSString *locked = [out stringByAppendingPathComponent:@"locked.pdf"];
        d = read_pdf(locked);
        CHECK(d.isEncrypted && d.isLocked && ![d unlockWithPassword:@""] && ![d unlockWithPassword:@"wrong"] && d.isLocked);
        CHECK([[NSData dataWithContentsOfFile:locked] rangeOfData:[@"/AESV" dataUsingEncoding:NSASCIIStringEncoding] options:0
            range:NSMakeRange(0, [NSData dataWithContentsOfFile:locked].length)].location != NSNotFound);
        NSDictionary *fk = open_now(locked);
        CHECK([fk[@"locked"] boolValue] && ![fk[@"restricted"] boolValue] && [fk[@"sizes"] count] == 0);
        CHECK(preview(spec(fk[@"id"], 0, 0, @[]), &(size_t){0}, &(size_t){0}, 100) == nil);
        CHECK([unlock_now(fk[@"id"], @"nope")[@"wrong"] boolValue]);
        // The app only takes true and false for these.
        NSDictionary *again = unlock_now(fk[@"id"], @"nope");
        for (NSString *key in @[@"wrong", @"locked", @"restricted"]) CHECK(CFGetTypeID((__bridge CFTypeRef)again[key]) == CFBooleanGetTypeID());
        NSDictionary *open = unlock_now(fk[@"id"], @"tr0ub4dor 3&");
        CHECK(![open[@"locked"] boolValue] && ![open[@"wrong"] boolValue] && [open[@"sizes"] count] == 2);
        // Saved without a password once it was opened with it.
        r = save_now(@"one", [out stringByAppendingPathComponent:@"free.pdf"], @[spec(fk[@"id"], 0, 0, @[])], @{}, @"");
        d = read_pdf([out stringByAppendingPathComponent:@"free.pdf"]);
        CHECK(!d.isEncrypted && [text_of(d, 0) isEqual:@"alpha page 1"]);

        // A file its author locked against changes needs the owner password.
        NSString *owned = at(@"owned.pdf");
        CHECK([read_pdf(a) writeToFile:owned withOptions:@{PDFDocumentOwnerPasswordOption: @"boss", PDFDocumentAccessPermissionsOption: @0}]);
        NSDictionary *fo = open_now(owned);
        CHECK([fo[@"locked"] boolValue] && [fo[@"restricted"] boolValue]);
        CHECK([unlock_now(fo[@"id"], @"guess")[@"wrong"] boolValue]);
        CHECK(![unlock_now(fo[@"id"], @"boss")[@"locked"] boolValue]);
        r = save_now(@"one", [out stringByAppendingPathComponent:@"owned out.pdf"], @[spec(fo[@"id"], 0, 1, @[])], @{}, @"");
        d = read_pdf([out stringByAppendingPathComponent:@"owned out.pdf"]);
        CHECK([d pageAtIndex:0].rotation == 90 && !d.isEncrypted);

        // With both an open password and restrictions, the open one is right but not enough.
        NSString *both = at(@"both.pdf");
        CHECK([read_pdf(a) writeToFile:both withOptions:@{PDFDocumentUserPasswordOption: @"open", PDFDocumentOwnerPasswordOption: @"boss", PDFDocumentAccessPermissionsOption: @0}]);
        NSDictionary *f2 = open_now(both);
        CHECK([f2[@"locked"] boolValue]);
        NSDictionary *half = unlock_now(f2[@"id"], @"open");
        CHECK([half[@"locked"] boolValue] && [half[@"restricted"] boolValue] && ![half[@"wrong"] boolValue]);
        CHECK([unlock_now(f2[@"id"], @"guess")[@"wrong"] boolValue]);
        NSDictionary *whole = unlock_now(f2[@"id"], @"boss");
        CHECK(![whole[@"locked"] boolValue] && ![whole[@"wrong"] boolValue] && [whole[@"sizes"] count] == 6);

        // Damaged, empty, missing and not a PDF at all.
        NSString *broken = at(@"broken.pdf"), *empty = at(@"empty.pdf"), *fake = at(@"fake.png");
        [[@"%PDF-1.7\nnonsense" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:broken atomically:YES];
        [[NSData data] writeToFile:empty atomically:YES];
        [[@"hello" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:fake atomically:YES];
        CHECK([open_now(broken)[@"error"] isEqual:@"damaged"] && [open_now(empty)[@"error"] isEqual:@"damaged"]);
        CHECK([open_now(at(@"nope.pdf"))[@"error"] isEqual:@"missing"] && [open_now(fake)[@"error"] isEqual:@"picture"]);

        // Pictures become pages the right way up, as long as a sheet of paper.
        double paper = [[NSLocale.currentLocale objectForKey:NSLocaleUsesMetricSystem] boolValue] ? 842 : 792;
        // Where the stored top left (red) ends up, for each EXIF orientation: x and y from 0 to 1.
        double spots[9][2] = {{0}, {0, 0}, {1, 0}, {1, 1}, {0, 1}, {0, 0}, {1, 0}, {1, 1}, {0, 1}};
        for (int o = 1; o <= 8; o++) @autoreleasepool {
            NSDictionary *f = open_now(make_picture([NSString stringWithFormat:@"p%d.jpg", o], o));
            double w = [f[@"sizes"][0] doubleValue], h = [f[@"sizes"][1] doubleValue];
            CHECK(fabs(MAX(w, h) - paper) < 1 && (o >= 5 ? h > w : w > h));
            size_t pw = 0, ph = 0;
            NSData *p = preview(spec(f[@"id"], 0, 0, @[]), &pw, &ph, 400);
            double sideways = o >= 5;
            size_t x = spots[o][0] > 0 ? pw - 15 : 15, y = spots[o][1] > 0 ? ph - 15 : 15;
            (void)sideways;
            CHECK(is_red(rgb(p, pw, x, y)) && is_blue(rgb(p, pw, pw / 2, ph / 2)));
        }
        {
            CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef b3 = CGBitmapContextCreate(NULL, 4032, 3024, 8, 4032 * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
            srandom(2);
            for (int i = 0; i < 400000; i++) {
                double shade = random() % 100 / 100.0;
                CGContextSetRGBFillColor(b3, shade, 1 - shade, 0.5, 0.2);
                CGContextFillRect(b3, CGRectMake(random() % 4032, random() % 3024, 3, 3));
            }
            CGImageRef photo = CGBitmapContextCreateImage(b3);
            for (NSString *name in @[@"photo.jpg", @"photo.heic"]) {
                NSString *path = at(name);
                CGImageDestinationRef to = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                    (__bridge CFStringRef)([name hasSuffix:@"jpg"] ? UTTypeJPEG : UTTypeHEIC).identifier, 1, NULL);
                CGImageDestinationAddImage(to, photo, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.85});
                CHECK(CGImageDestinationFinalize(to));
                CFRelease(to);
                uint64_t in = [NSData dataWithContentsOfFile:path].length, made = picture_pdf(path).length;
                fprintf(stderr, "%s %llu -> pdf %llu\n", name.UTF8String, in, made);
                CHECK(made < ([name hasSuffix:@"jpg"] ? in * 11 / 10 : in * 3));
            }
            CGImageRelease(photo);
            CGContextRelease(b3);
            CGColorSpaceRelease(space);
        }
        NSDictionary *png = open_now(make_picture(@"q.png", 1));
        CHECK([png[@"sizes"] count] == 2);

        // Making it smaller: much smaller for a scan, text still selectable, and honest when it cannot.
        NSString *small = folder(@"small");
        uint64_t last = UINT64_MAX;
        for (int level = 1; level <= 3; level++) {
            r = save_now(@"one", [small stringByAppendingPathComponent:@"s.pdf"], @[spec(fs[@"id"], 0, 0, @[])], @{@"level": @(level)}, @"");
            fprintf(stderr, "level %d: %s %llu -> %llu\n", level, [r[@"kind"] UTF8String], [r[@"before"] unsignedLongLongValue], [r[@"after"] unsignedLongLongValue]);
            CHECK([r[@"kind"] isEqual:@"saved"]);
            PDFDocument *sd = read_pdf([small stringByAppendingPathComponent:r[@"name"]]);
            CHECK([text_of(sd, 0) isEqual:@"Selectable caption"] && [r[@"after"] unsignedLongLongValue] < [r[@"before"] unsignedLongLongValue]);
            CHECK([r[@"after"] unsignedLongLongValue] < last);
            last = [r[@"after"] unsignedLongLongValue];
        }
        CHECK(last < scan_before.length / 3);
        NSSet *before = listing(small);
        r = save_now(@"one", [small stringByAppendingPathComponent:@"t.pdf"], @[spec(fa[@"id"], 0, 0, @[]), spec(fa[@"id"], 1, 0, @[])], @{@"level": @3}, @"");
        CHECK([r[@"kind"] isEqual:@"not_smaller"] && [listing(small) isEqual:before]);

        // Splitting: every page or every few, without replacing what is there.
        NSString *split = folder(@"split");
        [a_before writeToFile:[split stringByAppendingPathComponent:@"Doc page 1.pdf"] atomically:YES];
        NSArray *three = @[spec(fa[@"id"], 0, 0, @[]), spec(fa[@"id"], 1, 0, @[]), spec(fa[@"id"], 2, 0, @[])];
        r = save_now(@"split", split, three, @{}, @"");
        CHECK([r[@"count"] intValue] == 3 && [[NSData dataWithContentsOfFile:[split stringByAppendingPathComponent:@"Doc page 1.pdf"]] isEqual:a_before]);
        CHECK([text_of(read_pdf([split stringByAppendingPathComponent:@"Doc page 1 2.pdf"]), 0) isEqual:@"alpha page 1"]);
        CHECK([text_of(read_pdf([split stringByAppendingPathComponent:@"Doc page 3.pdf"]), 0) isEqual:@"alpha page 3"]);
        r = save_now(@"split", split, three, @{@"every": @2}, @"");
        CHECK([r[@"count"] intValue] == 2 && read_pdf([split stringByAppendingPathComponent:@"Doc part 1.pdf"]).pageCount == 2);
        CHECK(listing(split).count == 6);

        // Pictures of pages.
        NSString *pics = folder(@"pics");
        r = save_now(@"images", pics, @[spec(fb[@"id"], 0, 0, @[]), spec(fb[@"id"], 1, 1, @[])], @{}, @"");
        CHECK([r[@"count"] intValue] == 2);
        NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:[NSData dataWithContentsOfFile:[pics stringByAppendingPathComponent:@"Doc page 2.png"]]];
        CHECK(rep.pixelsWide == 417 && rep.pixelsHigh == 625);
        r = save_now(@"images", pics, @[spec(fb[@"id"], 0, 0, @[])], @{@"format": @"jpg"}, @"");
        CHECK([listing(pics) containsObject:@"Doc page 1.jpg"]);

        // Failure and cancel leave nothing behind, hidden files included.
        NSString *none = folder(@"none");
        r = save_now(@"split", none, @[spec(fa[@"id"], 0, 0, @[]), spec(fa[@"id"], 99, 0, @[])], @{}, @"");
        CHECK([r[@"kind"] isEqual:@"failed"] && listing(none).count == 0);
        r = save_now(@"one", [none stringByAppendingPathComponent:@"x.pdf"], @[spec(@999, 0, 0, @[])], @{}, @"");
        CHECK([r[@"kind"] isEqual:@"failed"] && listing(none).count == 0);
        CHECK(chmod(none.fileSystemRepresentation, 0500) == 0);
        for (NSString *mode in @[@"one", @"split", @"images"]) {
            r = save_now(mode, [mode isEqual:@"one"] ? [none stringByAppendingPathComponent:@"x.pdf"] : none, three, @{}, @"");
            CHECK([r[@"kind"] isEqual:@"failed"] && [r[@"problem"] isEqual:@"write"]);
        }
        CHECK(chmod(none.fileSystemRepresentation, 0700) == 0 && listing(none).count == 0);

        // Large files: 500 pages open quickly, cancel stops a split, and drawing does not pile up memory.
        NSString *big = make_pdf(@"big", 500, letter, letter);
        NSDate *start = NSDate.date;
        NSDictionary *fbig = open_now(big);
        fprintf(stderr, "opened 500 pages in %.2f s\n", -start.timeIntervalSinceNow);
        CHECK([fbig[@"sizes"] count] == 1000);
        NSMutableArray *all = [NSMutableArray array];
        for (int i = 0; i < 500; i++) [all addObject:spec(fbig[@"id"], i, 0, @[])];
        NSString *stopped_in = folder(@"stopped");
        NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"mode": @"split", @"path": stopped_in, @"base": @"Doc", @"format": @"png", @"level": @0, @"every": @1, @"pages": all} options:0 error:nil];
        cbw_pdfs_save(json.bytes, json.length, NULL, 0);
        usleep(100000);
        cbw_pdfs_cancel();
        NSDictionary *got = next_result();
        CHECK([got[@"kind"] isEqual:@"cancelled"] && listing(stopped_in).count == 0);

        uint64_t settled = 0;
        for (int i = 0; i < 1500; i++) @autoreleasepool {
            if (i == 500) settled = footprint();
            size_t w = 0, h = 0;
            CHECK(preview(spec(fbig[@"id"], i % 500, 0, @[]), &w, &h, 360));
        }
        uint64_t after = footprint();
        fprintf(stderr, "memory after 500 drawings %llu MB, after 1500 %llu MB\n", settled >> 20, after >> 20);
        CHECK(after < settled + (40 << 20));

        // The real entry points: open, draw, take the pixels once.
        cbw_pdfs_reset();
        NSString *two = [NSString stringWithFormat:@"%@\0%@", a, b];
        NSData *paths = [two dataUsingEncoding:NSUTF8StringEncoding];
        cbw_pdfs_add(paths.bytes, paths.length);
        got = next_result();
        CHECK([got[@"kind"] isEqual:@"opened"] && [got[@"files"] count] == 2);
        NSData *one = [NSJSONSerialization dataWithJSONObject:spec(got[@"files"][0][@"id"], 0, 0, @[]) options:0 error:nil];
        cbw_pdfs_render(42, 200, 360, one.bytes, one.length);
        got = next_result();
        CHECK([got[@"kind"] isEqual:@"drawn"] && [got[@"w"] intValue] == 200);
        NSMutableData *pixels = [NSMutableData dataWithLength:[got[@"w"] intValue] * [got[@"h"] intValue] * 4];
        CHECK(cbw_pdfs_take_pixels(42, pixels.mutableBytes, pixels.length) == pixels.length);
        CHECK(cbw_pdfs_take_pixels(42, pixels.mutableBytes, pixels.length) == 0);
        CHECK(is_red(rgb(pixels, 200, 3, 3)));

        uint8_t date[64];
        CHECK(cbw_pdfs_today(date, sizeof date) > 0);
        CHECK(cbw_pdfs_text_shape(1, (const uint8_t *)"Ada Lovelace", 12) > 2);

        // Not one of the opened files changed.
        CHECK([[NSData dataWithContentsOfFile:a] isEqual:a_before] && [[NSData dataWithContentsOfFile:b] isEqual:b_before]);
        CHECK([[NSData dataWithContentsOfFile:odd] isEqual:odd_before] && [[NSData dataWithContentsOfFile:scan] isEqual:scan_before]);
        puts("pdfs: all tests passed");
    }
    return 0;
}
