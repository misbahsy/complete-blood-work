// The only file that uses the internet. Requests to AI services, their keys, and the words in a document.
#include "kit_mac.h"
#import <AppKit/AppKit.h>
#import <PDFKit/PDFKit.h>
#import <Security/Security.h>
#import <Vision/Vision.h>

static NSString *text_in(NSDictionary *args, NSString *key) {
    id value = args[key];
    return [value isKindOfClass:NSString.class] ? value : @"";
}

#pragma mark - Keys

// "https://host:port". A key is kept for one of these, so it can never be sent anywhere else.
static NSString *origin_of(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString, *host = url.host.lowercaseString;
    if (!host.length || url.user || url.password) return nil;
    BOOL here = [@[@"localhost", @"127.0.0.1", @"::1", @"[::1]"] containsObject:host];
    if (![scheme isEqualToString:@"https"] && !(here && [scheme isEqualToString:@"http"])) return nil;
    NSNumber *port = url.port ?: ([scheme isEqualToString:@"https"] ? @443 : @80);
    return [NSString stringWithFormat:@"%@://%@:%@", scheme, host, port];
}

static NSMutableDictionary *item(NSString *origin) {
    return [@{(id)kSecClass: (id)kSecClassGenericPassword, (id)kSecAttrService: @"Complete Blood Work AI", (id)kSecAttrAccount: origin} mutableCopy];
}

static NSString *key_for(NSString *origin) {
    NSMutableDictionary *query = item(origin);
    query[(id)kSecReturnData] = @YES;
    CFTypeRef found = NULL;
    if (SecItemCopyMatching((CFDictionaryRef)query, &found) != errSecSuccess) return nil;
    return [[NSString alloc] initWithData:CFBridgingRelease(found) encoding:NSUTF8StringEncoding];
}

static NSDictionary *save_key(NSString *origin, NSString *key, NSString **why) {
    NSMutableDictionary *query = item(origin);
    SecItemDelete((CFDictionaryRef)query);
    if (!key.length) return @{};
    query[(id)kSecValueData] = [key dataUsingEncoding:NSUTF8StringEncoding];
    query[(id)kSecAttrLabel] = @"Complete Blood Work AI key";
    if (SecItemAdd((CFDictionaryRef)query, NULL) == errSecSuccess) return @{};
    *why = @"The Mac's Keychain did not save the key. Please try again.";
    return nil;
}

#pragma mark - Requests

@interface CbwFetch : NSObject <NSURLSessionDataDelegate>
@end

@implementation CbwFetch {
@public
    NSMutableData *data;
    NSHTTPURLResponse *response;
    NSError *error;
    BOOL too_long;
    NSUInteger most;
    dispatch_semaphore_t done;
}
// A key must not follow a redirect to somewhere else.
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))go {
    (void)s; (void)t; (void)r; (void)q;
    go(nil);
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveData:(NSData *)more {
    (void)s;
    if (data.length + more.length > most) { too_long = YES; [t cancel]; return; }
    [data appendData:more];
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)e {
    (void)s;
    response = (NSHTTPURLResponse *)t.response;
    error = e;
    dispatch_semaphore_signal(done);
}
@end

static CbwFetch *fetch(NSURLRequest *request, NSUInteger most, NSString **why) {
    NSURLSessionConfiguration *plain = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    plain.HTTPCookieStorage = nil;
    plain.URLCredentialStorage = nil;
    plain.URLCache = nil;
    plain.timeoutIntervalForResource = 600;
    CbwFetch *it = [CbwFetch new];
    it->data = [NSMutableData data];
    it->most = most;
    it->done = dispatch_semaphore_create(0);
    NSURLSession *session = [NSURLSession sessionWithConfiguration:plain delegate:it delegateQueue:nil];
    [[session dataTaskWithRequest:request] resume];
    dispatch_semaphore_wait(it->done, DISPATCH_TIME_FOREVER);
    [session finishTasksAndInvalidate];
    if (!it->error && it->response) return it;
    BOOL here = [request.URL.scheme isEqualToString:@"http"];
    NSInteger code = it->error.code;
    *why = it->too_long ? @"The answer was too long to read."
        : code == NSURLErrorTimedOut ? @"The AI took too long to answer. Please try again, or use a smaller model."
        : here ? @"Nothing answered on this Mac. Is Ollama, or your LiteLLM gateway, running?"
        : code == NSURLErrorNotConnectedToInternet ? @"This Mac is not connected to the internet."
        : code == NSURLErrorCannotFindHost ? @"That address could not be found."
        : @"The AI service could not be reached. Check your connection and try again.";
    return nil;
}

static NSDictionary *send_it(NSDictionary *args, NSString **why) {
    NSURL *url = [NSURL URLWithString:text_in(args, @"url")];
    NSString *origin = origin_of(url);
    if (!origin) { *why = @"The address has to start with https://, or be on this Mac, such as http://localhost:4000."; return nil; }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:[args[@"seconds"] doubleValue] ?: 180];
    NSString *body = text_in(args, @"body"), *auth = text_in(args, @"auth"), *key = auth.length ? key_for(origin) : nil;
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    if (key.length) [request setValue:[auth isEqualToString:@"Authorization"] ? [@"Bearer " stringByAppendingString:key] : key forHTTPHeaderField:auth];
    if ([auth isEqualToString:@"x-api-key"]) [request setValue:@"2023-06-01" forHTTPHeaderField:@"anthropic-version"];
    if (body.length) {
        request.HTTPMethod = @"POST";
        request.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    }
    CbwFetch *got = fetch(request, 20 << 20, why);
    if (!got) return nil;
    NSString *words = [[NSString alloc] initWithData:got->data encoding:NSUTF8StringEncoding];
    return @{@"status": @(got->response.statusCode), @"body": words ?: @"", @"cost": [got->response valueForHTTPHeaderField:@"x-litellm-response-cost"] ?: @""};
}

// LiteLLM's public price list, made small: a line for each model that answers in words, with its
// price in dollars for a million tokens in and out, the most it can read, and whose it is.
static NSString *compact(NSData *list) {
    NSDictionary *all = [NSJSONSerialization JSONObjectWithData:list options:0 error:nil];
    if (![all isKindOfClass:NSDictionary.class]) return nil;
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *name in [all.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *m = all[name];
        if (![m isKindOfClass:NSDictionary.class] || ![@[@"chat", @"responses"] containsObject:m[@"mode"] ?: @""]) continue;
        NSNumber *in = m[@"input_cost_per_token"], *out = m[@"output_cost_per_token"], *most = m[@"max_input_tokens"];
        if (![in isKindOfClass:NSNumber.class] || ![out isKindOfClass:NSNumber.class] || [name containsString:@"\t"]) continue;
        [lines addObject:[NSString stringWithFormat:@"%@\t%.6g\t%.6g\t%lld\t%@", name, in.doubleValue * 1e6, out.doubleValue * 1e6,
            [most isKindOfClass:NSNumber.class] ? most.longLongValue : 0, text_in(m, @"litellm_provider")]];
    }
    return lines.count ? [lines componentsJoinedByString:@"\n"] : nil;
}

static NSDictionary *prices(NSString **why) {
    NSURL *url = [NSURL URLWithString:@"https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"];
    CbwFetch *got = fetch([NSURLRequest requestWithURL:url], 60 << 20, why);
    if (!got) return nil;
    NSString *list = got->response.statusCode == 200 ? compact(got->data) : nil;
    if (!list) { *why = @"The price list could not be read."; return nil; }
    return @{@"text": list};
}

#pragma mark - Words in a document

static NSString *words_in_picture(CGImageRef image) {
    if (!image) return @"";
    // On white, because black words on a see-through background are invisible to it.
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    CGColorSpaceRef colors = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef page = w && h && w * h < 400000000 ? CGBitmapContextCreate(NULL, w, h, 8, 0, colors, (CGBitmapInfo)kCGImageAlphaNoneSkipLast) : NULL;
    CGColorSpaceRelease(colors);
    if (!page) return @"";
    CGContextSetGrayFillColor(page, 1, 1);
    CGContextFillRect(page, CGRectMake(0, 0, w, h));
    CGContextDrawImage(page, CGRectMake(0, 0, w, h), image);
    CGImageRef flat = CGBitmapContextCreateImage(page);
    CGContextRelease(page);
    VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
    request.automaticallyDetectsLanguage = YES;
    BOOL seen_it = flat && [[[VNImageRequestHandler alloc] initWithCGImage:flat options:@{}] performRequests:@[request] error:nil];
    CGImageRelease(flat);
    if (!seen_it) return @"";
    NSMutableArray *lines = [NSMutableArray array];
    for (VNRecognizedTextObservation *seen in request.results) {
        NSString *line = [seen topCandidates:1].firstObject.string;
        if (line) [lines addObject:line];
    }
    return [lines componentsJoinedByString:@"\n"];
}

static NSString *words_in_pdf(NSURL *file, NSString **why) {
    PDFDocument *doc = [[PDFDocument alloc] initWithURL:file];
    if (!doc) { *why = @"That PDF could not be opened."; return nil; }
    if (doc.isLocked) { *why = @"That PDF has a password. Unlock it first with Unlock PDF."; return nil; }
    NSMutableArray *pages = [NSMutableArray array];
    for (NSUInteger i = 0; i < doc.pageCount; i++) {
        PDFPage *page = [doc pageAtIndex:i];
        NSString *words = [page.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!words.length && i < 40) { // A scan: a picture of words
            NSSize size = [page boundsForBox:kPDFDisplayBoxMediaBox].size;
            double grow = 2200 / MAX(1, MAX(size.width, size.height));
            NSImage *shot = [page thumbnailOfSize:NSMakeSize(size.width * grow, size.height * grow) forBox:kPDFDisplayBoxMediaBox];
            words = words_in_picture([shot CGImageForProposedRect:NULL context:nil hints:nil]);
        }
        [pages addObject:[NSString stringWithFormat:@"[Page %lu]\n%@", (unsigned long)i + 1, words ?: @""]];
        cbw_kit_progress(0.3 * (double)(i + 1) / (double)doc.pageCount);
    }
    return [pages componentsJoinedByString:@"\n\n"];
}

static NSDictionary *read_file(NSString *path, NSString **why) {
    NSURL *file = [NSURL fileURLWithPath:path];
    NSString *kind = path.pathExtension.lowercaseString, *words = nil;
    NSNumber *size = nil;
    [file getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    if (!size) { *why = @"That file could not be found."; return nil; }
    if (size.longLongValue > 200 << 20) { *why = @"That file is too large. Please use one under 200 MB."; return nil; }
    if ([kind isEqualToString:@"pdf"]) {
        words = words_in_pdf(file, why);
        if (!words) return nil;
    } else if ([@[@"png", @"jpg", @"jpeg", @"heic", @"heif", @"tiff", @"tif", @"webp"] containsObject:kind]) {
        words = words_in_picture([[[NSImage alloc] initWithContentsOfURL:file] CGImageForProposedRect:NULL context:nil hints:nil]);
    } else if ([@[@"docx", @"doc", @"rtf", @"odt"] containsObject:kind]) {
        NSString *type = [@{@"docx": NSOfficeOpenXMLTextDocumentType, @"doc": NSDocFormatTextDocumentType, @"rtf": NSRTFTextDocumentType, @"odt": NSOpenDocumentTextDocumentType} objectForKey:kind];
        words = [[NSAttributedString alloc] initWithURL:file options:@{NSDocumentTypeDocumentOption: type} documentAttributes:nil error:nil].string;
    } else {
        words = [NSString stringWithContentsOfURL:file usedEncoding:NULL error:nil] ?: [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:nil];
    }
    NSString *bare = [words stringByReplacingOccurrencesOfString:@"\\[Page \\d+\\]" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, words.length)];
    if (![bare stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length) { *why = @"No words were found in that file."; return nil; }
    return @{@"text": words};
}

NSDictionary *cbw_kit_ai(NSString *job, NSDictionary *args, NSString **why) {
    if ([job isEqualToString:@"send"]) return send_it(args, why);
    if ([job isEqualToString:@"read"]) return read_file(text_in(args, @"file"), why);
    if ([job isEqualToString:@"prices"]) return prices(why);
    NSString *origin = origin_of([NSURL URLWithString:text_in(args, @"url")]);
    if (!origin) { *why = @"The address has to start with https://, or be on this Mac, such as http://localhost:4000."; return nil; }
    if ([job isEqualToString:@"save-key"]) return save_key(origin, text_in(args, @"key"), why);
    *why = @"This tool is missing.";
    return nil;
}

#pragma mark - AI for a program that is cut off from the internet

// `serve` cuts itself off before it runs any tool. This other copy, started just before, is not cut
// off, and passes each request on to a "run-ai" of its own, which takes nothing but AI tools.
static NSFileHandle *g_ask;
static FILE *g_answers;

void cbw_ai_broker_start(void) {
    NSTask *task = [NSTask new];
    NSPipe *in = [NSPipe pipe], *out = [NSPipe pipe];
    task.executableURL = NSBundle.mainBundle.executableURL;
    task.arguments = @[@"ai-broker"];
    task.standardInput = in;
    task.standardOutput = out;
    if (![task launchAndReturnError:nil]) return;
    g_ask = in.fileHandleForWriting;
    fcntl(g_ask.fileDescriptor, F_SETNOSIGPIPE, 1);
    g_answers = fdopen(dup(out.fileHandleForReading.fileDescriptor), "r");
}

static NSData *line_from(FILE *file) {
    char *line = NULL;
    size_t cap = 0;
    ssize_t n = getline(&line, &cap, file);
    NSData *data = n > 0 ? [NSData dataWithBytes:line length:(NSUInteger)n] : nil;
    free(line);
    return data;
}

NSData *cbw_ai_broker_ask(NSData *request) {
    if (!g_ask || !g_answers) return nil;
    NSMutableData *line = [request mutableCopy];
    [line appendBytes:"\n" length:1];
    if (![g_ask writeData:line error:nil]) return nil;
    return line_from(g_answers);
}

void cbw_ai_broker_run(void) {
    for (NSData *request; (request = line_from(stdin));) @autoreleasepool {
        NSTask *task = [NSTask new];
        NSPipe *in = [NSPipe pipe], *out = [NSPipe pipe];
        task.executableURL = NSBundle.mainBundle.executableURL;
        task.arguments = @[@"run-ai"];
        task.standardInput = in;
        task.standardOutput = out;
        task.standardError = NSFileHandle.fileHandleWithNullDevice;
        NSData *said = nil;
        if ([task launchAndReturnError:nil]) {
            fcntl(in.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1);
            [in.fileHandleForWriting writeData:request error:nil];
            [in.fileHandleForWriting closeAndReturnError:nil];
            said = [out.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
            [task waitUntilExit];
        }
        if (!said.length) said = [@"{\"error\":\"This tool stopped unexpectedly. Your files were not changed.\"}\n" dataUsingEncoding:NSUTF8StringEncoding];
        fwrite(said.bytes, 1, said.length, stdout);
        fflush(stdout);
    }
}
