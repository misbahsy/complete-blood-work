#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <PDFKit/PDFKit.h>
#import <Quartz/Quartz.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include "kit_mac.h"

// Blood decides what goes on which page; this file only opens, draws and writes.

#pragma mark - Opening

static PDFDocument *open_any(NSString *path, NSString **why) {
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!data) {
        *why = [NSString stringWithFormat:@"\"%@\" could not be opened. It may have been moved.", path.lastPathComponent];
        return nil;
    }
    PDFDocument *doc = [[PDFDocument alloc] initWithData:data];
    if (!doc || (!doc.isLocked && !doc.pageCount)) {
        *why = [NSString stringWithFormat:@"\"%@\" is not a PDF, or it is damaged.", path.lastPathComponent];
        return nil;
    }
    return doc;
}

// For tools that make a changed copy. The copy would not carry the author's limits, so a limited
// file is refused until those are lifted with its own password, as in Preview.
static PDFDocument *open_pdf(NSString *path, NSString **why) {
    PDFDocument *doc = open_any(path, why);
    if (!doc) return nil;
    if (doc.isLocked) {
        *why = [NSString stringWithFormat:@"\"%@\" needs a password. Use Unlock PDF first.", path.lastPathComponent];
        return nil;
    }
    if (doc.isEncrypted && doc.permissionsStatus != kPDFDocumentPermissionsOwner && !(doc.allowsDocumentAssembly && doc.allowsCopying && doc.allowsPrinting)) {
        *why = [NSString stringWithFormat:@"The author of \"%@\" limited what can be done with it. Use Unlock PDF with the owner password first.", path.lastPathComponent];
        return nil;
    }
    return doc;
}

// A copy built from other pages keeps the answers on view, but not the form that makes them editable.
static BOOL has_fields(PDFDocument *doc) {
    for (NSUInteger i = 0; i < doc.pageCount; i++) for (PDFAnnotation *a in [doc pageAtIndex:i].annotations) if ([a.type isEqual:@"Widget"]) return YES;
    return NO;
}

#pragma mark - Saving

static NSString *stem_of(NSString *path) { return path.lastPathComponent.stringByDeletingPathExtension; }

static NSString *cannot_save = @"The new file could not be saved there. Check that the folder can be changed and the disk is not full.";

// Writes, reads back, then gives the file its name.
static NSString *save_doc(PDFDocument *doc, NSString *folder, NSString *name, NSDictionary *options, NSString **why) {
    NSString *temp = cbw_kit_temp(folder, @"pdf");
    if (!temp || ![doc writeToURL:[NSURL fileURLWithPath:temp] withOptions:options ?: @{}] || ![[PDFDocument alloc] initWithURL:[NSURL fileURLWithPath:temp]]) {
        *why = cannot_save;
        return nil;
    }
    NSString *placed = cbw_kit_place(temp, folder, name, @"pdf");
    if (!placed) *why = cannot_save;
    return placed;
}

static NSString *save_data(NSData *data, NSString *folder, NSString *name, NSString *ending, NSString **why) {
    NSString *temp = cbw_kit_temp(folder, ending);
    NSString *placed = temp && [data writeToFile:temp atomically:NO] ? cbw_kit_place(temp, folder, name, ending) : nil;
    if (!placed) *why = cannot_save;
    return placed;
}

// Several files go in a folder of their own, made only when every one of them is ready.
// `parts` is [temp path, name, ending].
static NSArray *place_in_new_folder(NSArray<NSArray<NSString *> *> *parts, NSString *parent, NSString *name, NSString **why) {
    NSString *folder = nil;
    for (int n = 1; n < 1000 && !folder; n++) {
        NSString *path = [parent stringByAppendingPathComponent:n == 1 ? name : [NSString stringWithFormat:@"%@ %d", name, n]];
        if (mkdir(path.fileSystemRepresentation, 0755) == 0) folder = path;
        else if (errno != EEXIST) break;
    }
    NSMutableArray *made = [NSMutableArray array];
    for (NSArray<NSString *> *part in folder ? parts : @[]) {
        NSString *placed = cbw_kit_place(part[0], folder, part[1], part[2]);
        if (!placed) break;
        [made addObject:placed];
    }
    if (!folder || made.count != parts.count) {
        for (NSString *path in made) unlink(path.fileSystemRepresentation);
        if (folder) rmdir(folder.fileSystemRepresentation);
        *why = cannot_save;
        return nil;
    }
    return made;
}

#pragma mark - Drawing into a new PDF

static NSData *pdf_data(NSDictionary *info, void (^draw)(CGContextRef)) {
    NSMutableData *data = [NSMutableData data];
    CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData((__bridge CFMutableDataRef)data);
    CGContextRef c = CGPDFContextCreate(consumer, NULL, (__bridge CFDictionaryRef)info);
    draw(c);
    CGPDFContextClose(c);
    CGContextRelease(c);
    CGDataConsumerRelease(consumer);
    return data;
}

static void begin_page(CGContextRef c, CGRect box) {
    NSData *media = [NSData dataWithBytes:&box length:sizeof box];
    CGPDFContextBeginPage(c, (__bridge CFDictionaryRef)@{(id)kCGPDFContextMediaBox: media});
}

static NSSize shown_size(PDFPage *page) {
    NSRect box = [page boundsForBox:kPDFDisplayBoxCropBox];
    return page.rotation % 180 ? NSMakeSize(box.size.height, box.size.width) : box.size;
}

// From the page's own space to the page as it is seen: turned, cropped, with 0,0 at the bottom left.
static CGAffineTransform raw_to_shown(PDFPage *page) {
    CGRect b = [page boundsForBox:kPDFDisplayBoxCropBox];
    double x = b.origin.x, y = b.origin.y, w = b.size.width, h = b.size.height;
    switch ((page.rotation % 360 + 360) % 360) {
        case 90: return CGAffineTransformMake(0, -1, 1, 0, -y, w + x);
        case 180: return CGAffineTransformMake(-1, 0, 0, -1, w + x, h + y);
        case 270: return CGAffineTransformMake(0, 1, -1, 0, h + y, -x);
        default: return CGAffineTransformMake(1, 0, 0, 1, -x, -y);
    }
}

// The page's drawing without its annotations, in its own space.
static void draw_content(CGContextRef c, PDFPage *page) {
    CGContextSaveGState(c);
    CGContextDrawPDFPage(c, page.pageRef);
    CGContextRestoreGState(c);
}

// What the annotations look like, in the page's own space: a turned copy would draw them turned.
static void draw_annotations(CGContextRef c, PDFPage *page) {
    PDFPage *upright = [page copy];
    upright.rotation = 0;
    for (PDFAnnotation *a in upright.annotations) {
        if ([a.type isEqual:@"Link"] || [a.type isEqual:@"Popup"] || !a.shouldDisplay) continue;
        CGContextSaveGState(c);
        [a drawWithBox:kPDFDisplayBoxMediaBox inContext:c];
        CGContextRestoreGState(c);
    }
}

// Pixels for an area of `size` points at `k` to a point, lowering `k` so that no side passes `most`.
static BOOL pixel_size(NSSize size, double most, double *k, size_t *w, size_t *h, size_t *bytes) {
    if (!isfinite(size.width) || !isfinite(size.height) || size.width <= 0 || size.height <= 0 || !isfinite(*k) || *k <= 0) return NO;
    *k = MIN(*k, most / MAX(size.width, size.height));
    double wide = ceil(size.width * *k - 1e-6), tall = ceil(size.height * *k - 1e-6);
    if (!isfinite(wide) || !isfinite(tall)) return NO;
    *w = (size_t)MAX(1, MIN(most, wide));
    *h = (size_t)MAX(1, MIN(most, tall));
    size_t row;
    return !__builtin_mul_overflow(*w, (size_t)4, &row) && !__builtin_mul_overflow(row, *h, bytes);
}

#pragma mark - Links and bookmarks

static PDFDestination *destination_of(PDFAnnotation *a) {
    return [a.action isKindOfClass:PDFActionGoTo.class] ? ((PDFActionGoTo *)a.action).destination : a.destination;
}

// Jumps inside the old file have to point at the new pages, or go away with the page they led to.
// `links` are the old page's annotations, `copies` their copies, already on `page`.
static void relink(NSArray<PDFAnnotation *> *links, NSArray<PDFAnnotation *> *copies, PDFPage *page, PDFDocument *from, NSDictionary<NSNumber *, PDFPage *> *moved) {
    if (links.count != copies.count) return;
    for (NSUInteger i = 0; i < links.count; i++) {
        PDFDestination *to = destination_of(links[i]);
        if (!to.page) continue;
        PDFPage *target = moved[@([from indexForPage:to.page])];
        if (target) copies[i].action = [[PDFActionGoTo alloc] initWithDestination:[[PDFDestination alloc] initWithPage:target atPoint:to.point]];
        else [page removeAnnotation:copies[i]];
    }
}

static void copy_outline(PDFOutline *from, PDFOutline *to, PDFDocument *doc, NSDictionary<NSNumber *, PDFPage *> *moved, BOOL (^keep)(NSString *)) {
    for (NSUInteger i = 0; i < from.numberOfChildren; i++) {
        PDFOutline *child = [from childAtIndex:i];
        PDFDestination *d = child.destination ?: ([child.action isKindOfClass:PDFActionGoTo.class] ? ((PDFActionGoTo *)child.action).destination : nil);
        PDFPage *page = d.page ? moved[@([doc indexForPage:d.page])] : nil;
        if (page && (!keep || keep(child.label))) {
            PDFOutline *item = [PDFOutline new];
            item.label = child.label;
            item.destination = [[PDFDestination alloc] initWithPage:page atPoint:d.point];
            [to insertChild:item atIndex:to.numberOfChildren];
            copy_outline(child, item, doc, moved, keep);
        } else {
            copy_outline(child, to, doc, moved, keep);
        }
    }
}

// `out` holds a redrawing of `doc`, page for page. This gives it back the boxes, turns, links, form
// fields, comments and bookmarks. `skip` names pages whose annotations must not come along.
static void carry_over(PDFDocument *doc, PDFDocument *out, NSIndexSet *skip, BOOL (^keep_annotation)(PDFAnnotation *), BOOL (^keep_label)(NSString *)) {
    NSMutableDictionary<NSNumber *, PDFPage *> *moved = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < out.pageCount; i++) moved[@(i)] = [out pageAtIndex:i];
    for (NSUInteger i = 0; i < out.pageCount; i++) @autoreleasepool {
        PDFPage *from = [doc pageAtIndex:i], *to = [out pageAtIndex:i];
        if ([skip containsIndex:i]) continue;
        for (PDFDisplayBox box = kPDFDisplayBoxCropBox; box <= kPDFDisplayBoxArtBox; box++) [to setBounds:[from boundsForBox:box] forBox:box];
        to.rotation = from.rotation;
        NSArray<PDFAnnotation *> *before = from.annotations, *copies = [[from copy] annotations].copy;
        for (PDFAnnotation *a in copies) {
            [a.page removeAnnotation:a];
            [to addAnnotation:a];
        }
        relink(before, copies, to, doc, moved);
        if (keep_annotation) for (NSUInteger a = 0; a < copies.count && a < before.count; a++) if (!keep_annotation(before[a])) [to removeAnnotation:copies[a]];
    }
    if (doc.outlineRoot.numberOfChildren) {
        PDFOutline *root = [PDFOutline new];
        copy_outline(doc.outlineRoot, root, doc, moved, keep_label);
        if (root.numberOfChildren) out.outlineRoot = root;
    }
}

// Every page drawn again with `over` on top, keeping what makes the document usable.
static PDFDocument *redrawn(PDFDocument *doc, void (^over)(CGContextRef, PDFPage *, NSUInteger)) {
    NSData *data = pdf_data(@{}, ^(CGContextRef c) {
        for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
            PDFPage *page = [doc pageAtIndex:i];
            begin_page(c, [page boundsForBox:kPDFDisplayBoxMediaBox]);
            draw_content(c, page);
            if (over) over(c, page, i);
            CGPDFContextEndPage(c);
            cbw_kit_progress((double)(i + 1) / doc.pageCount * 0.9);
        }
    });
    PDFDocument *out = [[PDFDocument alloc] initWithData:data];
    if (out.pageCount != doc.pageCount) return nil;
    carry_over(doc, out, nil, nil, nil);
    return out;
}

#pragma mark - About a file

typedef struct { NSMutableArray *fonts, *colors, *images; NSMutableSet *seen; } Walk;

static NSString *name_value(CGPDFDictionaryRef d, const char *key) {
    const char *name = NULL;
    return CGPDFDictionaryGetName(d, key, &name) ? @(name) : nil;
}

static BOOL has_font_file(CGPDFDictionaryRef font) {
    CGPDFDictionaryRef descriptor = NULL;
    CGPDFStreamRef stream = NULL;
    CGPDFArrayRef children = NULL;
    CGPDFDictionaryRef child = NULL;
    if (CGPDFDictionaryGetArray(font, "DescendantFonts", &children) && CGPDFArrayGetDictionary(children, 0, &child)) font = child;
    if (!CGPDFDictionaryGetDictionary(font, "FontDescriptor", &descriptor)) return NO;
    return CGPDFDictionaryGetStream(descriptor, "FontFile", &stream) || CGPDFDictionaryGetStream(descriptor, "FontFile2", &stream) || CGPDFDictionaryGetStream(descriptor, "FontFile3", &stream);
}

static NSString *color_name(CGPDFObjectRef object) {
    const char *name = NULL;
    CGPDFArrayRef array = NULL;
    if (CGPDFObjectGetValue(object, kCGPDFObjectTypeName, &name)) return @(name);
    if (!CGPDFObjectGetValue(object, kCGPDFObjectTypeArray, &array) || !CGPDFArrayGetName(array, 0, &name)) return @"Other";
    CGPDFStreamRef profile = NULL;
    CGPDFInteger n = 0;
    if (!strcmp(name, "ICCBased") && CGPDFArrayGetStream(array, 1, &profile) && CGPDFDictionaryGetInteger(CGPDFStreamGetDictionary(profile), "N", &n))
        return n == 1 ? @"Gray (ICC)" : n == 4 ? @"CMYK (ICC)" : @"RGB (ICC)";
    return @(name);
}

static void walk_resources(CGPDFDictionaryRef resources, Walk walk, int depth) {
    if (!resources || depth > 8) return;
    NSValue *key = [NSValue valueWithPointer:resources];
    if ([walk.seen containsObject:key]) return;
    [walk.seen addObject:key];
    CGPDFDictionaryRef fonts = NULL, objects = NULL;
    if (CGPDFDictionaryGetDictionary(resources, "Font", &fonts)) CGPDFDictionaryApplyBlock(fonts, ^bool(const char *k, CGPDFObjectRef value, void *i) {
        (void)k; (void)i;
        CGPDFDictionaryRef font = NULL;
        if (!CGPDFObjectGetValue(value, kCGPDFObjectTypeDictionary, &font)) return true;
        NSValue *seen = [NSValue valueWithPointer:font];
        if ([walk.seen containsObject:seen]) return true;
        [walk.seen addObject:seen];
        NSString *type = name_value(font, "Subtype") ?: @"", *base = name_value(font, "BaseFont") ?: @"(no name)";
        BOOL embedded = [type isEqual:@"Type3"] || has_font_file(font);
        BOOL part = base.length > 7 && [base characterAtIndex:6] == '+';
        NSDictionary *entry = @{@"name": part ? [base substringFromIndex:7] : base, @"type": type, @"embedded": embedded ? @YES : @NO, @"part": part ? @YES : @NO};
        if (![walk.fonts containsObject:entry]) [walk.fonts addObject:entry];
        return true;
    }, NULL);
    if (CGPDFDictionaryGetDictionary(resources, "XObject", &objects)) CGPDFDictionaryApplyBlock(objects, ^bool(const char *k, CGPDFObjectRef value, void *i) {
        (void)k; (void)i;
        CGPDFStreamRef stream = NULL;
        if (!CGPDFObjectGetValue(value, kCGPDFObjectTypeStream, &stream)) return true;
        NSValue *seen = [NSValue valueWithPointer:stream];
        if ([walk.seen containsObject:seen]) return true;
        [walk.seen addObject:seen];
        CGPDFDictionaryRef d = CGPDFStreamGetDictionary(stream), inner = NULL;
        NSString *type = name_value(d, "Subtype");
        if ([type isEqual:@"Image"]) {
            [walk.images addObject:seen];
            CGPDFObjectRef space = NULL;
            if (CGPDFDictionaryGetObject(d, "ColorSpace", &space)) {
                NSString *color = color_name(space);
                if (![walk.colors containsObject:color]) [walk.colors addObject:color];
            }
        } else if (CGPDFDictionaryGetDictionary(d, "Resources", &inner)) {
            walk_resources(inner, walk, depth + 1);
        }
        return true;
    }, NULL);
}

static Walk walk_document(PDFDocument *doc) {
    Walk walk = {[NSMutableArray array], [NSMutableArray array], [NSMutableArray array], [NSMutableSet set]};
    for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
        CGPDFDictionaryRef page = CGPDFPageGetDictionary([doc pageAtIndex:i].pageRef), resources = NULL, parent = NULL;
        // Resources may be inherited from the page tree.
        for (int up = 0; page && up < 16 && !CGPDFDictionaryGetDictionary(page, "Resources", &resources); up++)
            page = CGPDFDictionaryGetDictionary(page, "Parent", &parent) ? parent : NULL;
        walk_resources(resources, walk, 0);
    }
    return walk;
}

static NSString *pdf_text(CGPDFDictionaryRef d, const char *key) {
    CGPDFStringRef s = NULL;
    return CGPDFDictionaryGetString(d, key, &s) ? CFBridgingRelease(CGPDFStringCopyTextString(s)) : nil;
}

// A name from inside a file must stay a name: no folders, nothing hidden, no control characters.
static NSString *safe_name(NSString *given) {
    NSString *name = [given ?: @"" componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\"]].lastObject;
    name = [[name componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet] componentsJoinedByString:@""];
    name = [name stringByReplacingOccurrencesOfString:@":" withString:@"-"];
    while ([name hasPrefix:@"."] || [name hasPrefix:@" "]) name = [name substringFromIndex:1];
    if (name.length > 100) {
        NSString *ending = name.pathExtension.length < 12 ? name.pathExtension : @"";
        name = [name substringWithRange:[name rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 80)]];
        if (ending.length) name = [name stringByAppendingPathExtension:ending];
    }
    return name.length ? name : @"Attachment";
}

static void add_attachment(CGPDFDictionaryRef spec, NSString *called, NSMutableArray *found, NSMutableSet *seen) {
    CGPDFDictionaryRef ef = NULL;
    CGPDFStreamRef stream = NULL;
    if (!CGPDFDictionaryGetDictionary(spec, "EF", &ef) || (!CGPDFDictionaryGetStream(ef, "UF", &stream) && !CGPDFDictionaryGetStream(ef, "F", &stream))) return;
    NSValue *key = [NSValue valueWithPointer:stream];
    if ([seen containsObject:key]) return;
    [seen addObject:key];
    CGPDFDataFormat format;
    NSData *data = CFBridgingRelease(CGPDFStreamCopyData(stream, &format));
    if (data) [found addObject:@{@"name": safe_name(pdf_text(spec, "UF") ?: pdf_text(spec, "F") ?: called), @"data": data}];
}

static void walk_names(CGPDFDictionaryRef node, NSMutableArray *found, NSMutableSet *seen, int depth) {
    CGPDFArrayRef names = NULL, kids = NULL;
    if (depth > 8) return;
    if (CGPDFDictionaryGetArray(node, "Names", &names)) for (size_t i = 0; i + 1 < CGPDFArrayGetCount(names); i += 2) {
        CGPDFDictionaryRef spec = NULL;
        CGPDFStringRef called = NULL;
        CGPDFArrayGetString(names, i, &called);
        NSString *name = called ? CFBridgingRelease(CGPDFStringCopyTextString(called)) : @"Attachment";
        if (CGPDFArrayGetDictionary(names, i + 1, &spec)) add_attachment(spec, name, found, seen);
    }
    if (CGPDFDictionaryGetArray(node, "Kids", &kids)) for (size_t i = 0; i < CGPDFArrayGetCount(kids); i++) {
        CGPDFDictionaryRef kid = NULL;
        if (CGPDFArrayGetDictionary(kids, i, &kid)) walk_names(kid, found, seen, depth + 1);
    }
}

static NSArray *attachments_of(PDFDocument *doc) {
    NSMutableArray *found = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    CGPDFDictionaryRef catalog = CGPDFDocumentGetCatalog(doc.documentRef), names = NULL, tree = NULL;
    if (catalog && CGPDFDictionaryGetDictionary(catalog, "Names", &names) && CGPDFDictionaryGetDictionary(names, "EmbeddedFiles", &tree)) walk_names(tree, found, seen, 0);
    for (size_t p = 1; p <= CGPDFDocumentGetNumberOfPages(doc.documentRef); p++) {
        CGPDFArrayRef annotations = NULL;
        if (!CGPDFDictionaryGetArray(CGPDFPageGetDictionary(CGPDFDocumentGetPage(doc.documentRef, p)), "Annots", &annotations)) continue;
        for (size_t i = 0; i < CGPDFArrayGetCount(annotations); i++) {
            CGPDFDictionaryRef a = NULL, spec = NULL;
            if (CGPDFArrayGetDictionary(annotations, i, &a) && CGPDFDictionaryGetDictionary(a, "FS", &spec)) add_attachment(spec, @"Attachment", found, seen);
        }
    }
    return found;
}

static BOOL holds(NSData *data, const char *mark, NSRange range) {
    return [data rangeOfData:[NSData dataWithBytes:mark length:strlen(mark)] options:0 range:range].location != NSNotFound;
}

static NSDictionary *info(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_any(path, why);
    if (!doc) return nil;
    NSData *raw = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    NSRange all = NSMakeRange(0, raw.length);
    NSString *cipher = !doc.isEncrypted ? @"" : holds(raw, "/AESV3", all) ? @"AES-256" : holds(raw, "/AESV2", all) ? @"AES-128" : @"RC4";
    NSMutableDictionary *out = [@{
        @"name": path.lastPathComponent, @"bytes": @(raw.length), @"locked": doc.isLocked ? @YES : @NO,
        @"encrypted": doc.isEncrypted ? @YES : @NO, @"cipher": cipher,
        @"printing": doc.allowsPrinting ? @YES : @NO, @"copying": doc.allowsCopying ? @YES : @NO,
        @"version": [NSString stringWithFormat:@"%d.%d", (int)doc.majorVersion, (int)doc.minorVersion],
        @"fast": holds(raw, "/Linearized", NSMakeRange(0, MIN((NSUInteger)2048, raw.length))) ? @YES : @NO,
        @"tagged": @NO, @"pages": @[], @"meta": @[], @"fonts": @[], @"colors": @[], @"annotations": @[], @"attachments": @[], @"images": @0, @"image_bytes": @0, @"font_bytes": @0,
    } mutableCopy];
    if (doc.isLocked) return out;
    CGPDFDictionaryRef catalog = CGPDFDocumentGetCatalog(doc.documentRef), mark = NULL;
    out[@"tagged"] = catalog && CGPDFDictionaryGetDictionary(catalog, "StructTreeRoot", &mark) ? @YES : @NO;
    NSMutableArray *pages = [NSMutableArray array];
    NSCountedSet *kinds = [NSCountedSet set];
    for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
        PDFPage *page = [doc pageAtIndex:i];
        NSSize s = shown_size(page);
        NSRect media = [page boundsForBox:kPDFDisplayBoxMediaBox];
        [pages addObject:@{@"w": @(s.width), @"h": @(s.height), @"turn": @(page.rotation), @"mw": @(media.size.width), @"mh": @(media.size.height)}];
        for (PDFAnnotation *a in page.annotations) if (![a.type isEqual:@"Popup"]) [kinds addObject:a.type ?: @"Other"];
    }
    out[@"pages"] = pages;
    NSMutableArray *notes = [NSMutableArray array];
    for (NSString *kind in [kinds.allObjects sortedArrayUsingSelector:@selector(compare:)]) [notes addObject:@[kind, [NSString stringWithFormat:@"%lu", [kinds countForObject:kind]]]];
    out[@"annotations"] = notes;
    NSMutableArray *meta = [NSMutableArray array];
    for (NSString *key in @[@"Title", @"Author", @"Subject", @"Keywords", @"Creator", @"Producer", @"CreationDate", @"ModDate"]) {
        id value = doc.documentAttributes[key];
        if ([value isKindOfClass:NSArray.class]) value = [value componentsJoinedByString:@", "];
        if ([value isKindOfClass:NSDate.class]) value = [NSDateFormatter localizedStringFromDate:value dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle];
        if ([value isKindOfClass:NSString.class] && [value length]) [meta addObject:@[key, value]];
    }
    out[@"meta"] = meta;
    Walk walk = walk_document(doc);
    out[@"fonts"] = walk.fonts;
    out[@"colors"] = walk.colors;
    out[@"images"] = @(walk.images.count);
    long long image_bytes = 0;
    for (NSValue *v in walk.images) {
        CGPDFInteger length = 0;
        if (CGPDFDictionaryGetInteger(CGPDFStreamGetDictionary(v.pointerValue), "Length", &length)) image_bytes += length;
    }
    out[@"image_bytes"] = @(image_bytes);
    NSMutableArray *attached = [NSMutableArray array];
    for (NSDictionary *a in attachments_of(doc)) [attached addObject:@[a[@"name"], [NSString stringWithFormat:@"%lu", [a[@"data"] length]]]];
    out[@"attachments"] = attached;
    return out;
}

#pragma mark - Putting pages together

// outputs: [{name, pages: [[file, page, turn]]}]. One output is saved as it is, more go in a folder.
static NSDictionary *build(NSDictionary *args, NSString **why) {
    NSArray<NSString *> *files = args[@"files"];
    NSArray<NSDictionary *> *outputs = args[@"outputs"];
    NSMutableArray<PDFDocument *> *docs = [NSMutableArray array];
    for (NSString *file in files) {
        PDFDocument *doc = open_pdf(file, why);
        if (!doc) return nil;
        [docs addObject:doc];
    }
    NSString *folder = files.firstObject.stringByDeletingLastPathComponent;
    // Only turning pages: the file itself is changed, so that its form stays a form.
    NSArray<NSArray<NSNumber *> *> *only = outputs.count == 1 ? outputs[0][@"pages"] : nil;
    BOOL turning = docs.count == 1 && only.count == docs[0].pageCount;
    for (NSUInteger i = 0; turning && i < only.count; i++) turning = only[i][1].unsignedIntegerValue == i;
    if (turning) {
        for (NSUInteger i = 0; i < only.count; i++) [docs[0] pageAtIndex:i].rotation = ([docs[0] pageAtIndex:i].rotation + only[i][2].integerValue) % 360;
        NSString *placed = save_doc(docs[0], folder, outputs[0][@"name"], nil, why);
        return placed ? @{@"files": @[placed]} : nil;
    }
    BOOL fields = NO;
    for (PDFDocument *doc in docs) fields = fields || has_fields(doc);
    NSMutableArray *parts = [NSMutableArray array];
    for (NSDictionary *output in outputs) @autoreleasepool {
        NSArray<NSArray<NSNumber *> *> *specs = output[@"pages"];
        PDFDocument *out = [PDFDocument new];
        NSMutableArray<NSMutableDictionary *> *moved = [NSMutableArray array];
        for (NSUInteger f = 0; f < docs.count; f++) [moved addObject:[NSMutableDictionary dictionary]];
        for (NSArray<NSNumber *> *spec in specs) {
            NSUInteger f = spec[0].unsignedIntegerValue, p = spec[1].unsignedIntegerValue;
            PDFPage *original = [docs[f] pageAtIndex:p], *page = [original copy];
            page.rotation = (original.rotation + spec[2].integerValue + 360) % 360;
            [out insertPage:page atIndex:out.pageCount];
            moved[f][@(p)] = [out pageAtIndex:out.pageCount - 1];
        }
        for (NSUInteger i = 0; i < specs.count; i++) {
            NSUInteger f = specs[i][0].unsignedIntegerValue, p = specs[i][1].unsignedIntegerValue;
            PDFPage *page = [out pageAtIndex:i];
            relink([docs[f] pageAtIndex:p].annotations, page.annotations.copy, page, docs[f], moved[f]);
        }
        PDFOutline *root = [PDFOutline new];
        for (NSUInteger f = 0; f < docs.count; f++) if (docs[f].outlineRoot) copy_outline(docs[f].outlineRoot, root, docs[f], moved[f], nil);
        if (root.numberOfChildren) out.outlineRoot = root;
        if (docs.count == 1) out.documentAttributes = docs[0].documentAttributes;
        NSString *temp = cbw_kit_temp(folder, @"pdf");
        if (!temp || ![out writeToURL:[NSURL fileURLWithPath:temp]]) {
            *why = cannot_save;
            return nil;
        }
        [parts addObject:@[temp, output[@"name"], @"pdf"]];
        cbw_kit_progress((double)parts.count / outputs.count);
    }
    if (parts.count == 1) {
        NSString *placed = cbw_kit_place(parts[0][0], folder, parts[0][1], @"pdf");
        if (!placed) *why = cannot_save;
        return placed ? @{@"files": @[placed], @"forms": fields ? @YES : @NO} : nil;
    }
    NSArray *made = place_in_new_folder(parts, folder, args[@"folder"], why);
    return made ? @{@"files": made, @"forms": fields ? @YES : @NO} : nil;
}

#pragma mark - Text on pages

static NSColor *color_of(NSString *name) {
    if ([name isEqualToString:@"Red"]) return [NSColor colorWithSRGBRed:0.78 green:0.1 blue:0.1 alpha:1];
    if ([name isEqualToString:@"Blue"]) return [NSColor colorWithSRGBRed:0.1 green:0.25 blue:0.7 alpha:1];
    if ([name isEqualToString:@"Grey"]) return [NSColor colorWithSRGBRed:0.45 green:0.45 blue:0.45 alpha:1];
    return [NSColor colorWithSRGBRed:0 green:0 blue:0 alpha:1];
}

static CTLineRef make_line(NSString *text, double size, BOOL bold, NSColor *color) {
    NSDictionary *style = @{NSFontAttributeName: bold ? [NSFont fontWithName:@"Helvetica-Bold" size:size] : [NSFont fontWithName:@"Helvetica" size:size],
                            (id)kCTForegroundColorAttributeName: (id)color.CGColor};
    return CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:text attributes:style]);
}

// A stamp is {text, at: "top left" ... "bottom right" or "middle", size, color, opacity}, placed on
// the page as it is seen. In the middle it runs corner to corner.
static void draw_stamp(CGContextRef c, PDFPage *page, NSDictionary *s) {
    NSSize page_size = shown_size(page);
    NSString *at = s[@"at"];
    double size = [s[@"size"] doubleValue];
    BOOL middle = [at isEqualToString:@"middle"];
    CTLineRef line = make_line(s[@"text"], size, middle, color_of(s[@"color"]));
    double width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    double room = middle ? hypot(page_size.width, page_size.height) * 0.8 : page_size.width - 48;
    if (width > room && width > 0) {
        size *= room / width;
        CFRelease(line);
        line = make_line(s[@"text"], size, middle, color_of(s[@"color"]));
        width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    }
    CGContextSaveGState(c);
    CGContextConcatCTM(c, CGAffineTransformInvert(raw_to_shown(page)));
    CGContextSetAlpha(c, [s[@"opacity"] doubleValue]);
    CGContextSetTextMatrix(c, CGAffineTransformIdentity);
    if (middle) {
        CGContextTranslateCTM(c, page_size.width / 2, page_size.height / 2);
        CGContextRotateCTM(c, atan2(page_size.height, page_size.width));
        CGContextSetTextPosition(c, -width / 2, -size * 0.35);
    } else {
        double x = [at hasSuffix:@"left"] ? 36 : [at hasSuffix:@"right"] ? page_size.width - 36 - width : (page_size.width - width) / 2;
        CGContextSetTextPosition(c, x, [at hasPrefix:@"top"] ? page_size.height - 26 - size : 26);
    }
    CTLineDraw(line, c);
    CGContextRestoreGState(c);
    CFRelease(line);
}

// files: [{file, name, stamps: [[stamp]] one list per page}]
static NSDictionary *stamp(NSDictionary *args, NSString **why) {
    NSMutableArray *made = [NSMutableArray array];
    BOOL fields = NO;
    // A message made inside the pool has to outlive it, so it is held here and handed over after.
    NSString *problem = nil;
    for (NSDictionary *one in args[@"files"]) @autoreleasepool {
        NSString *path = one[@"file"];
        PDFDocument *doc = open_pdf(path, &problem), *out = nil;
        if (doc) {
            NSArray<NSArray *> *pages = one[@"stamps"];
            out = redrawn(doc, ^(CGContextRef c, PDFPage *page, NSUInteger i) {
                if (i < pages.count) for (NSDictionary *s in pages[i]) draw_stamp(c, page, s);
            });
            out.documentAttributes = doc.documentAttributes;
            fields = fields || has_fields(doc);
        }
        NSString *placed = out ? save_doc(out, path.stringByDeletingLastPathComponent, one[@"name"], nil, &problem) : nil;
        if (!placed) {
            if (!problem) problem = @"That PDF could not be changed.";
            break;
        }
        [made addObject:placed];
    }
    if (problem) {
        for (NSString *file in made) unlink(file.fileSystemRepresentation);
        *why = problem;
        return nil;
    }
    return @{@"files": made, @"forms": fields ? @YES : @NO};
}

#pragma mark - Pages on sheets

// sheets: [{w, h, cells: [[page, x, y, w, h]]}], measured from the sheet's bottom left. A page is
// drawn as large as fits its cell, turned when `turning` and that makes it larger.
static NSDictionary *impose(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    NSArray<NSDictionary *> *sheets = args[@"sheets"];
    BOOL turning = [args[@"turning"] boolValue], border = [args[@"border"] boolValue];
    NSData *data = pdf_data(@{}, ^(CGContextRef c) {
        for (NSDictionary *sheet in sheets) @autoreleasepool {
            begin_page(c, CGRectMake(0, 0, [sheet[@"w"] doubleValue], [sheet[@"h"] doubleValue]));
            for (NSArray<NSNumber *> *cell in sheet[@"cells"]) {
                NSInteger index = cell[0].integerValue;
                if (index < 0 || index >= (NSInteger)doc.pageCount) continue;
                PDFPage *page = [doc pageAtIndex:index];
                NSSize s = shown_size(page);
                double x = cell[1].doubleValue, y = cell[2].doubleValue, w = cell[3].doubleValue, h = cell[4].doubleValue;
                double k = MIN(w / s.width, h / s.height), turned = MIN(w / s.height, h / s.width);
                BOOL turn = turning && turned > k * 1.01;
                if (turn) k = turned;
                double dw = (turn ? s.height : s.width) * k, dh = (turn ? s.width : s.height) * k;
                CGContextSaveGState(c);
                CGContextTranslateCTM(c, x + (w - dw) / 2, y + (h - dh) / 2);
                if (border) {
                    CGContextSetStrokeColorWithColor(c, color_of(@"Grey").CGColor);
                    CGContextSetLineWidth(c, 0.5);
                    CGContextStrokeRect(c, CGRectMake(0, 0, dw, dh));
                }
                CGContextClipToRect(c, CGRectMake(0, 0, dw, dh));
                if (turn) {
                    CGContextTranslateCTM(c, dw, 0);
                    CGContextRotateCTM(c, M_PI_2);
                }
                CGContextScaleCTM(c, k, k);
                [page drawWithBox:kPDFDisplayBoxCropBox toContext:c];
                CGContextRestoreGState(c);
            }
            CGPDFContextEndPage(c);
            cbw_kit_progress((double)([sheets indexOfObject:sheet] + 1) / sheets.count);
        }
    });
    PDFDocument *out = [[PDFDocument alloc] initWithData:data];
    if (!out.pageCount) {
        *why = @"That PDF could not be laid out.";
        return nil;
    }
    NSString *placed = save_doc(out, path.stringByDeletingLastPathComponent, args[@"name"], nil, why);
    return placed ? @{@"files": @[placed]} : nil;
}

#pragma mark - Crop

// RGBA of the crop area as seen, `k` pixels to a point, at most 20,000 on a side.
static NSData *render(PDFPage *page, double k, size_t *out_w, size_t *out_h) {
    NSSize s = shown_size(page);
    size_t w = 0, h = 0, bytes = 0;
    if (!pixel_size(s, 20000, &k, &w, &h, &bytes)) return nil;
    NSMutableData *pixels = [NSMutableData dataWithLength:bytes];
    if (!pixels) return nil;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(space);
    if (!c) return nil;
    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, w, h));
    CGContextScaleCTM(c, w / s.width, h / s.height);
    [page drawWithBox:kPDFDisplayBoxCropBox toContext:c];
    CGContextRelease(c);
    *out_w = w;
    *out_h = h;
    return pixels;
}

static CGImageRef create_image(NSData *pixels, size_t w, size_t h) CF_RETURNS_RETAINED {
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef image = CGImageCreate(w, h, 8, 32, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast, provider, NULL, NO, kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    return image;
}

static NSData *encode(CGImageRef image, UTType *type, double dpi) {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef to = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)type.identifier, 1, NULL);
    if (!to) return nil;
    NSMutableDictionary *options = [@{(id)kCGImageDestinationLossyCompressionQuality: @0.9} mutableCopy];
    if (dpi) options[(id)kCGImagePropertyDPIWidth] = options[(id)kCGImagePropertyDPIHeight] = @(dpi);
    CGImageDestinationAddImage(to, image, (__bridge CFDictionaryRef)options);
    BOOL ok = CGImageDestinationFinalize(to);
    CFRelease(to);
    return ok ? data : nil;
}

// The part of the page with anything on it, in points of the page as seen. Empty for a blank page,
// null when the page cannot be drawn.
static CGRect ink_box(PDFPage *page) {
    size_t w = 0, h = 0;
    NSData *pixels = render(page, 1, &w, &h);
    if (!pixels) return CGRectNull;
    const uint8_t *p = pixels.bytes;
    size_t left = w, right = 0, top = h, bottom = 0;
    for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++) {
        const uint8_t *q = p + (y * w + x) * 4;
        if (q[0] > 244 && q[1] > 244 && q[2] > 244) continue;
        left = MIN(left, x);
        right = MAX(right, x + 1);
        top = MIN(top, y);
        bottom = MAX(bottom, y + 1);
    }
    if (right <= left) return CGRectZero;
    NSSize s = shown_size(page);
    return CGRectMake(left * s.width / w, s.height - bottom * s.height / h, (right - left) * s.width / w, (bottom - top) * s.height / h);
}

// trim: [left, top, right, bottom] in points as seen. With `auto`, around what is on each page,
// keeping that much room.
static NSDictionary *crop(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    NSArray<NSNumber *> *t = args[@"trim"];
    BOOL automatic = [args[@"auto"] boolValue];
    NSSet *chosen = [NSSet setWithArray:args[@"pages"]];
    NSString *problem = nil;
    for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
        if (![chosen containsObject:@(i)]) continue;
        PDFPage *page = [doc pageAtIndex:i];
        NSSize s = shown_size(page);
        CGRect seen = CGRectMake(t[0].doubleValue, t[3].doubleValue, s.width - t[0].doubleValue - t[2].doubleValue, s.height - t[1].doubleValue - t[3].doubleValue);
        if (automatic) {
            CGRect found = ink_box(page);
            if (CGRectIsNull(found)) {
                problem = [NSString stringWithFormat:@"Page %lu is too large or too odd to look at.", i + 1];
                break;
            }
            if (CGRectIsEmpty(found)) continue;
            seen = CGRectIntersection(CGRectInset(found, -t[0].doubleValue, -t[0].doubleValue), CGRectMake(0, 0, s.width, s.height));
        }
        if (seen.size.width < 18 || seen.size.height < 18 || CGRectIsNull(seen)) {
            problem = [NSString stringWithFormat:@"That would cut away all of page %lu. Use smaller numbers.", i + 1];
            break;
        }
        CGRect box = CGRectApplyAffineTransform(seen, CGAffineTransformInvert(raw_to_shown(page)));
        [page setBounds:box forBox:kPDFDisplayBoxCropBox];
        cbw_kit_progress((double)(i + 1) / doc.pageCount);
    }
    if (problem) {
        *why = problem;
        return nil;
    }
    NSString *placed = save_doc(doc, path.stringByDeletingLastPathComponent, args[@"name"], nil, why);
    return placed ? @{@"files": @[placed]} : nil;
}

#pragma mark - Pages to pictures and pictures to pages

static NSDictionary *to_pictures(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    NSArray<NSNumber *> *pages = args[@"pages"];
    BOOL png = [args[@"format"] isEqual:@"png"];
    NSString *folder = path.stringByDeletingLastPathComponent, *ending = png ? @"png" : @"jpg";
    int digits = (int)[NSString stringWithFormat:@"%lu", doc.pageCount].length;
    NSMutableArray *parts = [NSMutableArray array];
    NSString *problem = nil;
    for (NSNumber *n in pages) @autoreleasepool {
        PDFPage *page = [doc pageAtIndex:n.unsignedIntegerValue];
        NSSize s = shown_size(page);
        // Never more than 10,000 pixels on a side.
        double dpi = MIN([args[@"dpi"] doubleValue], 10000 * 72 / MAX(1, MAX(s.width, s.height)));
        if (!isfinite(dpi) || !isfinite(s.width) || !isfinite(s.height)) dpi = 0;
        size_t w = 0, h = 0;
        NSData *pixels = render(page, dpi / 72, &w, &h);
        CGImageRef image = pixels ? create_image(pixels, w, h) : NULL;
        NSData *data = image ? encode(image, png ? UTTypePNG : UTTypeJPEG, dpi) : nil;
        CGImageRelease(image);
        if (!data) {
            problem = [NSString stringWithFormat:@"Page %lu could not be drawn. It may be too large.", n.unsignedIntegerValue + 1];
            break;
        }
        NSString *temp = cbw_kit_temp(folder, ending);
        if (!temp || ![data writeToFile:temp atomically:NO]) {
            problem = cannot_save;
            break;
        }
        [parts addObject:@[temp, [NSString stringWithFormat:@"%@ page %0*lu", stem_of(path), digits, n.unsignedIntegerValue + 1], ending]];
        cbw_kit_progress((double)parts.count / pages.count);
    }
    if (problem) {
        *why = problem;
        return nil;
    }
    if (parts.count == 1) {
        NSString *placed = cbw_kit_place(parts[0][0], folder, parts[0][1], ending);
        if (!placed) *why = cannot_save;
        return placed ? @{@"files": @[placed]} : nil;
    }
    NSArray *made = place_in_new_folder(parts, folder, [stem_of(path) stringByAppendingString:@" pictures"], why);
    return made ? @{@"files": made} : nil;
}

// w and h are the paper's, or 0 to make each page the picture's shape.
static NSDictionary *from_pictures(NSDictionary *args, NSString **why) {
    NSArray<NSString *> *files = args[@"files"];
    double paper_w = [args[@"w"] doubleValue], paper_h = [args[@"h"] doubleValue], margin = [args[@"margin"] doubleValue];
    __block NSString *bad = nil;
    NSData *data = pdf_data(@{}, ^(CGContextRef c) {
        NSUInteger done = 0;
        for (NSString *file in files) @autoreleasepool {
            CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:file], NULL);
            NSString *type = source ? (__bridge NSString *)CGImageSourceGetType(source) : nil;
            size_t count = !source ? 0 : [type isEqual:UTTypeTIFF.identifier] ? CGImageSourceGetCount(source) : MIN(1, CGImageSourceGetCount(source));
            size_t drawn = 0;
            for (size_t i = 0; i < count; i++) @autoreleasepool {
                NSDictionary *info = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, i, NULL));
                double w = [info[(id)kCGImagePropertyPixelWidth] doubleValue], h = [info[(id)kCGImagePropertyPixelHeight] doubleValue];
                if (!w || !h) continue;
                int turn = [info[(id)kCGImagePropertyOrientation] intValue];
                CGImageRef image = NULL;
                BOOL jpeg = [type isEqual:UTTypeJPEG.identifier];
                if (jpeg && turn <= 1) {
                    // The file's own JPEG data goes into the PDF, unchanged.
                    CGDataProviderRef provider = CGDataProviderCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:file]);
                    image = CGImageCreateWithJPEGDataProvider(provider, NULL, YES, kCGRenderingIntentDefault);
                    CGDataProviderRelease(provider);
                } else {
                    NSDictionary *upright = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES, (id)kCGImageSourceThumbnailMaxPixelSize: @(MAX(w, h))};
                    image = CGImageSourceCreateThumbnailAtIndex(source, i, (__bridge CFDictionaryRef)upright);
                }
                if (!image) continue;
                w = CGImageGetWidth(image);
                h = CGImageGetHeight(image);
                double pw = paper_w, ph = paper_h;
                if (pw && (w > h) != (pw > ph)) { pw = paper_h; ph = paper_w; }
                if (!pw) {
                    double k = 842 / MAX(w, h);
                    pw = w * k + 2 * margin;
                    ph = h * k + 2 * margin;
                }
                double k = MIN((pw - 2 * margin) / w, (ph - 2 * margin) / h);
                begin_page(c, CGRectMake(0, 0, pw, ph));
                CGContextDrawImage(c, CGRectMake((pw - w * k) / 2, (ph - h * k) / 2, w * k, h * k), image);
                CGPDFContextEndPage(c);
                CGImageRelease(image);
                drawn++;
            }
            if (source) CFRelease(source);
            if (!drawn && !bad) bad = file.lastPathComponent;
            cbw_kit_progress((double)++done / files.count);
        }
    });
    if (bad) {
        *why = [NSString stringWithFormat:@"\"%@\" is not a picture this Mac can read.", bad];
        return nil;
    }
    NSString *placed = save_data(data, files.firstObject.stringByDeletingLastPathComponent, args[@"name"], @"pdf", why);
    return placed ? @{@"files": @[placed]} : nil;
}

#pragma mark - Words, details, size, passwords

static NSDictionary *words(NSDictionary *args, NSString **why) {
    PDFDocument *doc = open_any(args[@"file"], why);
    if (!doc) return nil;
    if (doc.isLocked || (doc.isEncrypted && !doc.allowsCopying)) {
        *why = @"This PDF is locked against copying its text. Use Unlock PDF with its password first.";
        return nil;
    }
    NSMutableArray *pages = [NSMutableArray array];
    for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool { [pages addObject:[doc pageAtIndex:i].string ?: @""]; }
    return @{@"pages": pages};
}

static NSDictionary *save_text(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    NSString *placed = save_data([args[@"text"] dataUsingEncoding:NSUTF8StringEncoding], path.stringByDeletingLastPathComponent, args[@"name"], args[@"ending"], why);
    return placed ? @{@"files": @[placed]} : nil;
}

static NSDictionary *details(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    PDFDocument *out = doc;
    if ([args[@"remove"] boolValue]) {
        // A redrawn file has none of the old hidden records.
        out = redrawn(doc, nil);
        for (NSUInteger i = 0; i < out.pageCount; i++) for (PDFAnnotation *a in [out pageAtIndex:i].annotations) {
            a.userName = nil;
            a.modificationDate = nil;
        }
        out.documentAttributes = @{};
    } else {
        NSMutableDictionary *attributes = [doc.documentAttributes mutableCopy] ?: [NSMutableDictionary dictionary];
        for (NSString *key in @[@"Title", @"Author", @"Subject", @"Keywords"]) {
            NSString *value = args[key.lowercaseString];
            if (![value length]) continue;
            if ([value isEqualToString:@"-"]) [attributes removeObjectForKey:key];
            else if ([key isEqualToString:@"Keywords"]) {
                NSMutableArray *list = [NSMutableArray array];
                for (NSString *word in [value componentsSeparatedByString:@","]) [list addObject:[word stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
                attributes[key] = list;
            } else attributes[key] = value;
        }
        doc.documentAttributes = attributes;
    }
    NSString *placed = out ? save_doc(out, path.stringByDeletingLastPathComponent, args[@"name"], nil, why) : nil;
    return placed ? @{@"files": @[placed]} : nil;
}

// Smaller pictures inside the PDF; text and drawings are left as they are.
static NSDictionary *shrink(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    int level = [args[@"level"] intValue];
    double quality = level == 1 ? 0.6 : level == 2 ? 0.4 : 0.25;
    int longest = level == 1 ? 2400 : level == 2 ? 1650 : 1100;
    QuartzFilter *filter = [QuartzFilter quartzFilterWithProperties:@{
        @"Name": @"Make smaller", @"FilterType": @1, @"Domains": @{@"Applications": @YES},
        @"FilterData": @{@"ColorSettings": @{@"ImageSettings": @{
            @"Compression Quality": @(quality), @"ImageCompression": @"ImageJPEGCompress",
            @"ImageScaleSettings": @{@"ImageScaleFactor": @0.0, @"ImageScaleInterpolate": @YES, @"ImageSizeMax": @(longest), @"ImageSizeMin": @0}}}}}];
    NSString *folder = path.stringByDeletingLastPathComponent, *temp = cbw_kit_temp(folder, @"pdf");
    if (!temp || ![doc writeToURL:[NSURL fileURLWithPath:temp] withOptions:@{@"QuartzFilter": filter}]) {
        *why = cannot_save;
        return nil;
    }
    long long before = [[NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil] length];
    long long after = [[NSFileManager.defaultManager attributesOfItemAtPath:temp error:nil] fileSize];
    if (!after || after * 100 >= before * 97) {
        *why = @"This PDF cannot be made noticeably smaller, so no new file was made.";
        return nil;
    }
    NSString *placed = cbw_kit_place(temp, folder, args[@"name"], @"pdf");
    if (!placed) *why = cannot_save;
    return placed ? @{@"files": @[placed], @"before": @(before), @"after": @(after)} : nil;
}

// mode "unlock" needs the file's password. "protect" sets one; "restrict" only limits.
static NSDictionary *security(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"], *mode = args[@"mode"], *given = args[@"password"];
    PDFDocument *doc = open_any(path, why);
    if (!doc) return nil;
    if ([mode isEqualToString:@"unlock"] || [mode isEqualToString:@"change"]) {
        if (!doc.isEncrypted) {
            *why = [mode isEqualToString:@"unlock"] ? @"This PDF has no password or limits, so there is nothing to remove." : @"This PDF has no password yet. Use Protect PDF.";
            return nil;
        }
        // A file that opens without a password takes only the owner's; anything else is simply wrong.
        BOOL shut = doc.isLocked;
        if (![doc unlockWithPassword:given] || (!shut && doc.permissionsStatus != kPDFDocumentPermissionsOwner)) {
            *why = @"That password is not right.";
            return nil;
        }
        if (doc.permissionsStatus != kPDFDocumentPermissionsOwner && !(doc.allowsDocumentAssembly && doc.allowsCopying && doc.allowsPrinting)) {
            *why = @"That password opens the file, but lifting its limits needs the owner's password.";
            return nil;
        }
    } else {
        doc = open_pdf(path, why);
        if (!doc) return nil;
    }
    NSMutableDictionary *options = [NSMutableDictionary dictionary];
    PDFDocument *out = doc;
    if ([mode isEqualToString:@"unlock"]) {
        // Written again from scratch pages, so that no encryption comes along.
        out = [PDFDocument new];
        NSMutableDictionary *moved = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < doc.pageCount; i++) {
            [out insertPage:[[doc pageAtIndex:i] copy] atIndex:i];
            moved[@(i)] = [out pageAtIndex:i];
        }
        for (NSUInteger i = 0; i < doc.pageCount; i++) relink([doc pageAtIndex:i].annotations, [out pageAtIndex:i].annotations.copy, [out pageAtIndex:i], doc, moved);
        PDFOutline *root = [PDFOutline new];
        if (doc.outlineRoot) copy_outline(doc.outlineRoot, root, doc, moved, nil);
        if (root.numberOfChildren) out.outlineRoot = root;
        out.documentAttributes = doc.documentAttributes;
    } else if ([mode isEqualToString:@"restrict"]) {
        // Anyone can open it; only the owner's password, which is thrown away if not given, lifts the limits.
        NSString *owner = [args[@"owner"] length] ? args[@"owner"] : [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""];
        options[PDFDocumentOwnerPasswordOption] = owner;
        options[PDFDocumentUserPasswordOption] = @"";
        CGPDFAccessPermissions allow = kCGPDFAllowsContentAccessibility;
        if ([args[@"printing"] boolValue]) allow |= kCGPDFAllowsLowQualityPrinting | kCGPDFAllowsHighQualityPrinting;
        if ([args[@"copying"] boolValue]) allow |= kCGPDFAllowsContentCopying;
        if ([args[@"editing"] boolValue]) allow |= kCGPDFAllowsDocumentChanges | kCGPDFAllowsDocumentAssembly | kCGPDFAllowsCommenting | kCGPDFAllowsFormFieldEntry;
        options[PDFDocumentAccessPermissionsOption] = @(allow);
    } else {
        NSString *password = [mode isEqualToString:@"change"] ? args[@"owner"] : given;
        options[PDFDocumentUserPasswordOption] = password;
        options[PDFDocumentOwnerPasswordOption] = password;
    }
    NSString *placed = save_doc(out, path.stringByDeletingLastPathComponent, args[@"name"], options, why);
    return placed ? @{@"files": @[placed]} : nil;
}

static NSDictionary *flatten(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    NSUInteger fields = 0, others = 0;
    for (NSUInteger i = 0; i < doc.pageCount; i++) for (PDFAnnotation *a in [doc pageAtIndex:i].annotations) {
        if ([a.type isEqual:@"Widget"]) fields++;
        else if (![a.type isEqual:@"Link"] && ![a.type isEqual:@"Popup"]) others++;
    }
    if (!fields && !others) {
        *why = @"This PDF has no form fields or comments to fix in place.";
        return nil;
    }
    NSData *data = pdf_data(@{}, ^(CGContextRef c) {
        for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
            PDFPage *page = [doc pageAtIndex:i];
            begin_page(c, [page boundsForBox:kPDFDisplayBoxMediaBox]);
            draw_content(c, page);
            draw_annotations(c, page);
            CGPDFContextEndPage(c);
            cbw_kit_progress((double)(i + 1) / doc.pageCount);
        }
    });
    PDFDocument *out = [[PDFDocument alloc] initWithData:data];
    carry_over(doc, out, nil, ^BOOL(PDFAnnotation *a) { return [a.type isEqual:@"Link"]; }, nil);
    out.documentAttributes = doc.documentAttributes;
    NSString *placed = save_doc(out, path.stringByDeletingLastPathComponent, args[@"name"], nil, why);
    return placed ? @{@"files": @[placed], @"fields": @(fields), @"others": @(others)} : nil;
}

#pragma mark - Pictures and files inside

static CGColorSpaceRef create_space(CGPDFObjectRef object, int depth) CF_RETURNS_RETAINED {
    const char *name = NULL;
    CGPDFArrayRef array = NULL;
    if (CGPDFObjectGetValue(object, kCGPDFObjectTypeName, &name)) {
        if (!strcmp(name, "DeviceGray")) return CGColorSpaceCreateDeviceGray();
        if (!strcmp(name, "DeviceRGB")) return CGColorSpaceCreateDeviceRGB();
        if (!strcmp(name, "DeviceCMYK")) return CGColorSpaceCreateDeviceCMYK();
        return NULL;
    }
    if (depth > 2 || !CGPDFObjectGetValue(object, kCGPDFObjectTypeArray, &array) || !CGPDFArrayGetName(array, 0, &name)) return NULL;
    CGPDFStreamRef profile = NULL;
    CGPDFInteger n = 0;
    if (!strcmp(name, "ICCBased") && CGPDFArrayGetStream(array, 1, &profile) && CGPDFDictionaryGetInteger(CGPDFStreamGetDictionary(profile), "N", &n)) {
        CGPDFDataFormat format;
        NSData *icc = CFBridgingRelease(CGPDFStreamCopyData(profile, &format));
        CGColorSpaceRef space = icc ? CGColorSpaceCreateWithICCData((__bridge CFDataRef)icc) : NULL;
        // A profile that disagrees with /N would give rows of another length than the data has.
        if (space && (CGColorSpaceGetNumberOfComponents(space) != (size_t)n)) {
            CGColorSpaceRelease(space);
            return NULL;
        }
        if (space) return space;
        return n == 1 ? CGColorSpaceCreateDeviceGray() : n == 3 ? CGColorSpaceCreateDeviceRGB() : n == 4 ? CGColorSpaceCreateDeviceCMYK() : NULL;
    }
    if (!strcmp(name, "CalRGB")) return CGColorSpaceCreateDeviceRGB();
    if (!strcmp(name, "CalGray")) return CGColorSpaceCreateDeviceGray();
    if (!strcmp(name, "Indexed")) {
        CGPDFObjectRef base = NULL;
        CGPDFInteger high = 0;
        CGPDFStringRef text = NULL;
        CGPDFStreamRef stream = NULL;
        if (!CGPDFArrayGetObject(array, 1, &base) || !CGPDFArrayGetInteger(array, 2, &high) || high < 0 || high > 255) return NULL;
        NSData *table = nil;
        CGPDFDataFormat format;
        if (CGPDFArrayGetString(array, 3, &text)) table = [NSData dataWithBytes:CGPDFStringGetBytePtr(text) length:CGPDFStringGetLength(text)];
        else if (CGPDFArrayGetStream(array, 3, &stream)) table = CFBridgingRelease(CGPDFStreamCopyData(stream, &format));
        CGColorSpaceRef under = create_space(base, depth + 1), space = NULL;
        if (under && table.length >= (NSUInteger)(high + 1) * CGColorSpaceGetNumberOfComponents(under)) space = CGColorSpaceCreateIndexed(under, high, table.bytes);
        CGColorSpaceRelease(under);
        return space;
    }
    return NULL;
}

// An image whose samples are stored plainly (after unpacking).
static CGImageRef create_plain(CGPDFDictionaryRef d, NSData *data) CF_RETURNS_RETAINED {
    CGPDFInteger w = 0, h = 0, bits = 8;
    CGPDFBoolean mask = 0;
    CGPDFObjectRef object = NULL;
    CGPDFDictionaryGetInteger(d, "Width", &w);
    CGPDFDictionaryGetInteger(d, "Height", &h);
    CGPDFDictionaryGetInteger(d, "BitsPerComponent", &bits);
    CGPDFDictionaryGetBoolean(d, "ImageMask", &mask);
    if (mask) bits = 1;
    if (w <= 0 || h <= 0 || w > 30000 || h > 30000) return NULL;
    CGColorSpaceRef space = mask ? CGColorSpaceCreateDeviceGray() : CGPDFDictionaryGetObject(d, "ColorSpace", &object) ? create_space(object, 0) : NULL;
    if (!space) return NULL;
    BOOL indexed = CGColorSpaceGetModel(space) == kCGColorSpaceModelIndexed;
    size_t parts = indexed ? 1 : CGColorSpaceGetNumberOfComponents(space), samples, pixel, row, size;
    CGImageRef image = NULL;
    CGFloat decode[8];
    CGPDFArrayRef given = NULL;
    if ((parts == 1 || parts == 3 || parts == 4) && (bits == 1 || bits == 2 || bits == 4 || bits == 8 || bits == 16)
        && !__builtin_mul_overflow((size_t)w, parts, &samples) && !__builtin_mul_overflow(samples, (size_t)bits, &pixel)
        && !__builtin_mul_overflow(pixel / 8 + (pixel % 8 != 0), (size_t)h, &size)) {
        row = pixel / 8 + (pixel % 8 != 0);
        BOOL has_decode = CGPDFDictionaryGetArray(d, "Decode", &given) && CGPDFArrayGetCount(given) == parts * 2;
        for (size_t i = 0; has_decode && i < parts * 2; i++) {
            CGPDFReal v = 0;
            CGPDFArrayGetNumber(given, i, &v);
            decode[i] = v;
        }
        if (data.length >= size) {
            CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
            image = CGImageCreate(w, h, bits, bits * parts, row, space, (CGBitmapInfo)kCGImageAlphaNone, provider, has_decode ? decode : NULL, NO, kCGRenderingIntentDefault);
            CGDataProviderRelease(provider);
        }
    }
    CGColorSpaceRelease(space);
    return image;
}

static NSDictionary *pictures_inside(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    Walk walk = walk_document(doc);
    NSString *folder = path.stringByDeletingLastPathComponent;
    NSMutableArray *parts = [NSMutableArray array];
    // Transparency is kept as a second image that belongs to the first; it is not a picture of its own.
    NSMutableSet *masks = [NSMutableSet set];
    for (NSValue *v in walk.images) {
        CGPDFStreamRef soft = NULL;
        if (CGPDFDictionaryGetStream(CGPDFStreamGetDictionary(v.pointerValue), "SMask", &soft)) [masks addObject:[NSValue valueWithPointer:soft]];
    }
    NSUInteger skipped = 0, seen = 0;
    for (NSValue *v in walk.images) @autoreleasepool {
        if ([masks containsObject:v]) continue;
        CGPDFStreamRef stream = v.pointerValue, soft = NULL;
        CGPDFDictionaryRef d = CGPDFStreamGetDictionary(stream);
        CGPDFDataFormat format;
        NSData *data = CFBridgingRelease(CGPDFStreamCopyData(stream, &format));
        CGPDFDictionaryGetStream(d, "SMask", &soft);
        NSString *ending = nil;
        NSData *out = nil;
        if (data && format != CGPDFDataFormatRaw && !soft) {
            ending = format == CGPDFDataFormatJPEG2000 ? @"jp2" : @"jpg";
            out = data;
        } else if (data) {
            CGImageRef image = NULL;
            if (format == CGPDFDataFormatRaw) image = create_plain(d, data);
            else {
                CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
                image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
                if (source) CFRelease(source);
            }
            if (image && soft) {
                NSData *alpha = CFBridgingRelease(CGPDFStreamCopyData(soft, &format));
                CGImageRef gray = alpha && format == CGPDFDataFormatRaw ? create_plain(CGPDFStreamGetDictionary(soft), alpha) : NULL;
                if (gray) {
                    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
                    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
                    CGContextClipToMask(c, CGRectMake(0, 0, w, h), gray);
                    CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
                    CGImageRelease(image);
                    image = CGBitmapContextCreateImage(c);
                    CGContextRelease(c);
                    CGColorSpaceRelease(space);
                    CGImageRelease(gray);
                }
            }
            // PNG cannot hold print colors, TIFF can.
            BOOL cmyk = image && CGColorSpaceGetModel(CGImageGetColorSpace(image)) == kCGColorSpaceModelCMYK;
            ending = cmyk ? @"tiff" : @"png";
            out = image ? encode(image, cmyk ? UTTypeTIFF : UTTypePNG, 0) : nil;
            CGImageRelease(image);
        }
        NSString *temp = out ? cbw_kit_temp(folder, ending) : nil;
        if (temp && [out writeToFile:temp atomically:NO]) [parts addObject:@[temp, [NSString stringWithFormat:@"%@ picture %lu", stem_of(path), parts.count + 1], ending]];
        else skipped++;
        cbw_kit_progress((double)++seen / walk.images.count);
    }
    if (!parts.count) {
        *why = skipped ? @"The pictures in this PDF are stored in a way this tool cannot save." : @"There are no pictures inside this PDF. Drawings and text are not pictures: use PDF to PNG.";
        return nil;
    }
    NSArray *made = place_in_new_folder(parts, folder, [stem_of(path) stringByAppendingString:@" pictures"], why);
    return made ? @{@"files": made, @"skipped": @(skipped)} : nil;
}

// The mark macOS puts on downloads, so that opening the file is checked. What came with the PDF is
// passed on; a PDF without one still holds files nobody has vouched for.
static BOOL quarantine(NSString *from, NSString *to) {
    char mark[1024];
    ssize_t length = getxattr(from.fileSystemRepresentation, "com.apple.quarantine", mark, sizeof mark, 0, 0);
    NSArray<NSString *> *parts = length > 0 ? [[[NSString alloc] initWithBytes:mark length:length encoding:NSUTF8StringEncoding] componentsSeparatedByString:@";"] : nil;
    NSString *fresh = [NSString stringWithFormat:@"0081;%08lx;Complete Blood Work;%@", (long)time(NULL), NSUUID.UUID.UUIDString];
    NSCharacterSet *not_hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"].invertedSet;
    if (parts.count == 4 && parts[0].length && parts[0].length <= 4 && [parts[0] rangeOfCharacterFromSet:not_hex].location == NSNotFound) {
        // The first field can say the person already approved the file. That is not true of what was inside it.
        unsigned long flags = (strtoul(parts[0].UTF8String, NULL, 16) & ~0x40ul) | 0x01;
        fresh = [NSString stringWithFormat:@"%04lx;%@;%@;%@", flags, parts[1], parts[2], parts[3]];
    }
    const char *bytes = fresh.UTF8String;
    return setxattr(to.fileSystemRepresentation, "com.apple.quarantine", bytes, strlen(bytes), 0, 0) == 0;
}

// Whether any of these has files tucked inside, which a new copy would not carry.
static NSDictionary *attached(NSDictionary *args, NSString **why) {
    (void)why;
    BOOL any = NO;
    for (NSString *file in args[@"files"]) @autoreleasepool {
        if (![file.pathExtension.lowercaseString isEqualToString:@"pdf"]) continue;
        NSString *problem = nil;
        PDFDocument *doc = open_any(file, &problem);
        any = any || (doc && !doc.isLocked && attachments_of(doc).count);
    }
    return @{@"any": any ? @YES : @NO};
}

static NSDictionary *files_inside(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    NSArray<NSDictionary *> *found = attachments_of(doc);
    if (!found.count) {
        *why = @"There are no files attached inside this PDF.";
        return nil;
    }
    NSString *folder = path.stringByDeletingLastPathComponent;
    NSMutableArray *parts = [NSMutableArray array];
    for (NSDictionary *a in found) {
        NSString *name = a[@"name"], *ending = name.pathExtension;
        NSString *temp = cbw_kit_temp(folder, @"bin");
        if (!temp || ![a[@"data"] writeToFile:temp atomically:NO]) {
            *why = cannot_save;
            return nil;
        }
        if (!quarantine(path, temp)) {
            *why = @"The files could not be marked as coming from outside, so none were saved. Try a folder on this Mac's own disk.";
            return nil;
        }
        [parts addObject:@[temp, ending.length ? name.stringByDeletingPathExtension : name, ending]];
    }
    NSArray *made = place_in_new_folder(parts, folder, [stem_of(path) stringByAppendingString:@" attachments"], why);
    return made ? @{@"files": made} : nil;
}

#pragma mark - Redaction: matching

// Text as it is compared: full-width forms and ligatures spelled out, no accents, no capitals, and
// none of the invisible characters. `map` gets the place in `text` of every unit of the result.
static NSString *folded(NSString *text, NSMutableData *map) {
    NSMutableString *out = [NSMutableString string];
    static NSCharacterSet *unseen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSCharacterSet.nonBaseCharacterSet mutableCopy];
        [set addCharactersInString:@"\u00ad\u200b\u200c\u200d\u200e\u200f\u2060\ufeff\u034f"];
        unseen = set;
    });
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences usingBlock:^(NSString *part, NSRange range, NSRange all, BOOL *stop) {
        (void)all; (void)stop;
        // Curly and straight quotes are one. Before the spelling out, which makes an acute accent a space.
        NSMutableString *straight = [part mutableCopy];
        for (NSUInteger i = 0; i < straight.length; i++) {
            unichar c = [straight characterAtIndex:i];
            if (c == 0x2018 || c == 0x2019 || c == 0x201a || c == 0x201b || c == 0x02bc || c == 0x02b9 || c == 0x2032 || c == 0x60 || c == 0xb4 || c == 0xff07) [straight replaceCharactersInRange:NSMakeRange(i, 1) withString:@"'"];
            else if (c == 0x201c || c == 0x201d || c == 0x201e || c == 0x201f || c == 0x2033 || c == 0xff02) [straight replaceCharactersInRange:NSMakeRange(i, 1) withString:@"\""];
        }
        NSMutableString *plain = [straight.decomposedStringWithCompatibilityMapping mutableCopy];
        for (NSUInteger i = plain.length; i-- > 0;) if ([unseen characterIsMember:[plain characterAtIndex:i]]) [plain deleteCharactersInRange:NSMakeRange(i, 1)];
        NSString *flat = [plain stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil];
        [out appendString:flat];
        for (NSUInteger i = 0; i < flat.length; i++) [map appendBytes:&range length:sizeof range];
    }];
    return out;
}

// One pattern for a word, also finding it when it is cut at the end of a line or, if it is long,
// written with spaces, hyphens or dots inside.
static NSRegularExpression *pattern_for(NSString *word) {
    NSString *flat = [folded(word, nil) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSCharacterSet *dashes = [NSCharacterSet characterSetWithCharactersInString:@"-\u2010\u2011\u2012\u2013\u2014\u2015\u2212"];
    NSMutableArray<NSString *> *units = [NSMutableArray array];
    __block NSUInteger letters = 0;
    [flat enumerateSubstringsInRange:NSMakeRange(0, flat.length) options:NSStringEnumerationByComposedCharacterSequences usingBlock:^(NSString *part, NSRange r, NSRange all, BOOL *stop) {
        (void)r; (void)all; (void)stop;
        [units addObject:part];
        if ([NSCharacterSet.alphanumericCharacterSet characterIsMember:[part characterAtIndex:0]]) letters++;
    }];
    // Punctuation and space alone would match nothing at all, or everything.
    NSCharacterSet *empty = [NSCharacterSet characterSetWithCharactersInString:@"-\u2010\u2011\u2012\u2013\u2014\u2015\u2212.'\" \t\n\r\u00a0"];
    BOOL something = NO;
    for (NSString *unit in units) something = something || ![empty characterIsMember:[unit characterAtIndex:0]];
    if (!something) return nil;
    NSString *dash = @"[\\p{Pd}\\u2212]";
    NSMutableString *pattern = [NSMutableString string];
    if (letters >= 6) {
        for (NSString *unit in units) {
            unichar c = [unit characterAtIndex:0];
            if ([NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:c] || [dashes characterIsMember:c] || c == '.' || c == '\'') continue;
            if (pattern.length) [pattern appendString:@"[\\s\\p{Pd}\\u2212.']*"];
            [pattern appendString:[NSRegularExpression escapedPatternForString:unit]];
        }
    } else {
        BOOL after_letter = NO, space = NO;
        for (NSString *unit in units) {
            unichar c = [unit characterAtIndex:0];
            if ([NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:c]) {
                if (!space) [pattern appendString:@"\\s+"];
                space = YES;
                after_letter = NO;
                continue;
            }
            space = NO;
            if ([dashes characterIsMember:c]) {
                [pattern appendFormat:@"%@?(?:[^\\S\\n\\r]*[\\n\\r\\u2028\\u2029]\\s*)?", dash];
                after_letter = NO;
                continue;
            }
            if (c == '\'') {
                [pattern appendString:@"'?(?:[^\\S\\n\\r]*[\\n\\r\\u2028\\u2029]\\s*)?"];
                after_letter = NO;
                continue;
            }
            BOOL letter = [NSCharacterSet.alphanumericCharacterSet characterIsMember:c];
            if (letter && after_letter) [pattern appendFormat:@"(?:%@?[^\\S\\n\\r]*[\\n\\r\\u2028\\u2029]\\s*)?", dash];
            [pattern appendString:[NSRegularExpression escapedPatternForString:unit]];
            after_letter = letter;
        }
    }
    return pattern.length ? [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil] : nil;
}

static BOOL mentions(NSString *text, NSArray<NSRegularExpression *> *words) {
    if (![text isKindOfClass:NSString.class] || !text.length) return NO;
    NSString *flat = folded(text, nil);
    for (NSRegularExpression *word in words) if ([word firstMatchInString:flat options:0 range:NSMakeRange(0, flat.length)]) return YES;
    return NO;
}

#pragma mark - Redaction: reading a whole file

// The strings written in a content stream. Pieces of one text array run together.
static NSString *strings_in(NSData *data) {
    const uint8_t *p = data.bytes;
    NSMutableData *out = [NSMutableData data];
    NSUInteger n = data.length;
    BOOL in_array = NO;
    for (NSUInteger i = 0; i < n; i++) {
        uint8_t c = p[i];
        if (c == '[') in_array = YES;
        else if (c == ']') {
            in_array = NO;
            [out appendBytes:" | " length:3];
        } else if (c == '(') {
            int depth = 1;
            for (i++; i < n; i++) {
                uint8_t b = p[i];
                if (b == '\\' && i + 1 < n) {
                    b = p[++i];
                    if (b >= '0' && b <= '7') {
                        int v = b - '0';
                        for (int k = 0; k < 2 && i + 1 < n && p[i + 1] >= '0' && p[i + 1] <= '7'; k++) v = v * 8 + p[++i] - '0';
                        b = (uint8_t)v;
                    } else if (b == 'n' || b == 'r' || b == 't') b = ' ';
                    else if (b == '\n' || b == '\r') continue;
                } else if (b == '(') depth++;
                else if (b == ')' && --depth == 0) break;
                [out appendBytes:&b length:1];
            }
            if (!in_array) [out appendBytes:" | " length:3];
        } else if (c == '<' && i + 1 < n && p[i + 1] == '<') {
            i++;
        } else if (c == '<') {
            int high = -1;
            for (i++; i < n && p[i] != '>'; i++) {
                int v = p[i] >= '0' && p[i] <= '9' ? p[i] - '0' : (p[i] | 32) >= 'a' && (p[i] | 32) <= 'f' ? (p[i] | 32) - 'a' + 10 : -1;
                if (v < 0) continue;
                if (high < 0) high = v;
                else {
                    uint8_t b = (uint8_t)(high * 16 + v);
                    [out appendBytes:&b length:1];
                    high = -1;
                }
            }
            if (!in_array) [out appendBytes:" | " length:3];
        }
    }
    return [[NSString alloc] initWithData:out encoding:NSWindowsCP1252StringEncoding] ?: [[NSString alloc] initWithData:out encoding:NSISOLatin1StringEncoding];
}

#pragma mark - Redaction: what one page draws

typedef struct { NSMutableString *text; CGPDFOperatorTableRef table; int depth; } Drawn;

static void show_string(Drawn *d, CGPDFStringRef s) {
    NSData *bytes = [NSData dataWithBytes:CGPDFStringGetBytePtr(s) length:CGPDFStringGetLength(s)];
    [d->text appendString:[[NSString alloc] initWithData:bytes encoding:NSWindowsCP1252StringEncoding] ?: [[NSString alloc] initWithData:bytes encoding:NSISOLatin1StringEncoding]];
}

static void scan_content(CGPDFContentStreamRef content, Drawn *d) {
    CGPDFScannerRef scanner = CGPDFScannerCreate(content, d->table, d);
    CGPDFScannerScan(scanner);
    CGPDFScannerRelease(scanner);
}

// A form or an annotation's picture. `fallback` serves one that names no resources of its own.
static void scan_form(CGPDFStreamRef form, CGPDFDictionaryRef fallback, CGPDFContentStreamRef parent, Drawn *d) {
    CGPDFDictionaryRef resources = NULL;
    if (!CGPDFDictionaryGetDictionary(CGPDFStreamGetDictionary(form), "Resources", &resources)) resources = fallback;
    if (d->depth > 12 || !resources) return;
    CGPDFContentStreamRef content = CGPDFContentStreamCreateWithStream(form, resources, parent);
    d->depth++;
    [d->text appendString:@" | "];
    scan_content(content, d);
    [d->text appendString:@" | "];
    d->depth--;
    CGPDFContentStreamRelease(content);
}

static void op_show(CGPDFScannerRef scanner, void *info) {
    CGPDFStringRef s = NULL;
    if (CGPDFScannerPopString(scanner, &s)) show_string(info, s);
}

static void op_next_line_show(CGPDFScannerRef scanner, void *info) {
    [((Drawn *)info)->text appendString:@" | "];
    op_show(scanner, info);
}

static void op_show_array(CGPDFScannerRef scanner, void *info) {
    CGPDFArrayRef array = NULL;
    if (!CGPDFScannerPopArray(scanner, &array)) return;
    for (size_t i = 0; i < CGPDFArrayGetCount(array); i++) {
        CGPDFStringRef s = NULL;
        if (CGPDFArrayGetString(array, i, &s)) show_string(info, s);
    }
}

// Text placed somewhere else is not the same run of words.
static void op_move(CGPDFScannerRef scanner, void *info) {
    (void)scanner;
    [((Drawn *)info)->text appendString:@" | "];
}

static void op_draw(CGPDFScannerRef scanner, void *info) {
    Drawn *d = info;
    const char *name = NULL;
    CGPDFStreamRef stream = NULL;
    if (!CGPDFScannerPopName(scanner, &name)) return;
    CGPDFContentStreamRef parent = CGPDFScannerGetContentStream(scanner);
    CGPDFObjectRef object = CGPDFContentStreamGetResource(parent, "XObject", name);
    if (!object || !CGPDFObjectGetValue(object, kCGPDFObjectTypeStream, &stream)) return;
    if (![name_value(CGPDFStreamGetDictionary(stream), "Subtype") isEqual:@"Form"]) return;
    CGPDFDictionaryRef none = NULL;
    scan_form(stream, none, parent, d);
}

// Words given to screen readers in place of what is drawn.
static void op_marked(CGPDFScannerRef scanner, void *info) {
    Drawn *d = info;
    CGPDFObjectRef object = NULL;
    CGPDFDictionaryRef properties = NULL;
    CGPDFStringRef s = NULL;
    const char *name = NULL;
    if (!CGPDFScannerPopObject(scanner, &object)) return;
    if (CGPDFObjectGetValue(object, kCGPDFObjectTypeName, &name)) object = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "Properties", name);
    if (object && CGPDFObjectGetValue(object, kCGPDFObjectTypeDictionary, &properties) && CGPDFDictionaryGetString(properties, "ActualText", &s))
        [d->text appendFormat:@" | %@ | ", CFBridgingRelease(CGPDFStringCopyTextString(s))];
}

// Everything a page writes: its own content, and the pictures of the annotations that get drawn
// onto it. Annotations that say a word themselves are boxed whole, so they are left out.
static NSString *written_on(PDFPage *page, NSArray<NSRegularExpression *> *words) {
    CGPDFOperatorTableRef table = CGPDFOperatorTableCreate();
    CGPDFOperatorTableSetCallback(table, "Tj", op_show);
    CGPDFOperatorTableSetCallback(table, "'", op_next_line_show);
    CGPDFOperatorTableSetCallback(table, "\"", op_next_line_show);
    CGPDFOperatorTableSetCallback(table, "TJ", op_show_array);
    for (NSString *move in @[@"Td", @"TD", @"Tm", @"T*", @"BT"]) CGPDFOperatorTableSetCallback(table, move.UTF8String, op_move);
    CGPDFOperatorTableSetCallback(table, "Do", op_draw);
    CGPDFOperatorTableSetCallback(table, "BDC", op_marked);
    Drawn d = {[NSMutableString string], table, 0};
    CGPDFContentStreamRef content = CGPDFContentStreamCreateWithPage(page.pageRef);
    scan_content(content, &d);
    CGPDFContentStreamRelease(content);
    CGPDFDictionaryRef dictionary = CGPDFPageGetDictionary(page.pageRef), resources = NULL;
    CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources);
    CGPDFArrayRef annotations = NULL;
    if (CGPDFDictionaryGetArray(dictionary, "Annots", &annotations)) for (size_t i = 0; i < CGPDFArrayGetCount(annotations); i++) {
        CGPDFDictionaryRef a = NULL, looks = NULL, states = NULL;
        CGPDFStreamRef look = NULL;
        CGPDFStringRef value = NULL;
        CGPDFInteger flags = 0;
        if (!CGPDFArrayGetDictionary(annotations, i, &a)) continue;
        NSString *kind = name_value(a, "Subtype");
        CGPDFDictionaryGetInteger(a, "F", &flags);
        if ([kind isEqual:@"Link"] || [kind isEqual:@"Popup"] || (flags & (2 | 32))) continue;
        BOOL boxed = NO;
        for (NSString *key in @[@"Contents", @"V"]) if (CGPDFDictionaryGetString(a, key.UTF8String, &value)) boxed = boxed || mentions(CFBridgingRelease(CGPDFStringCopyTextString(value)), words);
        if (boxed || !CGPDFDictionaryGetDictionary(a, "AP", &looks)) continue;
        NSString *state = name_value(a, "AS");
        if (!CGPDFDictionaryGetStream(looks, "N", &look) && state && CGPDFDictionaryGetDictionary(looks, "N", &states)) CGPDFDictionaryGetStream(states, state.UTF8String, &look);
        if (look) scan_form(look, resources, NULL, &d);
    }
    CGPDFOperatorTableRelease(table);
    return d.text;
}

static BOOL bytes_mention(NSData *data, NSArray *words) {
    NSString *utf8 = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (mentions(utf8 ?: [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding], words)) return YES;
    const uint8_t *p = data.bytes;
    if (data.length > 1 && ((p[0] == 0xfe && p[1] == 0xff) || (p[0] == 0xff && p[1] == 0xfe) || memchr(p, 0, data.length)))
        return mentions([[NSString alloc] initWithData:data encoding:NSUTF16StringEncoding], words);
    return NO;
}

@interface CbwSearch : NSObject {
@public
    NSArray<NSRegularExpression *> *words;
    BOOL content, result; // Whether to read page content, and whether this is the file just made
    NSUInteger hits;
    BOOL carries_files;
    NSMutableArray<NSArray *> *todo;
    NSMutableSet<NSValue *> *seen;
}
@end

@implementation CbwSearch

- (void)add:(CGPDFObjectType)type pointer:(const void *)pointer {
    NSValue *value = [NSValue valueWithPointer:pointer];
    if (!pointer || [seen containsObject:value]) return;
    [seen addObject:value];
    [todo addObject:@[@(type), value]];
}

- (void)object:(CGPDFObjectRef)object {
    CGPDFObjectType type = CGPDFObjectGetType(object);
    const char *name = NULL;
    CGPDFStringRef string = NULL;
    void *pointer = NULL;
    if (type == kCGPDFObjectTypeName) {
        if (CGPDFObjectGetValue(object, type, &name) && mentions(@(name), words)) hits++;
    } else if (type == kCGPDFObjectTypeString) {
        if (CGPDFObjectGetValue(object, type, &string) && mentions(CFBridgingRelease(CGPDFStringCopyTextString(string)), words)) hits++;
    } else if (type == kCGPDFObjectTypeArray || type == kCGPDFObjectTypeDictionary || type == kCGPDFObjectTypeStream) {
        if (CGPDFObjectGetValue(object, type, &pointer)) [self add:type pointer:pointer];
    }
}

- (void)dictionary:(CGPDFDictionaryRef)d {
    CGPDFDictionaryApplyBlock(d, ^bool(const char *key, CGPDFObjectRef value, void *info) {
        (void)info;
        // Names that describe how the file is built, not what it says.
        static const char *const built[] = {"Type", "Subtype", "Filter", "ColorSpace", "ProcSet", "BaseFont", "FontName", "Encoding", "CIDSystemInfo", "S"};
        for (size_t i = 0; i < sizeof built / sizeof *built; i++) if (!strcmp(key, built[i])) return true;
        // The Mac writes these itself on the new file.
        if (self->result && (!strcmp(key, "Producer") || !strcmp(key, "CreationDate") || !strcmp(key, "ModDate"))) return true;
        if (!strcmp(key, "EF") || !strcmp(key, "EmbeddedFiles")) self->carries_files = YES;
        [self object:value];
        return true;
    }, NULL);
}

- (void)stream:(CGPDFStreamRef)stream {
    CGPDFDictionaryRef d = CGPDFStreamGetDictionary(stream);
    [self add:kCGPDFObjectTypeDictionary pointer:d];
    NSString *type = name_value(d, "Type"), *subtype = name_value(d, "Subtype");
    CGPDFInteger number = 0;
    if ([subtype isEqual:@"Image"] || CGPDFDictionaryGetInteger(d, "Length1", &number) || [@[@"Type1C", @"CIDFontType0C", @"OpenType"] containsObject:subtype ?: @""]) return;
    if (!type && !subtype && CGPDFDictionaryGetInteger(d, "N", &number)) return; // A color profile
    BOOL file = [type isEqual:@"EmbeddedFile"], xml = [type isEqual:@"Metadata"] || [subtype isEqual:@"XML"];
    if (file) carries_files = YES;
    if (!file && !xml && !content) return;
    CGPDFDataFormat format;
    NSData *data = CFBridgingRelease(CGPDFStreamCopyData(stream, &format));
    if (file || xml) {
        if (bytes_mention(data, words)) hits++;
    } else if ([data rangeOfData:[@"begincmap" dataUsingEncoding:NSASCIIStringEncoding] options:0 range:NSMakeRange(0, data.length)].location == NSNotFound) {
        if (mentions(strings_in(data), words)) hits++;
    }
}

- (void)read:(CGPDFDocumentRef)doc {
    todo = [NSMutableArray array];
    seen = [NSMutableSet set];
    [self add:kCGPDFObjectTypeDictionary pointer:CGPDFDocumentGetCatalog(doc)];
    [self add:kCGPDFObjectTypeDictionary pointer:CGPDFDocumentGetInfo(doc)];
    while (todo.count) @autoreleasepool {
        NSArray *next = todo.lastObject;
        [todo removeLastObject];
        void *pointer = [next[1] pointerValue];
        CGPDFObjectType type = [next[0] intValue];
        if (type == kCGPDFObjectTypeDictionary) [self dictionary:pointer];
        else if (type == kCGPDFObjectTypeStream) [self stream:pointer];
        else for (size_t i = 0; i < CGPDFArrayGetCount(pointer); i++) {
            CGPDFObjectRef item = NULL;
            if (CGPDFArrayGetObject(pointer, i, &item)) [self object:item];
        }
    }
}

@end

static CbwSearch *search(CGPDFDocumentRef doc, NSArray *words, BOOL content, BOOL result) {
    CbwSearch *found = [CbwSearch new];
    found->words = words;
    found->content = content;
    found->result = result;
    [found read:doc];
    return found;
}

#pragma mark - Redaction

// Only the place and where it leads: nothing else a link carried comes along.
static PDFAnnotation *plain_link(PDFAnnotation *a, PDFDocument *from, PDFDocument *out, NSArray *words) {
    if (![a.type isEqual:@"Link"]) return nil;
    PDFAnnotation *link = [[PDFAnnotation alloc] initWithBounds:a.bounds forType:PDFAnnotationSubtypeLink withProperties:nil];
    PDFBorder *none = [PDFBorder new];
    none.lineWidth = 0;
    link.border = none;
    PDFDestination *to = destination_of(a);
    if (to.page) {
        link.action = [[PDFActionGoTo alloc] initWithDestination:[[PDFDestination alloc] initWithPage:[out pageAtIndex:[from indexForPage:to.page]] atPoint:to.point]];
        return link;
    }
    NSURL *url = a.URL ?: ([a.action isKindOfClass:PDFActionURL.class] ? ((PDFActionURL *)a.action).URL : nil);
    if (![@[@"http", @"https", @"mailto"] containsObject:url.scheme.lowercaseString ?: @""]) return nil;
    if (mentions(url.absoluteString, words) || mentions(url.absoluteString.stringByRemovingPercentEncoding, words)) return nil;
    link.action = [[PDFActionURL alloc] initWithURL:url];
    return link;
}

// Counts each word on a page and boxes what it can. NO when some match could not be boxed.
static BOOL find_on_page(PDFPage *page, NSArray<NSRegularExpression *> *words, NSMutableArray<NSValue *> *boxes, NSUInteger *counts, NSUInteger *missed) {
    NSString *text = page.string ?: @"";
    NSMutableData *map = [NSMutableData data];
    NSString *flat = folded(text, map);
    const NSRange *at = map.bytes;
    for (NSUInteger w = 0; w < words.count; w++) {
        NSArray *matches = [words[w] matchesInString:flat options:0 range:NSMakeRange(0, flat.length)];
        NSUInteger real = 0;
        for (NSTextCheckingResult *m in matches) {
            if (!m.range.length || NSMaxRange(m.range) > map.length / sizeof(NSRange)) continue;
            real++;
            NSRange first = at[m.range.location], last = at[NSMaxRange(m.range) - 1];
            PDFSelection *s = [page selectionForRange:NSMakeRange(first.location, NSMaxRange(last) - first.location)];
            NSUInteger before = boxes.count;
            if (mentions(s.string, @[words[w]])) for (PDFSelection *line in s.selectionsByLine) {
                CGRect box = [line boundsForPage:page];
                if (box.size.width > 0 && box.size.height > 0) [boxes addObject:[NSValue valueWithRect:box]];
            }
            if (boxes.count == before) {
                *missed = w;
                return NO;
            }
        }
        counts[w] = MAX(counts[w], real);
    }
    return YES;
}

static NSDictionary *redact(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    NSArray<NSString *> *list = args[@"words"];
    NSMutableArray<NSRegularExpression *> *words = [NSMutableArray array];
    for (NSString *word in list) {
        NSRegularExpression *pattern = pattern_for(word);
        if (!pattern) {
            *why = [NSString stringWithFormat:@"\"%@\" has no letters or numbers to search for.", word];
            return nil;
        }
        [words addObject:pattern];
    }
    // Everything visible is first drawn into the pages themselves, so that form answers and typed
    // comments are searched and covered like any other text. Nothing else of them is kept.
    PDFDocument *flat = [[PDFDocument alloc] initWithData:pdf_data(@{}, ^(CGContextRef c) {
        for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
            PDFPage *page = [doc pageAtIndex:i];
            begin_page(c, [page boundsForBox:kPDFDisplayBoxMediaBox]);
            draw_content(c, page);
            draw_annotations(c, page);
            CGPDFContextEndPage(c);
            cbw_kit_progress((double)(i + 1) / doc.pageCount * 0.4);
        }
    })];
    if (flat.pageCount != doc.pageCount) {
        *why = @"That PDF could not be redacted.";
        return nil;
    }
    NSMutableDictionary<NSNumber *, NSMutableArray<NSValue *> *> *boxes = [NSMutableDictionary dictionary];
    NSMutableData *totals = [NSMutableData dataWithLength:words.count * sizeof(NSUInteger)];
    NSString *problem = nil;
    for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
        PDFPage *page = [doc pageAtIndex:i];
        NSMutableArray<NSValue *> *here = [NSMutableArray array];
        NSMutableData *own = [NSMutableData dataWithLength:totals.length], *drawn = [NSMutableData dataWithLength:totals.length];
        NSUInteger missed = 0;
        if (!find_on_page(page, words, here, own.mutableBytes, &missed) || !find_on_page([flat pageAtIndex:i], words, here, drawn.mutableBytes, &missed)) {
            problem = [NSString stringWithFormat:@"\"%@\" is on page %lu but its place could not be found, so it cannot be covered safely.", list[missed], i + 1];
            break;
        }
        // What the page writes is checked by itself: more of a word there than was boxed means some of it
        // cannot be seen as text, and would be left behind.
        NSString *written = folded(written_on(page, words), [NSMutableData data]);
        for (NSUInteger w = 0; w < words.count; w++) {
            NSUInteger covered = MAX(((NSUInteger *)own.bytes)[w], ((NSUInteger *)drawn.bytes)[w]);
            if ([words[w] numberOfMatchesInString:written options:0 range:NSMakeRange(0, written.length)] > covered) {
                problem = [NSString stringWithFormat:@"\"%@\" is written on page %lu in a form that cannot be covered safely, so no file was made.", list[w], i + 1];
                break;
            }
            ((NSUInteger *)totals.mutableBytes)[w] += covered;
        }
        if (problem) break;
        for (PDFAnnotation *a in page.annotations)
            if (![a.type isEqual:@"Link"] && (mentions(a.contents, words) || mentions(a.widgetStringValue, words))) [here addObject:[NSValue valueWithRect:a.bounds]];
        if (here.count) boxes[@(i)] = here;
    }
    if (problem) {
        *why = problem;
        return nil;
    }
    NSMutableArray *found = [NSMutableArray array];
    NSUInteger on_pages = 0;
    for (NSUInteger w = 0; w < words.count; w++) {
        NSUInteger n = ((NSUInteger *)totals.bytes)[w];
        on_pages += n;
        [found addObject:@(n)];
    }
    // Notes, bookmarks, details, hidden records and attached files.
    NSUInteger elsewhere = search(doc.documentRef, words, NO, NO)->hits;
    if (!on_pages && !elsewhere && !boxes.count) {
        // Written in the pages but not readable as text there: nothing could be covered.
        *why = search(doc.documentRef, words, YES, NO)->hits
            ? @"Those words are in this PDF in a form that cannot be covered safely, so no file was made."
            : @"None of those words are in this PDF. Words inside pictures and scans cannot be found.";
        return nil;
    }

    __block BOOL drawn_all = YES;
    NSData *data = pdf_data(@{}, ^(CGContextRef c) {
        for (NSUInteger i = 0; drawn_all && i < doc.pageCount; i++) @autoreleasepool {
            PDFPage *page = [flat pageAtIndex:i];
            if (!boxes[@(i)]) {
                begin_page(c, [page boundsForBox:kPDFDisplayBoxMediaBox]);
                draw_content(c, page);
                CGPDFContextEndPage(c);
                continue;
            }
            // The page becomes a picture of its visible area, in its own space, with the words blacked out.
            CGRect area = [[doc pageAtIndex:i] boundsForBox:kPDFDisplayBoxCropBox];
            double k = 200.0 / 72;
            size_t w = 0, h = 0, bytes = 0;
            CGContextRef b = NULL;
            if (pixel_size(area.size, 5000, &k, &w, &h, &bytes)) {
                CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                b = CGBitmapContextCreate(NULL, w, h, 8, 0, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
                CGColorSpaceRelease(space);
            }
            if (!b) {
                drawn_all = NO;
                break;
            }
            CGContextSetRGBFillColor(b, 1, 1, 1, 1);
            CGContextFillRect(b, CGRectMake(0, 0, w, h));
            CGContextScaleCTM(b, k, k);
            CGContextTranslateCTM(b, -area.origin.x, -area.origin.y);
            draw_content(b, page);
            CGContextSetRGBFillColor(b, 0, 0, 0, 1);
            for (NSValue *box in boxes[@(i)]) CGContextFillRect(b, CGRectInset(box.rectValue, -1.5, -1.5));
            CGImageRef image = CGBitmapContextCreateImage(b);
            CGContextRelease(b);
            NSData *jpeg = image ? encode(image, UTTypeJPEG, 0) : nil;
            CGImageRelease(image);
            CGDataProviderRef provider = jpeg ? CGDataProviderCreateWithCFData((__bridge CFDataRef)jpeg) : NULL;
            CGImageRef packed = provider ? CGImageCreateWithJPEGDataProvider(provider, NULL, YES, kCGRenderingIntentDefault) : NULL;
            CGDataProviderRelease(provider);
            if (!packed) {
                drawn_all = NO;
                break;
            }
            begin_page(c, area);
            CGContextDrawImage(c, CGRectMake(area.origin.x, area.origin.y, w / k, h / k), packed);
            CGImageRelease(packed);
            CGPDFContextEndPage(c);
            cbw_kit_progress(0.4 + (double)(i + 1) / doc.pageCount * 0.5);
        }
    });
    PDFDocument *out = drawn_all ? [[PDFDocument alloc] initWithData:data] : nil;
    if (out.pageCount != doc.pageCount) {
        *why = @"A page could not be drawn, so no file was made. It may be too large.";
        return nil;
    }
    NSMutableDictionary<NSNumber *, PDFPage *> *moved = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < out.pageCount; i++) moved[@(i)] = [out pageAtIndex:i];
    for (NSUInteger i = 0; i < out.pageCount; i++) @autoreleasepool {
        PDFPage *from = [doc pageAtIndex:i], *to = [out pageAtIndex:i];
        if (!boxes[@(i)]) for (PDFDisplayBox box = kPDFDisplayBoxCropBox; box <= kPDFDisplayBoxArtBox; box++) [to setBounds:[from boundsForBox:box] forBox:box];
        to.rotation = from.rotation;
        for (PDFAnnotation *a in from.annotations) {
            PDFAnnotation *link = plain_link(a, doc, out, words);
            if (link) [to addAnnotation:link];
        }
    }
    if (doc.outlineRoot.numberOfChildren) {
        PDFOutline *root = [PDFOutline new];
        copy_outline(doc.outlineRoot, root, doc, moved, ^BOOL(NSString *label) { return !mentions(label, words); });
        if (root.numberOfChildren) out.outlineRoot = root;
    }
    NSString *folder = path.stringByDeletingLastPathComponent, *temp = cbw_kit_temp(folder, @"pdf");
    if (!temp || ![out writeToURL:[NSURL fileURLWithPath:temp]]) {
        *why = cannot_save;
        return nil;
    }
    // Read the saved file as a stranger would, before calling it redacted.
    PDFDocument *check = [[PDFDocument alloc] initWithURL:[NSURL fileURLWithPath:temp]];
    BOOL clean = check.pageCount == doc.pageCount;
    for (NSUInteger i = 0; clean && i < check.pageCount; i++) @autoreleasepool { clean = !mentions([check pageAtIndex:i].string, words); }
    if (clean) {
        CbwSearch *left = search(check.documentRef, words, YES, YES);
        clean = !left->hits && !left->carries_files;
    }
    if (!clean) {
        *why = @"Those words could not be removed completely, so no file was made.";
        return nil;
    }
    NSString *name = mentions(args[@"name"], words) ? @"Redacted" : args[@"name"];
    NSString *placed = cbw_kit_place(temp, folder, name, @"pdf");
    if (!placed) {
        *why = cannot_save;
        return nil;
    }
    NSMutableArray *pages = [NSMutableArray array];
    for (NSUInteger i = 0; i < doc.pageCount; i++) if (boxes[@(i)]) [pages addObject:@(i + 1)];
    return @{@"files": @[placed], @"found": found, @"elsewhere": @(elsewhere), @"pages": pages};
}

#pragma mark - Text documents to PDF

// Nothing may be fetched from the internet, so everything that could point at it is taken out.
static NSString *offline_html(NSString *html) {
    NSArray *rules = @[@"(?is)<(script|iframe|object|video|audio|svg|noscript)\\b.*?</\\1\\s*>",
                       @"(?is)<(script|iframe|frame|object|embed|video|audio|source|img|image|input|link|base|meta)\\b[^>]*>",
                       @"(?i)@import[^;]*;?", @"(?i)url\\s*\\([^)]*\\)", @"(?i)\\s(background|srcset|poster)\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)"];
    for (NSString *rule in rules) html = [html stringByReplacingOccurrencesOfString:rule withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, html.length)];
    return html;
}

// The HTML reader asks this before it fetches anything. Only the page itself is let through.
@interface CbwOffline : NSObject
@end

@implementation CbwOffline
- (NSURLRequest *)webView:(id)view resource:(id)identifier willSendRequest:(NSURLRequest *)request redirectResponse:(NSURLResponse *)response fromDataSource:(id)source {
    (void)view; (void)identifier; (void)response; (void)source;
    return [request.URL.scheme.lowercaseString isEqualToString:@"about"] ? request : nil;
}
@end

// The blocking is done here, by the delegate, whatever the page holds. The base address is not a
// file, so that a page cannot read this Mac's files into the PDF.
// With a load delegate the reader leaves out bullets, numbers and their indents. The lists are still
// named on each paragraph, so they are written back.
static void mark_lists(NSMutableAttributedString *text) {
    NSMutableArray<NSValue *> *paragraphs = [NSMutableArray array];
    [text.string enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByParagraphs | NSStringEnumerationSubstringNotRequired usingBlock:^(NSString *part, NSRange range, NSRange all, BOOL *stop) {
        (void)part; (void)range; (void)stop;
        [paragraphs addObject:[NSValue valueWithRange:all]];
    }];
    NSMapTable<NSTextList *, NSNumber *> *numbers = [NSMapTable strongToStrongObjectsMapTable];
    NSMutableArray *marks = [NSMutableArray array];
    for (NSValue *value in paragraphs) {
        NSRange range = value.rangeValue;
        NSParagraphStyle *style = [text attribute:NSParagraphStyleAttributeName atIndex:range.location effectiveRange:NULL];
        NSTextList *list = style.textLists.lastObject;
        if (!list || [text.string characterAtIndex:range.location] == '\t') continue;
        NSInteger number = [numbers objectForKey:list] ? [numbers objectForKey:list].integerValue + 1 : list.startingItemNumber;
        [numbers setObject:@(number) forKey:list];
        NSMutableParagraphStyle *indented = [style mutableCopy];
        double edge = 28.0 * style.textLists.count;
        indented.firstLineHeadIndent = 0;
        indented.headIndent = edge;
        indented.tabStops = @[[[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:edge - 18 options:@{}], [[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:edge options:@{}]];
        [marks addObject:@[value, [NSString stringWithFormat:@"\t%@\t", [list markerForItemNumber:number]], indented]];
    }
    // From the end, so that the places found above still hold.
    for (NSArray *mark in marks.reverseObjectEnumerator) {
        NSRange range = [mark[0] rangeValue];
        [text addAttribute:NSParagraphStyleAttributeName value:mark[2] range:range];
        NSMutableDictionary *look = [[text attributesAtIndex:range.location effectiveRange:NULL] mutableCopy];
        [look removeObjectForKey:NSLinkAttributeName];
        [look removeObjectForKey:NSUnderlineStyleAttributeName];
        [text insertAttributedString:[[NSAttributedString alloc] initWithString:mark[1] attributes:look] atIndex:range.location];
    }
}

static NSMutableAttributedString *html_text(NSString *html) {
    CbwOffline *offline = [CbwOffline new];
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithData:[html dataUsingEncoding:NSUTF8StringEncoding]
        options:@{NSDocumentTypeDocumentOption: NSHTMLTextDocumentType, NSCharacterEncodingDocumentOption: @(NSUTF8StringEncoding),
                  NSWebResourceLoadDelegateDocumentOption: offline, NSBaseURLDocumentOption: [NSURL URLWithString:@"about:blank"]}
        documentAttributes:nil error:nil];
    mark_lists(text);
    return text;
}

static NSData *paginate(NSAttributedString *text, double width, double height, double margin) {
    NSTextStorage *storage = [[NSTextStorage alloc] initWithAttributedString:text];
    NSLayoutManager *layout = [NSLayoutManager new];
    [storage addLayoutManager:layout];
    NSSize room = NSMakeSize(width - 2 * margin, height - 2 * margin);
    NSMutableArray<NSTextContainer *> *containers = [NSMutableArray array];
    // One container per page, until every glyph has a place.
    for (NSUInteger placed = 0; containers.count < 3000;) {
        NSTextContainer *container = [[NSTextContainer alloc] initWithSize:room];
        container.lineFragmentPadding = 0;
        [layout addTextContainer:container];
        [containers addObject:container];
        [layout ensureLayoutForTextContainer:container];
        NSRange range = [layout glyphRangeForTextContainer:container];
        placed = NSMaxRange(range);
        if (placed >= layout.numberOfGlyphs || !range.length) break;
    }
    NSUInteger pages = containers.count;
    return pdf_data(@{}, ^(CGContextRef c) {
        for (NSUInteger i = 0; i < pages; i++) @autoreleasepool {
            begin_page(c, CGRectMake(0, 0, width, height));
            CGContextSaveGState(c);
            CGContextTranslateCTM(c, 0, height);
            CGContextScaleCTM(c, 1, -1);
            NSGraphicsContext *old = NSGraphicsContext.currentContext;
            NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:c flipped:YES];
            NSRange range = [layout glyphRangeForTextContainer:containers[i]];
            [layout drawBackgroundForGlyphRange:range atPoint:NSMakePoint(margin, margin)];
            [layout drawGlyphsForGlyphRange:range atPoint:NSMakePoint(margin, margin)];
            NSGraphicsContext.currentContext = old;
            CGContextRestoreGState(c);
            NSRange letters = [layout characterRangeForGlyphRange:range actualGlyphRange:NULL];
            [storage enumerateAttribute:NSLinkAttributeName inRange:letters options:0 usingBlock:^(id link, NSRange r, BOOL *stop) {
                (void)stop;
                NSURL *url = [link isKindOfClass:NSURL.class] ? link : [link isKindOfClass:NSString.class] ? [NSURL URLWithString:link] : nil;
                if (!url || !([url.scheme isEqual:@"http"] || [url.scheme isEqual:@"https"] || [url.scheme isEqual:@"mailto"])) return;
                NSRect box = [layout boundingRectForGlyphRange:[layout glyphRangeForCharacterRange:r actualCharacterRange:NULL] inTextContainer:containers[i]];
                CGPDFContextSetURLForRect(c, (__bridge CFURLRef)url, CGRectMake(margin + box.origin.x, height - margin - NSMaxY(box), box.size.width, box.size.height));
            }];
            CGPDFContextEndPage(c);
            cbw_kit_progress((double)(i + 1) / pages);
        }
    });
}

// kind: "text" or "html" from `text`; "file" reads `file` as whatever it is.
static NSDictionary *document_pdf(NSDictionary *args, NSString **why) {
    NSString *kind = args[@"kind"], *file = args[@"file"];
    double size = [args[@"size"] doubleValue];
    NSMutableAttributedString *text = nil;
    NSString *source = args[@"text"];
    if (file.length && ![kind isEqualToString:@"word"]) {
        NSData *raw = [NSData dataWithContentsOfFile:file];
        if (!raw || raw.length > 4 * 1024 * 1024) {
            *why = raw ? @"That file is too big to lay out. The limit is 4 MB." : @"That file could not be opened.";
            return nil;
        }
        if (![kind isEqualToString:@"rtf"]) {
            source = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
            if (!source) source = [[NSString alloc] initWithData:raw encoding:NSWindowsCP1252StringEncoding];
            if (!source) {
                *why = @"That file is not plain text.";
                return nil;
            }
        }
    }
    if ([kind isEqualToString:@"text"]) {
        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.lineSpacing = size * 0.2;
        NSFont *font = [args[@"mono"] boolValue] ? [NSFont fontWithName:@"Menlo" size:size] : [NSFont fontWithName:@"Helvetica" size:size];
        text = [[NSMutableAttributedString alloc] initWithString:[source stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"] attributes:@{NSFontAttributeName: font, NSParagraphStyleAttributeName: style}];
    } else if ([kind isEqualToString:@"html"]) {
        // The Mac's HTML reader only works on the program's first thread.
        if (!NSThread.isMainThread) {
            *why = @"Web pages can only be converted from the app or the command line.";
            return nil;
        }
        text = html_text(offline_html(source));
    } else {
        NSAttributedStringDocumentType type = nil;
        NSString *ending = file.pathExtension.lowercaseString;
        if ([ending isEqualToString:@"docx"]) type = NSOfficeOpenXMLTextDocumentType;
        else if ([ending isEqualToString:@"doc"]) type = NSDocFormatTextDocumentType;
        else if ([ending isEqualToString:@"odt"]) type = NSOpenDocumentTextDocumentType;
        else if ([ending isEqualToString:@"rtf"]) type = NSRTFTextDocumentType;
        else if ([ending isEqualToString:@"rtfd"]) type = NSRTFDTextDocumentType;
        if (!type) {
            *why = @"Please choose a Word, OpenDocument or Rich Text file.";
            return nil;
        }
        text = [[NSMutableAttributedString alloc] initWithURL:[NSURL fileURLWithPath:file] options:@{NSDocumentTypeDocumentOption: type} documentAttributes:nil error:nil];
    }
    if (!text.length) {
        *why = @"There is no text in that document.";
        return nil;
    }
    double width = [args[@"w"] doubleValue], height = [args[@"h"] doubleValue], margin = [args[@"margin"] doubleValue];
    // Paper is white, so text is never a color that follows the system's light or dark look.
    [text enumerateAttribute:NSForegroundColorAttributeName inRange:NSMakeRange(0, text.length) options:0 usingBlock:^(NSColor *color, NSRange r, BOOL *stop) {
        (void)stop;
        if (!color || color.type == NSColorTypeCatalog) [text addAttribute:NSForegroundColorAttributeName value:NSColor.blackColor range:r];
    }];
    [text enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, text.length) options:0 usingBlock:^(NSTextAttachment *a, NSRange r, BOOL *stop) {
        (void)r; (void)stop;
        NSImage *image = a.image ?: (a.fileWrapper.regularFileContents ? [[NSImage alloc] initWithData:a.fileWrapper.regularFileContents] : nil);
        if (!image.size.width) return;
        double k = MIN(1, MIN((width - 2 * margin) / image.size.width, (height - 2 * margin) * 0.9 / image.size.height));
        a.image = image;
        a.bounds = NSMakeRect(0, 0, image.size.width * k, image.size.height * k);
    }];
    NSData *data = paginate(text, width, height, margin);
    NSString *folder = file.length ? file.stringByDeletingLastPathComponent : args[@"folder"];
    NSString *placed = save_data(data, folder, args[@"name"], @"pdf", why);
    return placed ? @{@"files": @[placed]} : nil;
}

#pragma mark - Business documents

typedef struct { CGContextRef c; double top, width, height, margin; int page, pages; } Sheet;

static NSAttributedString *styled(NSString *text, double size, BOOL bold, NSColor *color, NSTextAlignment align) {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = align;
    style.lineBreakMode = NSLineBreakByWordWrapping;
    NSFont *font = [NSFont fontWithName:bold ? @"HelveticaNeue-Bold" : @"HelveticaNeue" size:size];
    return [[NSAttributedString alloc] initWithString:text attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: color, NSParagraphStyleAttributeName: style}];
}

static double height_of(NSAttributedString *s, double width) {
    if (!s.length) return 0;
    CTFramesetterRef setter = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef)s);
    CGSize size = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRangeMake(0, 0), NULL, CGSizeMake(width, CGFLOAT_MAX), NULL);
    CFRelease(setter);
    return ceil(size.height) + 1;
}

// Draws with its top edge `top` points below the top of the sheet. Returns its height.
static double put(Sheet *sheet, NSAttributedString *s, double x, double top, double width) {
    double height = height_of(s, width);
    if (!height || !sheet->c) return height;
    CTFramesetterRef setter = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef)s);
    CGPathRef path = CGPathCreateWithRect(CGRectMake(x, sheet->height - top - height, width, height), NULL);
    CTFrameRef frame = CTFramesetterCreateFrame(setter, CFRangeMake(0, 0), path, NULL);
    CGContextSetTextMatrix(sheet->c, CGAffineTransformIdentity);
    CTFrameDraw(frame, sheet->c);
    CFRelease(frame);
    CGPathRelease(path);
    CFRelease(setter);
    return height;
}

static void rule(Sheet *sheet, double x, double top, double width, double thickness, NSColor *color) {
    if (!sheet->c) return;
    CGContextSetFillColorWithColor(sheet->c, color.CGColor);
    CGContextFillRect(sheet->c, CGRectMake(x, sheet->height - top - thickness, width, thickness));
}

static NSColor *grey(double v) { return [NSColor colorWithSRGBRed:v green:v blue:v alpha:1]; }

static void end_sheet(Sheet *sheet, NSString *foot) {
    if (!sheet->c) return;
    double wide = sheet->width - 2 * sheet->margin, top = sheet->height - sheet->margin + 8;
    put(sheet, styled(foot, 8, NO, grey(0.45), NSTextAlignmentLeft), sheet->margin, top, wide - 90);
    put(sheet, styled([NSString stringWithFormat:@"Page %d of %d", sheet->page, sheet->pages], 8, NO, grey(0.45), NSTextAlignmentRight), sheet->margin + wide - 90, top, 90);
    CGPDFContextEndPage(sheet->c);
}

static void next_sheet(Sheet *sheet, NSString *foot) {
    if (sheet->page) end_sheet(sheet, foot);
    sheet->page++;
    sheet->top = sheet->margin;
    if (sheet->c) begin_page(sheet->c, CGRectMake(0, 0, sheet->width, sheet->height));
}

// A small heading, a name and an address. Returns the height.
static double party(Sheet *sheet, NSString *label, NSString *address, double x, double top, double width) {
    if (!address.length) return 0;
    double t = top;
    t += put(sheet, styled(label.uppercaseString, 8, YES, grey(0.42), NSTextAlignmentLeft), x, t, width) + 3;
    NSArray<NSString *> *lines = [address componentsSeparatedByString:@"\n"];
    t += put(sheet, styled(lines.firstObject, 11, YES, grey(0.1), NSTextAlignmentLeft), x, t, width);
    if (lines.count > 1) t += 1 + put(sheet, styled([[lines subarrayWithRange:NSMakeRange(1, lines.count - 1)] componentsJoinedByString:@"\n"], 9.5, NO, grey(0.1), NSTextAlignmentLeft), x, t + 1, width);
    return t - top;
}

// {title, from, to_label, to, also_label, also, meta: [[label, value]], columns: [{title, wide}],
//  rows: [[text]], totals: [[label, value]], notes, foot}. All finished text: no sums are done here.
static int lay_out(Sheet *sheet, NSDictionary *d) {
    NSColor *black = grey(0.1), *soft = grey(0.42), *accent = [NSColor colorWithSRGBRed:0.13 green:0.27 blue:0.45 alpha:1];
    NSString *foot = d[@"foot"];
    double left = sheet->margin, wide = sheet->width - 2 * sheet->margin, bottom = sheet->height - sheet->margin - 6;
    next_sheet(sheet, foot);

    // Who it is from on the left, what it is and its details on the right.
    NSArray<NSString *> *from = [d[@"from"] componentsSeparatedByString:@"\n"];
    double half = wide * 0.52, y = sheet->top;
    y += put(sheet, styled(from.firstObject ?: @"", 14, YES, black, NSTextAlignmentLeft), left, y, half);
    if (from.count > 1) y += 2 + put(sheet, styled([[from subarrayWithRange:NSMakeRange(1, from.count - 1)] componentsJoinedByString:@"\n"], 9.5, NO, soft, NSTextAlignmentLeft), left, y + 2, half);
    double rx = left + wide - wide * 0.44, rw = wide * 0.44, ry = sheet->top;
    ry += put(sheet, styled(d[@"title"], 22, YES, accent, NSTextAlignmentRight), rx, ry - 4, rw) + 4;
    for (NSArray<NSString *> *m in d[@"meta"]) {
        NSAttributedString *value = styled(m[1], 9.5, NO, black, NSTextAlignmentRight);
        double h = MAX(height_of(value, rw - 92), 13);
        put(sheet, styled(m[0], 9.5, NO, soft, NSTextAlignmentRight), rx, ry, 86);
        put(sheet, value, rx + 92, ry, rw - 92);
        ry += h + 2;
    }
    sheet->top = MAX(y, ry) + 16;
    rule(sheet, left, sheet->top, wide, 1.5, accent);
    sheet->top += 14;
    double to_height = party(sheet, d[@"to_label"], d[@"to"], left, sheet->top, wide * 0.46);
    double also_height = party(sheet, d[@"also_label"], d[@"also"], left + wide * 0.54, sheet->top, wide * 0.46);
    if (to_height || also_height) sheet->top += MAX(to_height, also_height) + 18;

    // Columns that hold numbers are as wide as their widest entry; the others share what is left.
    NSArray<NSDictionary *> *columns = d[@"columns"];
    NSArray<NSArray<NSString *> *> *rows = d[@"rows"];
    double column_widths[12] = {0}, taken = 0, shares = 0, pad = 6;
    double *widths = column_widths;
    NSUInteger n = MIN(columns.count, (NSUInteger)12);
    for (NSUInteger i = 0; i < n; i++) {
        double share = [columns[i][@"wide"] doubleValue];
        if (share) { shares += share; continue; }
        double most = [styled([columns[i][@"title"] uppercaseString], 8, YES, soft, NSTextAlignmentLeft) size].width;
        for (NSArray<NSString *> *row in rows) most = MAX(most, [styled(row[i], 9.5, NO, black, NSTextAlignmentLeft) size].width);
        widths[i] = MIN(ceil(most) + 2 * pad + 4, wide * 0.3);
        taken += widths[i];
    }
    for (NSUInteger i = 0; i < n; i++) if ([columns[i][@"wide"] doubleValue]) widths[i] = (wide - taken) * [columns[i][@"wide"] doubleValue] / shares;

    void (^header)(void) = ^{
        rule(sheet, left, sheet->top, wide, 19, grey(0.93));
        double x = left;
        for (NSUInteger i = 0; i < n; i++) {
            NSTextAlignment align = [columns[i][@"wide"] doubleValue] || [columns[i][@"left"] boolValue] ? NSTextAlignmentLeft : NSTextAlignmentRight;
            put(sheet, styled([columns[i][@"title"] uppercaseString], 8, YES, soft, align), x + pad, sheet->top + 4.5, widths[i] - 2 * pad);
            x += widths[i];
        }
        sheet->top += 19;
    };
    header();
    for (NSArray<NSString *> *row in rows) @autoreleasepool {
        double tall = 13;
        for (NSUInteger i = 0; i < n; i++) tall = MAX(tall, height_of(styled(row[i], 9.5, NO, black, NSTextAlignmentLeft), widths[i] - 2 * pad));
        tall += 9;
        if (sheet->top + tall > bottom) {
            next_sheet(sheet, foot);
            header();
        }
        double x = left;
        for (NSUInteger i = 0; i < n; i++) {
            NSTextAlignment align = [columns[i][@"wide"] doubleValue] || [columns[i][@"left"] boolValue] ? NSTextAlignmentLeft : NSTextAlignmentRight;
            put(sheet, styled(row[i], 9.5, NO, black, align), x + pad, sheet->top + 4.5, widths[i] - 2 * pad);
            x += widths[i];
        }
        sheet->top += tall;
        rule(sheet, left, sheet->top, wide, 0.5, grey(0.85));
    }

    // The totals stay together.
    NSArray<NSArray<NSString *> *> *totals = d[@"totals"];
    if (totals.count) {
        double value_width = 60;
        for (NSArray<NSString *> *t in totals) value_width = MAX(value_width, ceil([styled(t[1], 12, YES, black, NSTextAlignmentLeft) size].width) + 8);
        double label_width = 160, block = totals.count * 17 + 14, x = left + wide - pad - value_width - label_width;
        if (sheet->top + block > bottom) next_sheet(sheet, foot);
        sheet->top += 8;
        for (NSUInteger i = 0; i < totals.count; i++) {
            BOOL last = i + 1 == totals.count;
            if (last) {
                rule(sheet, x, sheet->top + 1, label_width + value_width + pad, 1.2, accent);
                sheet->top += 7;
            }
            put(sheet, styled(totals[i][0], last ? 12 : 9.5, last, last ? black : soft, NSTextAlignmentRight), x, sheet->top, label_width - 14);
            put(sheet, styled(totals[i][1], last ? 12 : 9.5, last, black, NSTextAlignmentRight), x + label_width, sheet->top, value_width);
            sheet->top += 17;
        }
    }

    NSString *notes = d[@"notes"];
    if (notes.length) {
        sheet->top += 16;
        if (sheet->top + 40 > bottom) next_sheet(sheet, foot);
        sheet->top += put(sheet, styled(@"NOTES", 8, YES, soft, NSTextAlignmentLeft), left, sheet->top, wide) + 3;
        for (NSString *paragraph in [notes componentsSeparatedByString:@"\n"]) @autoreleasepool {
            NSAttributedString *s = styled(paragraph.length ? paragraph : @" ", 9.5, NO, black, NSTextAlignmentLeft);
            double h = height_of(s, wide);
            if (sheet->top + h > bottom) next_sheet(sheet, foot);
            sheet->top += put(sheet, s, left, sheet->top, wide);
        }
    }
    end_sheet(sheet, foot);
    return sheet->page;
}

static NSDictionary *paper(NSDictionary *args, NSString **why) {
    (void)args; (void)why;
    BOOL metric = [[NSLocale.currentLocale objectForKey:NSLocaleUsesMetricSystem] boolValue];
    NSDateFormatter *iso = [NSDateFormatter new];
    iso.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    iso.dateFormat = @"yyyy-MM-dd";
    return @{@"metric": metric ? @YES : @NO, @"today": [iso stringFromDate:NSDate.date]};
}

static NSDictionary *business(NSDictionary *args, NSString **why) {
    NSString *folder = args[@"folder"];
    if (!folder.length) folder = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    double width = [args[@"w"] doubleValue], height = [args[@"h"] doubleValue];
    // Laid out once to count the pages, then drawn.
    __block Sheet sheet = {NULL, 0, width, height, 48, 0, 0};
    int pages = lay_out(&sheet, args);
    if (pages > 200) {
        *why = @"That is too long for one document. Split the lines over two.";
        return nil;
    }
    NSData *data = pdf_data(@{(id)kCGPDFContextTitle: args[@"name"]}, ^(CGContextRef c) {
        sheet = (Sheet){c, 0, width, height, 48, 0, pages};
        lay_out(&sheet, args);
    });
    NSString *placed = save_data(data, folder, args[@"name"], @"pdf", why);
    return placed ? @{@"files": @[placed], @"pages": @(pages)} : nil;
}

#pragma mark -

NSDictionary *cbw_kit_pdf(NSString *job, NSDictionary *args, NSString **why) {
    struct { NSString *name; NSDictionary *(*run)(NSDictionary *, NSString **); } jobs[] = {
        {@"info", info}, {@"build", build}, {@"stamp", stamp}, {@"impose", impose}, {@"crop", crop},
        {@"to_pictures", to_pictures}, {@"from_pictures", from_pictures}, {@"words", words}, {@"save_text", save_text},
        {@"details", details}, {@"compress", shrink}, {@"security", security}, {@"flatten", flatten},
        {@"pictures_inside", pictures_inside}, {@"files_inside", files_inside}, {@"attached", attached}, {@"redact", redact},
        {@"convert", document_pdf}, {@"document", business}, {@"paper", paper},
    };
    for (size_t i = 0; i < sizeof jobs / sizeof *jobs; i++) if ([job isEqualToString:jobs[i].name]) {
        @try {
            return jobs[i].run(args, why);
        } @catch (NSException *e) {
            // PDFKit raises on some broken files.
            *why = @"That file could not be read. It may be damaged.";
            return nil;
        }
    }
    *why = @"This tool is missing.";
    return nil;
}
