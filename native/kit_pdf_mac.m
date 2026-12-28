#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <PDFKit/PDFKit.h>
#import <Quartz/Quartz.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <sys/stat.h>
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

static void add_attachment(CGPDFDictionaryRef spec, NSString *called, NSMutableArray *found, NSMutableSet *seen) {
    CGPDFDictionaryRef ef = NULL;
    CGPDFStreamRef stream = NULL;
    if (!CGPDFDictionaryGetDictionary(spec, "EF", &ef) || (!CGPDFDictionaryGetStream(ef, "UF", &stream) && !CGPDFDictionaryGetStream(ef, "F", &stream))) return;
    NSValue *key = [NSValue valueWithPointer:stream];
    if ([seen containsObject:key]) return;
    [seen addObject:key];
    CGPDFDataFormat format;
    NSData *data = CFBridgingRelease(CGPDFStreamCopyData(stream, &format));
    NSString *name = (pdf_text(spec, "UF") ?: pdf_text(spec, "F") ?: called).lastPathComponent;
    while ([name hasPrefix:@"."]) name = [name substringFromIndex:1];
    if (data) [found addObject:@{@"name": name.length ? name : @"Attachment", @"data": data}];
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
    for (NSDictionary *one in args[@"files"]) @autoreleasepool {
        NSString *path = one[@"file"];
        PDFDocument *doc = open_pdf(path, why), *out = nil;
        if (doc) {
            NSArray<NSArray *> *pages = one[@"stamps"];
            out = redrawn(doc, ^(CGContextRef c, PDFPage *page, NSUInteger i) {
                if (i < pages.count) for (NSDictionary *s in pages[i]) draw_stamp(c, page, s);
            });
            out.documentAttributes = doc.documentAttributes;
            fields = fields || has_fields(doc);
        }
        NSString *placed = out ? save_doc(out, path.stringByDeletingLastPathComponent, one[@"name"], nil, why) : nil;
        if (!placed) {
            for (NSString *file in made) unlink(file.fileSystemRepresentation);
            if (!*why) *why = @"That PDF could not be changed.";
            return nil;
        }
        [made addObject:placed];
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

// RGBA of the crop area as seen, `k` pixels to a point.
static NSData *render(PDFPage *page, double k, size_t *out_w, size_t *out_h) {
    NSSize s = shown_size(page);
    size_t w = (size_t)MAX(1, round(s.width * k)), h = (size_t)MAX(1, round(s.height * k));
    NSMutableData *pixels = [NSMutableData dataWithLength:w * h * 4];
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

// The part of the page with anything on it, in points of the page as seen. Empty for a blank page.
static CGRect ink_box(PDFPage *page) {
    size_t w = 0, h = 0;
    NSData *pixels = render(page, 1, &w, &h);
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
    for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
        if (![chosen containsObject:@(i)]) continue;
        PDFPage *page = [doc pageAtIndex:i];
        NSSize s = shown_size(page);
        CGRect seen = CGRectMake(t[0].doubleValue, t[3].doubleValue, s.width - t[0].doubleValue - t[2].doubleValue, s.height - t[1].doubleValue - t[3].doubleValue);
        if (automatic) {
            CGRect found = ink_box(page);
            if (CGRectIsEmpty(found)) continue;
            seen = CGRectIntersection(CGRectInset(found, -t[0].doubleValue, -t[0].doubleValue), CGRectMake(0, 0, s.width, s.height));
        }
        if (seen.size.width < 18 || seen.size.height < 18 || CGRectIsNull(seen)) {
            *why = [NSString stringWithFormat:@"That would cut away all of page %lu. Use smaller numbers.", i + 1];
            return nil;
        }
        CGRect box = CGRectApplyAffineTransform(seen, CGAffineTransformInvert(raw_to_shown(page)));
        [page setBounds:box forBox:kPDFDisplayBoxCropBox];
        cbw_kit_progress((double)(i + 1) / doc.pageCount);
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
    for (NSNumber *n in pages) @autoreleasepool {
        PDFPage *page = [doc pageAtIndex:n.unsignedIntegerValue];
        NSSize s = shown_size(page);
        // Never more than 10,000 pixels on a side.
        double dpi = MIN([args[@"dpi"] doubleValue], 10000 * 72 / MAX(1, MAX(s.width, s.height)));
        size_t w = 0, h = 0;
        NSData *pixels = render(page, dpi / 72, &w, &h);
        CGImageRef image = pixels ? create_image(pixels, w, h) : NULL;
        NSData *data = image ? encode(image, png ? UTTypePNG : UTTypeJPEG, dpi) : nil;
        CGImageRelease(image);
        NSString *temp = data ? cbw_kit_temp(folder, ending) : nil;
        if (!temp || ![data writeToFile:temp atomically:NO]) {
            *why = cannot_save;
            return nil;
        }
        [parts addObject:@[temp, [NSString stringWithFormat:@"%@ page %0*lu", stem_of(path), digits, n.unsignedIntegerValue + 1], ending]];
        cbw_kit_progress((double)parts.count / pages.count);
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
static NSDictionary *compress(NSDictionary *args, NSString **why) {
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
        if (![doc unlockWithPassword:given]) {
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
            for (PDFAnnotation *a in page.annotations) {
                if ([a.type isEqual:@"Link"] || [a.type isEqual:@"Popup"] || !a.shouldDisplay) continue;
                CGContextSaveGState(c);
                [a drawWithBox:kPDFDisplayBoxMediaBox inContext:c];
                CGContextRestoreGState(c);
            }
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
        if (space) return space;
        return n == 1 ? CGColorSpaceCreateDeviceGray() : n == 4 ? CGColorSpaceCreateDeviceCMYK() : CGColorSpaceCreateDeviceRGB();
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
    size_t parts = indexed ? 1 : CGColorSpaceGetNumberOfComponents(space), row = (w * parts * bits + 7) / 8;
    CGFloat decode[10];
    CGPDFArrayRef given = NULL;
    BOOL has_decode = CGPDFDictionaryGetArray(d, "Decode", &given) && CGPDFArrayGetCount(given) == parts * 2;
    for (size_t i = 0; has_decode && i < parts * 2; i++) {
        CGPDFReal v = 0;
        CGPDFArrayGetNumber(given, i, &v);
        decode[i] = v;
    }
    CGImageRef image = NULL;
    if (data.length >= row * h) {
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
        image = CGImageCreate(w, h, bits, bits * parts, row, space, (CGBitmapInfo)kCGImageAlphaNone, provider, has_decode ? decode : NULL, NO, kCGRenderingIntentDefault);
        CGDataProviderRelease(provider);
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
        [parts addObject:@[temp, ending.length ? name.stringByDeletingPathExtension : name, ending]];
    }
    NSArray *made = place_in_new_folder(parts, folder, [stem_of(path) stringByAppendingString:@" attachments"], why);
    return made ? @{@"files": made} : nil;
}

#pragma mark - Redaction

// One line of text as a reader sees it: words cut at the end of a line are put together again.
static NSString *as_read(NSString *text) {
    NSString *joined = [text stringByReplacingOccurrencesOfString:@"-\n" withString:@""];
    NSArray *parts = [joined componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [[parts filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
}

static NSUInteger count_in(NSString *text, NSString *word) {
    NSUInteger n = 0;
    NSRange at = NSMakeRange(0, text.length);
    while (at.length) {
        NSRange hit = [text rangeOfString:word options:NSCaseInsensitiveSearch range:at];
        if (hit.location == NSNotFound) break;
        n++;
        at = NSMakeRange(NSMaxRange(hit), text.length - NSMaxRange(hit));
    }
    return n;
}

static BOOL mentions(NSString *text, NSArray<NSString *> *list) {
    if (![text isKindOfClass:NSString.class]) return NO;
    for (NSString *word in list) if ([text rangeOfString:word options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}

static BOOL annotation_mentions(PDFAnnotation *a, NSArray *list) {
    NSURL *url = a.URL ?: ([a.action isKindOfClass:PDFActionURL.class] ? ((PDFActionURL *)a.action).URL : nil);
    return mentions(a.contents, list) || mentions(a.widgetStringValue, list) || mentions(a.userName, list) || mentions(a.popup.contents, list) || mentions(a.fieldName, list) || mentions(url.absoluteString.stringByRemovingPercentEncoding, list) || mentions(url.absoluteString, list);
}

static NSDictionary *redact(NSDictionary *args, NSString **why) {
    NSString *path = args[@"file"];
    PDFDocument *doc = open_pdf(path, why);
    if (!doc) return nil;
    NSArray<NSString *> *list = args[@"words"];
    NSMutableDictionary<NSNumber *, NSMutableArray<NSValue *> *> *boxes = [NSMutableDictionary dictionary];
    NSMutableArray *found = [NSMutableArray array]; // hits per word
    NSMutableDictionary<NSString *, NSNumber *> *per_page = [NSMutableDictionary dictionary];
    void (^mark)(NSUInteger, CGRect) = ^(NSUInteger page, CGRect box) {
        if (!boxes[@(page)]) boxes[@(page)] = [NSMutableArray array];
        [boxes[@(page)] addObject:[NSValue valueWithRect:box]];
    };
    for (NSUInteger w = 0; w < list.count; w++) @autoreleasepool {
        NSUInteger hits = 0;
        for (PDFSelection *s in [doc findString:list[w] withOptions:NSCaseInsensitiveSearch]) {
            hits++;
            for (PDFPage *first in s.pages) {
                NSString *key = [NSString stringWithFormat:@"%lu/%lu", w, [doc indexForPage:first]];
                per_page[key] = @(per_page[key].integerValue + 1);
            }
            for (PDFSelection *line in s.selectionsByLine) for (PDFPage *page in line.pages) mark([doc indexForPage:page], [line boundsForPage:page]);
        }
        [found addObject:@(hits)];
    }
    NSUInteger elsewhere = 0;
    for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
        PDFPage *page = [doc pageAtIndex:i];
        NSString *text = as_read(page.string ?: @"");
        for (NSUInteger w = 0; w < list.count; w++) {
            if (count_in(text, list[w]) > per_page[[NSString stringWithFormat:@"%lu/%lu", w, i]].unsignedIntegerValue) {
                *why = [NSString stringWithFormat:@"\"%@\" is split over two lines on page %lu, so it cannot be covered safely. Add each part on its own line.", list[w], i + 1];
                return nil;
            }
        }
        for (PDFAnnotation *a in page.annotations) if (annotation_mentions(a, list)) {
            elsewhere++;
            mark(i, a.bounds);
        }
    }
    __block NSUInteger labels = 0;
    for (id value in doc.documentAttributes.allValues) if (mentions([value isKindOfClass:NSArray.class] ? [value componentsJoinedByString:@" "] : value, list)) elsewhere++;
    NSMutableIndexSet *flat = [NSMutableIndexSet indexSet];
    for (NSNumber *n in boxes) [flat addIndex:n.unsignedIntegerValue];

    NSData *data = pdf_data(@{}, ^(CGContextRef c) {
        for (NSUInteger i = 0; i < doc.pageCount; i++) @autoreleasepool {
            PDFPage *page = [doc pageAtIndex:i];
            if (![flat containsIndex:i]) {
                begin_page(c, [page boundsForBox:kPDFDisplayBoxMediaBox]);
                draw_content(c, page);
                CGPDFContextEndPage(c);
                continue;
            }
            // The page becomes a picture of its visible area, in its own space, with the words blacked out.
            CGRect area = [page boundsForBox:kPDFDisplayBoxCropBox];
            double k = MIN(200.0 / 72, 5000 / MAX(area.size.width, area.size.height));
            size_t w = (size_t)ceil(area.size.width * k), h = (size_t)ceil(area.size.height * k);
            CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef b = CGBitmapContextCreate(NULL, w, h, 8, 0, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
            CGColorSpaceRelease(space);
            CGContextSetRGBFillColor(b, 1, 1, 1, 1);
            CGContextFillRect(b, CGRectMake(0, 0, w, h));
            CGContextScaleCTM(b, k, k);
            CGContextTranslateCTM(b, -area.origin.x, -area.origin.y);
            draw_content(b, page);
            for (PDFAnnotation *a in page.annotations) {
                if (!a.shouldDisplay || [a.type isEqual:@"Popup"]) continue;
                CGContextSaveGState(b);
                [a drawWithBox:kPDFDisplayBoxMediaBox inContext:b];
                CGContextRestoreGState(b);
            }
            CGContextSetRGBFillColor(b, 0, 0, 0, 1);
            for (NSValue *box in boxes[@(i)]) CGContextFillRect(b, CGRectInset(box.rectValue, -1.5, -1.5));
            CGImageRef image = CGBitmapContextCreateImage(b);
            CGContextRelease(b);
            NSData *jpeg = encode(image, UTTypeJPEG, 0);
            CGImageRelease(image);
            CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)jpeg);
            CGImageRef packed = CGImageCreateWithJPEGDataProvider(provider, NULL, YES, kCGRenderingIntentDefault);
            CGDataProviderRelease(provider);
            begin_page(c, area);
            CGContextDrawImage(c, CGRectMake(area.origin.x, area.origin.y, w / k, h / k), packed);
            CGImageRelease(packed);
            CGPDFContextEndPage(c);
            cbw_kit_progress((double)(i + 1) / doc.pageCount * 0.9);
        }
    });
    PDFDocument *out = [[PDFDocument alloc] initWithData:data];
    if (out.pageCount != doc.pageCount) {
        *why = @"That PDF could not be redacted.";
        return nil;
    }
    carry_over(doc, out, flat, ^BOOL(PDFAnnotation *a) { return !annotation_mentions(a, list); }, ^BOOL(NSString *label) {
        if (!mentions(label, list)) return YES;
        labels++;
        return NO;
    });
    for (NSUInteger i = 0; i < out.pageCount; i++) if ([flat containsIndex:i]) [out pageAtIndex:i].rotation = [doc pageAtIndex:i].rotation;
    NSUInteger total = elsewhere + labels;
    for (NSNumber *n in found) total += n.unsignedIntegerValue;
    if (!total) {
        *why = @"None of those words are in this PDF. Words inside pictures and scans cannot be found.";
        return nil;
    }
    NSString *folder = path.stringByDeletingLastPathComponent, *temp = cbw_kit_temp(folder, @"pdf");
    if (!temp || ![out writeToURL:[NSURL fileURLWithPath:temp]]) {
        *why = cannot_save;
        return nil;
    }
    // Read the saved file as a stranger would, before calling it redacted.
    PDFDocument *check = [[PDFDocument alloc] initWithURL:[NSURL fileURLWithPath:temp]];
    BOOL clean = check.pageCount == doc.pageCount;
    for (NSUInteger i = 0; clean && i < check.pageCount; i++) @autoreleasepool {
        PDFPage *page = [check pageAtIndex:i];
        NSString *text = as_read(page.string ?: @"");
        for (NSString *word in list) if (count_in(text, word)) clean = NO;
        for (PDFAnnotation *a in page.annotations) if (annotation_mentions(a, list)) clean = NO;
    }
    if (!clean) {
        *why = @"Those words could not be removed completely, so no file was made.";
        return nil;
    }
    NSString *placed = cbw_kit_place(temp, folder, args[@"name"], @"pdf");
    if (!placed) {
        *why = cannot_save;
        return nil;
    }
    NSMutableArray *pages = [NSMutableArray array];
    [flat enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) { (void)stop; [pages addObject:@(i + 1)]; }];
    return @{@"files": @[placed], @"found": found, @"elsewhere": @(elsewhere + labels), @"pages": pages};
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
        NSString *html = offline_html(source);
        text = [[NSMutableAttributedString alloc] initWithData:[html dataUsingEncoding:NSUTF8StringEncoding]
            options:@{NSDocumentTypeDocumentAttribute: NSHTMLTextDocumentType, NSCharacterEncodingDocumentAttribute: @(NSUTF8StringEncoding)} documentAttributes:nil error:nil];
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

// {title, from, to_label, to, meta: [[label, value]], columns: [{title, wide}], rows: [[text]],
//  totals: [[label, value]], notes, foot}. All finished text: no sums are done here.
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
    if ([d[@"to"] length]) {
        double t = sheet->top;
        t += put(sheet, styled([d[@"to_label"] uppercaseString], 8, YES, soft, NSTextAlignmentLeft), left, t, half) + 3;
        NSArray<NSString *> *to = [d[@"to"] componentsSeparatedByString:@"\n"];
        t += put(sheet, styled(to.firstObject, 11, YES, black, NSTextAlignmentLeft), left, t, half);
        if (to.count > 1) t += 1 + put(sheet, styled([[to subarrayWithRange:NSMakeRange(1, to.count - 1)] componentsJoinedByString:@"\n"], 9.5, NO, black, NSTextAlignmentLeft), left, t + 1, half);
        sheet->top = t + 18;
    }

    // Columns that hold numbers are as wide as their widest entry; the others share what is left.
    NSArray<NSDictionary *> *columns = d[@"columns"];
    NSArray<NSArray<NSString *> *> *rows = d[@"rows"];
    double column_widths[12] = {0}, taken = 0, shares = 0, pad = 6;
    double *widths = column_widths;
    NSUInteger n = MIN(columns.count, (NSUInteger)12);
    for (NSUInteger i = 0; i < n; i++) {
        double share = [columns[i][@"wide"] doubleValue];
        if (share) { shares += share; continue; }
        double most = [styled(columns[i][@"title"], 8, YES, soft, NSTextAlignmentLeft) size].width;
        for (NSArray<NSString *> *row in rows) most = MAX(most, [styled(row[i], 9.5, NO, black, NSTextAlignmentLeft) size].width);
        widths[i] = MIN(ceil(most) + 2 * pad + 4, wide * 0.3);
        taken += widths[i];
    }
    for (NSUInteger i = 0; i < n; i++) if ([columns[i][@"wide"] doubleValue]) widths[i] = (wide - taken) * [columns[i][@"wide"] doubleValue] / shares;

    void (^header)(void) = ^{
        rule(sheet, left, sheet->top, wide, 19, grey(0.93));
        double x = left;
        for (NSUInteger i = 0; i < n; i++) {
            NSTextAlignment align = [columns[i][@"wide"] doubleValue] ? NSTextAlignmentLeft : NSTextAlignmentRight;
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
            NSTextAlignment align = [columns[i][@"wide"] doubleValue] ? NSTextAlignmentLeft : NSTextAlignmentRight;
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
        {@"details", details}, {@"compress", compress}, {@"security", security}, {@"flatten", flatten},
        {@"pictures_inside", pictures_inside}, {@"files_inside", files_inside}, {@"redact", redact},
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
