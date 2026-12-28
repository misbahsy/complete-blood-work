// clang -fobjc-arc -Wall -Wextra -fsanitize=address,undefined -Inative native/kit_pdf_mac_tests.m native/kit_mac.m \
//   -framework AppKit -framework PDFKit -framework Quartz -framework ImageIO -framework UniformTypeIdentifiers -lz \
//   -o build/kit_pdf_tests && build/kit_pdf_tests SCRATCH_FOLDER
#include "kit_pdf_mac.m"
#include <arpa/inet.h>
#include <sys/socket.h>
#include <zlib.h>

// kit_mac.m needs these; only the PDF jobs are under test.
void cbw_shell_send_event(uint32_t kind) { (void)kind; }
#define OTHER(name) NSDictionary *name(NSString *job, NSDictionary *args, NSString **why) { (void)job; (void)args; (void)why; return nil; }
OTHER(cbw_kit_images) OTHER(cbw_kit_video) OTHER(cbw_kit_audio) OTHER(cbw_kit_files) OTHER(cbw_kit_misc) OTHER(cbw_kit_screen)

static int failures;
#define CHECK(ok) do { if (!(ok)) { failures++; printf("FAIL %s:%d %s\n", __func__, __LINE__, #ok); } } while (0)

static NSString *dir;

// A PDF written object by object. `objects[i]` is object i+1; a stream is @[dictionary, data].
static NSString *write_pdf(NSString *name, NSArray *objects, int info) {
    NSMutableData *out = [NSMutableData dataWithData:[@"%PDF-1.6\n" dataUsingEncoding:NSASCIIStringEncoding]];
    void (^add)(NSString *) = ^(NSString *s) { [out appendData:[s dataUsingEncoding:NSUTF8StringEncoding]]; };
    NSMutableArray *offsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < objects.count; i++) {
        [offsets addObject:@(out.length)];
        add([NSString stringWithFormat:@"%lu 0 obj\n", i + 1]);
        id o = objects[i];
        if ([o isKindOfClass:NSArray.class]) {
            NSData *data = [o[1] isKindOfClass:NSData.class] ? o[1] : [o[1] dataUsingEncoding:NSUTF8StringEncoding];
            add([NSString stringWithFormat:@"<< %@ /Length %lu >>\nstream\n", o[0], data.length]);
            [out appendData:data];
            add(@"\nendstream");
        } else add(o);
        add(@"\nendobj\n");
    }
    NSUInteger table = out.length;
    add([NSString stringWithFormat:@"xref\n0 %lu\n0000000000 65535 f \n", objects.count + 1]);
    for (NSNumber *at in offsets) add([NSString stringWithFormat:@"%010lu 00000 n \n", at.unsignedLongValue]);
    add([NSString stringWithFormat:@"trailer\n<< /Size %lu /Root 1 0 R%@ >>\nstartxref\n%lu\n%%%%EOF\n", objects.count + 1, info ? [NSString stringWithFormat:@" /Info %d 0 R", info] : @"", table]);
    NSString *path = [dir stringByAppendingPathComponent:name];
    [out writeToFile:path atomically:NO];
    return path;
}

static NSString *text_stream(NSArray<NSString *> *lines) {
    NSMutableString *s = [NSMutableString string];
    int y = 700;
    for (NSString *line in lines) {
        [s appendFormat:@"BT /F1 14 Tf 72 %d Td (%@) Tj ET\n", y, line];
        y -= 20;
    }
    return s;
}

#define FONT @"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"

// One page of lines. Object 4 is the font, 5 the text.
static NSString *lines_pdf(NSString *name, NSArray *lines) {
    return write_pdf(name, @[@"<< /Type /Catalog /Pages 2 0 R >>", @"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
        @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
        FONT, @[@"", text_stream(lines)]], 0);
}

// The file's bytes with every packed stream unpacked after them.
static NSData *unpacked(NSString *path) {
    NSData *raw = [NSData dataWithContentsOfFile:path];
    NSMutableData *all = [raw mutableCopy];
    const uint8_t *p = raw.bytes;
    NSData *mark = [@"stream" dataUsingEncoding:NSASCIIStringEncoding];
    for (NSUInteger at = 0; at < raw.length;) {
        NSRange hit = [raw rangeOfData:mark options:0 range:NSMakeRange(at, raw.length - at)];
        if (hit.location == NSNotFound) break;
        NSUInteger start = NSMaxRange(hit);
        at = start;
        while (start < raw.length && (p[start] == '\r' || p[start] == '\n')) start++;
        z_stream z = {0};
        inflateInit(&z);
        z.next_in = (Bytef *)p + start;
        z.avail_in = (uInt)(raw.length - start);
        uint8_t buffer[65536];
        int state = Z_OK;
        while (state == Z_OK) {
            z.next_out = buffer;
            z.avail_out = sizeof buffer;
            state = inflate(&z, Z_NO_FLUSH);
            if (state == Z_OK || state == Z_STREAM_END) [all appendBytes:buffer length:sizeof buffer - z.avail_out];
        }
        inflateEnd(&z);
    }
    return all;
}

static BOOL bytes_hold(NSData *data, NSString *word) {
    for (NSNumber *encoding in @[@(NSUTF8StringEncoding), @(NSUTF16BigEndianStringEncoding), @(NSUTF16LittleEndianStringEncoding), @(NSWindowsCP1252StringEncoding)]) {
        NSData *d = [word dataUsingEncoding:encoding.unsignedIntegerValue];
        if (d.length && [data rangeOfData:d options:0 range:NSMakeRange(0, data.length)].location != NSNotFound) return YES;
    }
    return NO;
}

static NSDictionary *run(NSString *job, NSDictionary *args, NSString **why) {
    NSString *said = nil;
    NSDictionary *out = cbw_kit_pdf(job, args, &said);
    if (why) *why = said;
    return out;
}

static NSDictionary *redacted(NSString *path, NSArray *words, NSString **why) {
    return run(@"redact", @{@"file": path, @"name": [path.lastPathComponent.stringByDeletingPathExtension stringByAppendingString:@" redacted"], @"words": words}, why);
}

// Redacts, then looks for every one of `gone` in the unpacked bytes and in PDFKit's text.
static void removes(NSString *path, NSArray *words, NSArray<NSString *> *gone) {
    NSString *why = nil;
    NSDictionary *out = redacted(path, words, &why);
    if (!out) {
        failures++;
        printf("FAIL %s: %s\n", path.lastPathComponent.UTF8String, why.UTF8String);
        return;
    }
    NSString *file = out[@"files"][0];
    NSData *bytes = unpacked(file);
    PDFDocument *doc = [[PDFDocument alloc] initWithURL:[NSURL fileURLWithPath:file]];
    for (NSString *word in gone) {
        if (bytes_hold(bytes, word) || [doc.string containsString:word]) {
            failures++;
            printf("FAIL %s still holds %s\n", file.lastPathComponent.UTF8String, word.UTF8String);
        }
    }
}

static BOOL finds(NSString *word, NSString *text) { return mentions(text, @[pattern_for(word)]); }

static void test_matcher(void) {
    CHECK(finds(@"Smith-Jones", @"Agent Smith-\nJones here"));
    CHECK(finds(@"Smith-Jones", @"SmithJones"));
    CHECK(finds(@"Smith-Jones", @"Smith\u2013Jones"));
    CHECK(finds(@"Zebra", @"the Ze-\nbra ran"));
    CHECK(finds(@"Zebra", @"Ze\u00adbr\u200ba"));
    CHECK(finds(@"Zebra", @"ＺＥＢＲＡ"));
    CHECK(finds(@"Jose", @"José") && finds(@"José", @"JOSE") && finds(@"José", @"Jose\u0301"));
    CHECK(finds(@"New York", @"new   \n york"));
    CHECK(finds(@"4111111111111111", @"card 4111 1111 1111 1111 ok") && finds(@"4111111111111111", @"4111-1111.1111-1111"));
    CHECK(finds(@"Ann", @"An-\nn") && !finds(@"Ann", @"can now") && !finds(@"Ann", @"a n n"));
    CHECK(finds(@"a.b", @"a.b") && !finds(@"a.b", @"axb"));
}

static void test_redaction_in_text(void) {
    NSString *path = lines_pdf(@"cut.pdf", @[@"Agent Smith-", @"Jones arrived.", @"Card 4111 1111 1111 1111 paid.", @"Jos\\351 signed.", @"We can now go."]);
    removes(path, @[@"Smith-Jones"], @[@"Smith-", @"Jones"]);
    removes(path, @[@"4111111111111111"], @[@"4111 1111", @"1111"]);
    removes(path, @[@"Jose"], @[@"José", @"Jos\u00e9"]);
    NSString *why = nil;
    CHECK(!redacted(path, @[@"Ann"], &why) && [why hasPrefix:@"None of those"]);
}

// The secret in every corner a file has.
static NSString *hidden_pdf(void) {
    NSString *xmp = @"<?xpacket begin=''?><x:xmpmeta xmlns:x='adobe:ns:meta/'><title>Quokka plan</title></x:xmpmeta><?xpacket end='w'?>";
    return write_pdf(@"hidden.pdf", @[
        @"<< /Type /Catalog /Pages 2 0 R /Outlines 6 0 R /Metadata 9 0 R /AcroForm << /Fields [8 0 R 14 0 R] /DA (/F1 12 Tf 0 g) /DR << /Font << /F1 4 0 R >> >> >> /Names << /EmbeddedFiles << /Names [(a.txt) 10 0 R] >> >> /PageLabels << /Nums [0 << /P (Quokka-) >>] >> >>",
        @"<< /Type /Pages /Count 2 /Kids [3 0 R 12 0 R] >>",
        @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R /Annots [8 0 R 13 0 R 15 0 R 16 0 R] >>",
        FONT,
        @[@"", text_stream(@[@"Nothing to see on this page."])],
        @"<< /Type /Outlines /First 7 0 R /Last 7 0 R /Count 1 >>",
        @"<< /Title (The Quokka chapter) /Parent 6 0 R /Dest [3 0 R /Fit] >>",
        @"<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /DV (Quokka) /V (visible answer) /Rect [72 500 300 520] /P 3 0 R /DA (/F1 12 Tf 0 g) >>",
        @[@"/Type /Metadata /Subtype /XML", xmp],
        @"<< /Type /Filespec /F (a.txt) /EF << /F 11 0 R >> >>",
        @[@"/Type /EmbeddedFile", @"secret Quokka list"],
        @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 17 0 R >>",
        @"<< /Type /Annot /Subtype /Text /Rect [400 700 420 720] /Contents (plain note) /Custom << /Deep [(Quokka deep)] >> >>",
        @"<< /Type /Annot /Subtype /Widget /FT /Tx /T (other) /V (Quokka in a box) /Rect [72 400 300 420] /P 3 0 R /DA (/F1 12 Tf 0 g) >>",
        @"<< /Type /Annot /Subtype /Link /Rect [72 600 200 620] /A << /S /URI /URI (https://example.com/quokka) >> >>",
        @"<< /Type /Annot /Subtype /Link /Rect [72 560 200 580] /Contents (Quokka link words) /A << /S /URI /URI (https://example.com/fine) >> >>",
        @[@"", text_stream(@[@"The Quokka is on page two."])],
    ], 0);
}

static void test_redaction_in_corners(void) {
    NSString *path = hidden_pdf();
    CHECK(bytes_hold(unpacked(path), @"Quokka"));
    removes(path, @[@"quokka"], @[@"Quokka", @"quokka"]);
    PDFDocument *out = [[PDFDocument alloc] initWithURL:[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"hidden redacted.pdf"]]];
    CHECK(out.pageCount == 2);
    NSUInteger links = 0;
    for (PDFAnnotation *a in [out pageAtIndex:0].annotations) {
        CHECK([a.type isEqual:@"Link"]);
        links++;
    }
    CHECK(links == 1); // The fine link stays, the one naming the word goes.
    // The answer that does not hold the word is still to be read, as page text.
    CHECK([[out pageAtIndex:0].string containsString:@"visible answer"]);
}

static void test_images_with_odd_colors(void) {
    NSData *srgb = [NSData dataWithContentsOfFile:@"/System/Library/ColorSync/Profiles/sRGB Profile.icc"];
    NSData *zeros = [NSMutableData dataWithLength:4096];
    NSArray *images = @[
        @"/Width 8 /Height 8 /BitsPerComponent 8 /ColorSpace [/ICCBased 7 0 R]",          // sRGB profile, /N says 1
        @"/Width 8 /Height 8 /BitsPerComponent 8 /ColorSpace [/ICCBased 8 0 R]",          // /N 8
        @"/Width 8 /Height 8 /BitsPerComponent 3 /ColorSpace /DeviceRGB",
        @"/Width 30000 /Height 30000 /BitsPerComponent 16 /ColorSpace /DeviceCMYK",
        @"/Width 8 /Height 8 /BitsPerComponent 8 /ColorSpace [/DeviceN [/a /b /c /d /e /f] /DeviceGray 9 0 R]",
    ];
    for (NSUInteger i = 0; i < images.count; i++) {
        NSString *path = write_pdf([NSString stringWithFormat:@"odd%lu.pdf", i], @[
            @"<< /Type /Catalog /Pages 2 0 R >>", @"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Resources << /XObject << /I 5 0 R >> >> /Contents 4 0 R >>",
            @[@"", @"q 50 0 0 50 0 0 cm /I Do Q"],
            @[[@"/Type /XObject /Subtype /Image " stringByAppendingString:images[i]], zeros],
            @"null", @[@"/N 1", srgb], @[@"/N 8", zeros], @[@"/FunctionType 4 /Domain [0 1 0 1 0 1 0 1 0 1 0 1] /Range [0 1]", @"{ pop pop pop pop pop }"],
        ], 0);
        NSString *why = nil;
        CHECK(!run(@"pictures_inside", @{@"file": path}, &why) && why.length);
    }
}

// Counts anything that reaches a port on this Mac.
static _Atomic int knocks;

static int listen_locally(void) {
    int server = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    bind(server, (struct sockaddr *)&a, sizeof a);
    listen(server, 64);
    socklen_t n = sizeof a;
    getsockname(server, (struct sockaddr *)&a, &n);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (int client; (client = accept(server, NULL, NULL)) >= 0;) {
            knocks++;
            const char *no = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            send(client, no, strlen(no), 0);
            close(client);
        }
    });
    return ntohs(a.sin_port);
}

// The control: asked the same way, but lets everything through.
@interface Lets : NSObject
@end
@implementation Lets
- (NSURLRequest *)webView:(id)view resource:(id)identifier willSendRequest:(NSURLRequest *)request redirectResponse:(NSURLResponse *)response fromDataSource:(id)source {
    (void)view; (void)identifier; (void)response; (void)source;
    return request;
}
@end

static void settle(void) { [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.5]]; }

static void test_html_stays_offline(void) {
    int port = listen_locally();
    NSString *u = [NSString stringWithFormat:@"http://127.0.0.1:%d", port];
    NSString *page = [@"<html><head><meta http-equiv=\"refresh\" content=\"0;url=U/refresh\">"
        "<link rel=\"stylesheet\" href=\"U/link.css\"><link rel=\"preconnect\" href=\"U\"><link rel=\"prefetch\" href=\"U/prefetch\">"
        "<style>@import \"U/import.css\"; @import url(U/import2.css); body { background: u\\72l(U/escaped.png) } p { list-style-image: \\75rl('U/escaped2.png') }</style></head>"
        "<body background=\"U/body.png\"><p>Offline words</p><ul><li>item</li></ul><img src=\"U/img.png\"><img src=\"U/unclosed.png\" "
        "<iframe src=\"U/frame.html\"></iframe><iframe src=\"file:///etc/hosts\"></iframe><img src=\"file:///etc/hosts\">"
        "<object data=\"file:///etc/hosts\"></object><svg><image href=\"U/svg.png\"/></svg><table background=\"U/table.png\"><tr><td>x</td></tr></table>"
        "<input type=\"image\" src=\"U/input.png\"><video poster=\"U/poster.png\"></video><script>new Image().src='U/script.png'</script><img src=\"//127.0.0.1:P/relative.png\">"
        stringByReplacingOccurrencesOfString:@"U" withString:u];
    page = [page stringByReplacingOccurrencesOfString:@":P/" withString:[NSString stringWithFormat:@":%d/", port]];

    // Allowed, the page does knock: otherwise the next check would prove nothing.
    Lets *lets = [Lets new];
    (void)[[NSAttributedString alloc] initWithData:[page dataUsingEncoding:NSUTF8StringEncoding]
        options:@{NSDocumentTypeDocumentOption: NSHTMLTextDocumentType, NSWebResourceLoadDelegateDocumentOption: lets, NSBaseURLDocumentOption: [NSURL URLWithString:@"about:blank"]}
        documentAttributes:nil error:nil];
    settle();
    CHECK(knocks > 0);
    printf("  unblocked load made %d connections\n", knocks);

    // The block alone, with the tags left in.
    knocks = 0;
    NSAttributedString *text = html_text(page);
    settle();
    CHECK(knocks == 0);
    CHECK([text.string containsString:@"Offline words"]);
    CHECK(![text.string containsString:@"localhost"]);

    NSString *path = [dir stringByAppendingPathComponent:@"page.html"];
    [page writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
    NSDictionary *out = run(@"convert", @{@"kind": @"html", @"file": path, @"name": @"page", @"w": @595, @"h": @842, @"margin": @50, @"size": @11}, NULL);
    settle();
    CHECK(out && knocks == 0);
    CHECK(![[[PDFDocument alloc] initWithURL:[NSURL fileURLWithPath:out[@"files"][0]]].string containsString:@"localhost"]);
}

static NSString *mark_of(NSString *path) {
    char mark[1024];
    ssize_t n = getxattr(path.fileSystemRepresentation, "com.apple.quarantine", mark, sizeof mark, 0, 0);
    return n > 0 ? [[NSString alloc] initWithBytes:mark length:n encoding:NSUTF8StringEncoding] : nil;
}

static void test_attachments_are_marked_and_tamed(void) {
    NSString *path = write_pdf(@"attached.pdf", @[
        @"<< /Type /Catalog /Pages 2 0 R /Names << /EmbeddedFiles << /Names [(a) 4 0 R (b) 6 0 R (c) 7 0 R (d) 8 0 R] >> >> >>",
        @"<< /Type /Pages /Count 1 /Kids [3 0 R] >>", @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
        @"<< /Type /Filespec /F (../../escape.sh) /EF << /F 5 0 R >> >>", @[@"/Type /EmbeddedFile", @"#!/bin/sh\n"],
        @"<< /Type /Filespec /F (.hidden) /EF << /F 9 0 R >> >>",
        @"<< /Type /Filespec /F (..\\\\..\\\\win.txt) /EF << /F 10 0 R >> >>",
        @"<< /Type /Filespec /F (/) /EF << /F 11 0 R >> >>",
        @[@"/Type /EmbeddedFile", @"2"], @[@"/Type /EmbeddedFile", @"3"], @[@"/Type /EmbeddedFile", @"4"],
    ], 0);
    for (int marked = 0; marked < 2; marked++) {
        if (marked) setxattr(path.fileSystemRepresentation, "com.apple.quarantine", "0083;12345678;Safari;ABC", 24, 0, 0);
        NSDictionary *out = run(@"files_inside", @{@"file": path}, NULL);
        CHECK([out[@"files"] count] == 4);
        for (NSString *file in out[@"files"]) {
            CHECK([file.stringByDeletingLastPathComponent.lastPathComponent hasPrefix:@"attached attachments"]);
            CHECK(![file.lastPathComponent hasPrefix:@"."]);
            NSString *mark = mark_of(file);
            CHECK(marked ? [mark isEqual:@"0083;12345678;Safari;ABC"] : [mark hasPrefix:@"0081;"] && [mark containsString:@"Complete Blood Work"]);
        }
    }
}

static void test_huge_and_odd_sizes(void) {
    double k = 1;
    size_t w, h, bytes;
    CHECK(!pixel_size(NSMakeSize(INFINITY, 10), 20000, &k, &w, &h, &bytes));
    CHECK(!pixel_size(NSMakeSize(NAN, 10), 20000, &k, &w, &h, &bytes));
    CHECK(!pixel_size(NSMakeSize(0, 10), 20000, &k, &w, &h, &bytes));
    CHECK(!pixel_size(NSMakeSize(-5, 10), 20000, &k, &w, &h, &bytes));
    k = 1;
    CHECK(pixel_size(NSMakeSize(1e12, 1e12), 20000, &k, &w, &h, &bytes) && w <= 20000 && h <= 20000);

    NSString *path = write_pdf(@"wide.pdf", @[@"<< /Type /Catalog /Pages 2 0 R >>", @"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
        @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100000000 200] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
        FONT, @[@"", text_stream(@[@"Secret Wombat"])]], 0);
    NSString *why = nil;
    NSDictionary *pictures = run(@"to_pictures", @{@"file": path, @"pages": @[@0], @"dpi": @300, @"format": @"png"}, &why);
    CHECK(pictures || why.length);
    why = nil;
    NSDictionary *trimmed = run(@"crop", @{@"file": path, @"name": @"wide cropped", @"trim": @[@0, @0, @0, @0], @"auto": @YES, @"pages": @[@0]}, &why);
    CHECK(trimmed || why.length);
    why = nil;
    NSDictionary *out = redacted(path, @[@"Wombat"], &why);
    CHECK(out ? !bytes_hold(unpacked(out[@"files"][0]), @"Wombat") : why.length > 0);
}

static NSString *one_page_of(NSString *name, NSString *content) {
    return write_pdf(name, @[@"<< /Type /Catalog /Pages 2 0 R >>", @"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
        @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
        FONT, @[@"", content]], 0);
}

// Each message here is put together inside a loop with its own pool: it has to outlive it.
static void test_messages_outlive_their_pool(void) {
    NSString *ok = lines_pdf(@"fine.pdf", @[@"Words"]);
    NSString *why = nil;
    CHECK(!run(@"stamp", @{@"files": @[@{@"file": [dir stringByAppendingPathComponent:@"not there at all, with a long name.pdf"], @"name": @"x", @"stamps": @[]}]}, &why));
    CHECK([why isEqual:@"\"not there at all, with a long name.pdf\" could not be opened. It may have been moved."]);
    why = nil;
    CHECK(!run(@"crop", @{@"file": ok, @"name": @"x", @"trim": @[@900, @0, @0, @0], @"auto": @NO, @"pages": @[@0]}, &why));
    CHECK([why isEqual:@"That would cut away all of page 1. Use smaller numbers."]);
    // A page with no sensible size cannot be drawn at all.
    why = nil;
    CHECK(!run(@"to_pictures", @{@"file": ok, @"pages": @[@0], @"dpi": @(-1), @"format": @"png"}, &why));
    CHECK([why isEqual:@"Page 1 could not be drawn. It may be too large."]);
    // Letters of no width have no place to put a box.
    why = nil;
    CHECK(!redacted(one_page_of(@"thin.pdf", @"BT /F1 14 Tf 0 Tz 72 700 Td (Hidden Numbat) Tj ET"), @[@"Numbat"], &why));
    CHECK([why isEqual:@"\"Numbat\" is on page 1 but its place could not be found, so it cannot be covered safely."]);
    // Letters of no height are not text to a reader, yet are in the file: refused, not passed as clean.
    why = nil;
    CHECK(!redacted(one_page_of(@"flat.pdf", @"BT /F1 0 Tf 72 700 Td (Hidden Numbat) Tj ET"), @[@"Numbat"], &why));
    CHECK([why containsString:@"cannot be covered"]);
}

static NSString *two_pages(NSString *name, NSString *first, NSString *second) {
    return write_pdf(name, @[@"<< /Type /Catalog /Pages 2 0 R >>", @"<< /Type /Pages /Count 2 /Kids [3 0 R 6 0 R] >>",
        @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
        FONT, @[@"", first],
        @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 7 0 R >>",
        @[@"", second]], 0);
}

static void refuses(NSString *path, NSString *word, NSString *says) {
    NSString *why = nil;
    CHECK(!redacted(path, @[word], &why));
    if (![why containsString:says]) {
        failures++;
        printf("FAIL %s said: %s\n", path.lastPathComponent.UTF8String, why.UTF8String);
    }
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:[path.stringByDeletingPathExtension stringByAppendingString:@" redacted.pdf"]]);
}

static void test_each_page_is_checked(void) {
    NSString *seen = @"BT /F1 14 Tf 72 700 Td (Numbat) Tj ET";
    // Found and boxed on page 1, but also written without a readable place on page 2.
    refuses(two_pages(@"second.pdf", seen, @"BT /F1 0 Tf 72 700 Td (Numbat) Tj ET"), @"Numbat", @"written on page 2");
    // The same on one page, and off the paper, and in pieces of one run.
    refuses(one_page_of(@"both.pdf", [seen stringByAppendingString:@" BT /F1 0 Tf 72 600 Td (Numbat) Tj ET"]), @"Numbat", @"written on page 1");
    refuses(one_page_of(@"off.pdf", [seen stringByAppendingString:@" BT /F1 14 Tf 72 9000 Td (Numbat) Tj ET"]), @"Numbat", @"written on page 1");
    refuses(one_page_of(@"pieces.pdf", [seen stringByAppendingString:@" BT /F1 0 Tf 72 600 Td [(Num) -20 (bat)] TJ ET"]), @"Numbat", @"written on page 1");
    // Pages that only write it where it is read are redacted as before.
    removes(two_pages(@"clean.pdf", seen, seen), @[@"Numbat"], @[@"Numbat"]);
}

static void test_quotes(void) {
    CHECK(finds(@"O'Brien", @"Mr O\u2019Brien") && finds(@"O\u2019Brien", @"Mr O'Brien"));
    CHECK(finds(@"O'Brien", @"O\u00b4Brien") && finds(@"O'Brien", @"OBrien") && finds(@"O'B", @"O\u2019B") && finds(@"O'B", @"OB"));
    // \222 is the curly apostrophe in the page's encoding, \047 the straight one.
    removes(lines_pdf(@"curly.pdf", @[@"Mr O\\222Brien signed."]), @[@"O'Brien"], @[@"Brien"]);
    removes(lines_pdf(@"straight.pdf", @[@"Mr O\\047Brien signed."]), @[@"O\u2019Brien"], @[@"Brien"]);
}

static void test_words_with_nothing_in_them(void) {
    NSString *path = lines_pdf(@"dots.pdf", @[@"Some - words ... \"here\""]);
    for (NSString *word in @[@"--", @"..", @"''", @"\u2019\u201d", @"  ", @"-.- ."]) refuses(path, word, @"no letters or numbers");
}

static void test_approval_is_not_passed_on(void) {
    NSString *path = write_pdf(@"approved.pdf", @[@"<< /Type /Catalog /Pages 2 0 R /Names << /EmbeddedFiles << /Names [(a) 4 0 R] >> >> >>",
        @"<< /Type /Pages /Count 1 /Kids [3 0 R] >>", @"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
        @"<< /Type /Filespec /F (tool.command) /EF << /F 5 0 R >> >>", @[@"/Type /EmbeddedFile", @"echo\n"]], 0);
    NSArray *cases = @[@[@"00c1;12345678;Safari;ABC", @"0081;12345678;Safari;ABC"], @[@"0040;1;Mail;", @"0001;1;Mail;"], @[@"nonsense", @"0081;"], @[@"zz;1;a;b", @"0081;"]];
    for (NSArray<NSString *> *one in cases) {
        setxattr(path.fileSystemRepresentation, "com.apple.quarantine", one[0].UTF8String, strlen(one[0].UTF8String), 0, 0);
        NSDictionary *out = run(@"files_inside", @{@"file": path}, NULL);
        NSString *mark = mark_of([out[@"files"] firstObject]);
        CHECK([one[1] length] > 5 ? [mark isEqual:one[1]] : [mark hasPrefix:one[1]] && [mark containsString:@"Complete Blood Work"]);
    }
}

static void test_lists_keep_their_marks(void) {
    NSString *text = html_text(@"<ul><li>alpha</li></ul><ol><li>beta</li><li>gamma</li></ol><ol start=\"5\"><li>five</li></ol>").string;
    for (NSString *line in @[@"\t\u2022\talpha", @"\t1.\tbeta", @"\t2.\tgamma", @"\t5.\tfive"]) CHECK([text containsString:line]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        dir = @(argv[1]);
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        test_matcher();
        test_redaction_in_text();
        test_redaction_in_corners();
        test_images_with_odd_colors();
        test_html_stays_offline();
        test_attachments_are_marked_and_tamed();
        test_huge_and_odd_sizes();
        test_messages_outlive_their_pool();
        test_each_page_is_checked();
        test_quotes();
        test_words_with_nothing_in_them();
        test_approval_is_not_passed_on();
        test_lists_keep_their_marks();
        printf(failures ? "%d failed\n" : "all passed\n", failures);
        return failures ? 1 : 0;
    }
}
