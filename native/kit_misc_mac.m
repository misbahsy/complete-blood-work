#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <Vision/Vision.h>
#include "kit_mac.h"

#pragma mark - Saving new files

// The folder asked for, or Downloads. Never made if it is not there.
static NSString *folder_of(NSDictionary *args, NSString **why) {
    NSString *folder = args[@"folder"];
    if (!folder.length) folder = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory, NSUserDomainMask, YES).firstObject;
    BOOL is = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:folder isDirectory:&is] || !is) {
        *why = @"That folder could not be found. Choose another one.";
        return nil;
    }
    return folder;
}

static NSDictionary *save(NSData *data, NSDictionary *args, NSString *ending, NSString **why) {
    NSString *folder = folder_of(args, why);
    if (!folder) return nil;
    NSString *temp = cbw_kit_temp(folder, ending);
    if (!temp) { *why = @"Nothing can be saved in that folder. Choose another one."; return nil; }
    if (![data writeToFile:temp atomically:NO]) { *why = @"The file could not be written. Check that the disk is not full."; return nil; }
    NSString *made = cbw_kit_place(temp, folder, args[@"name"], ending);
    if (!made) { *why = @"The file could not be saved."; return nil; }
    return @{@"files": @[made]};
}

static NSDictionary *place(NSDictionary *args, NSString **why) {
    NSData *data = [[NSData alloc] initWithBase64EncodedString:args[@"data"] ?: @"" options:0];
    if (!data.length) { *why = @"There is nothing to save."; return nil; }
    return save(data, args, args[@"ending"], why);
}

#pragma mark - Barcodes

// `bits` is one character for each thinnest stripe, "1" black. The quiet zones are already in it.
static NSDictionary *barcode(NSDictionary *args, NSString **why) {
    NSString *bits = args[@"bits"], *words = args[@"text"];
    size_t module = 4, width = bits.length * module, bars = 220, foot = 56, height = bars + foot + 24;
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef c = CGBitmapContextCreate(NULL, width, height, 8, 0, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    if (!c) { *why = @"That is too long for one barcode."; return nil; }
    CGContextSetGrayFillColor(c, 1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, width, height));
    CGContextSetGrayFillColor(c, 0, 1);
    for (NSUInteger i = 0; i < bits.length; i++)
        if ([bits characterAtIndex:i] == '1') CGContextFillRect(c, CGRectMake(i * module, foot, module, bars));
    CTFontRef font = CTFontCreateWithName(CFSTR("Menlo"), 34, NULL);
    NSAttributedString *said = [[NSAttributedString alloc] initWithString:words attributes:@{(id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorFromContextAttributeName: @YES}];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)said);
    double wide = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    double scale = wide > width - 16 ? (width - 16) / wide : 1;
    CGContextSaveGState(c);
    CGContextTranslateCTM(c, (width - wide * scale) / 2, 16);
    CGContextScaleCTM(c, scale, scale);
    CGContextSetTextPosition(c, 0, 0);
    CTLineDraw(line, c);
    CGContextRestoreGState(c);
    CFRelease(line);
    CFRelease(font);
    CGImageRef image = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    NSMutableData *png = [NSMutableData data];
    CGImageDestinationRef to = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(to, image, NULL);
    BOOL done = CGImageDestinationFinalize(to);
    CFRelease(to);
    CGImageRelease(image);
    if (!done) { *why = @"The barcode could not be drawn."; return nil; }
    return save(png, args, @"png", why);
}

static NSDictionary *read_codes(NSDictionary *args, NSString **why) {
    NSURL *url = [NSURL fileURLWithPath:args[@"file"]];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    // Decoded at no more than 4000 points a side, turned the right way up.
    CGImageRef image = source ? CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @4000,
    }) : NULL;
    if (source) CFRelease(source);
    if (!image) { *why = @"That picture could not be opened."; return nil; }
    VNDetectBarcodesRequest *request = [VNDetectBarcodesRequest new];
    BOOL ran = [[[VNImageRequestHandler alloc] initWithCGImage:image options:@{}] performRequests:@[request] error:nil];
    CGImageRelease(image);
    if (!ran) { *why = @"The picture could not be searched for codes."; return nil; }
    NSMutableArray *codes = [NSMutableArray array];
    for (VNBarcodeObservation *seen in request.results) {
        if (!seen.payloadStringValue) continue;
        NSString *kind = [seen.symbology stringByReplacingOccurrencesOfString:@"VNBarcodeSymbology" withString:@""];
        NSDictionary *code = @{@"text": seen.payloadStringValue, @"kind": kind};
        if (![codes containsObject:code]) [codes addObject:code];
    }
    return @{@"codes": codes};
}

#pragma mark - Time zones

// Names people use that are not the last part of a zone's identifier.
static NSDictionary<NSString *, NSString *> *nicknames(void) {
    return @{
        @"utc": @"UTC", @"gmt": @"UTC", @"z": @"UTC",
        @"et": @"America/New_York", @"eastern": @"America/New_York", @"ct": @"America/Chicago", @"central": @"America/Chicago",
        @"mt": @"America/Denver", @"mountain": @"America/Denver", @"pt": @"America/Los_Angeles", @"pacific": @"America/Los_Angeles",
        @"san francisco": @"America/Los_Angeles", @"seattle": @"America/Los_Angeles", @"washington": @"America/New_York",
        @"boston": @"America/New_York", @"miami": @"America/New_York", @"atlanta": @"America/New_York",
        @"india": @"Asia/Kolkata", @"mumbai": @"Asia/Kolkata", @"delhi": @"Asia/Kolkata", @"new delhi": @"Asia/Kolkata", @"bangalore": @"Asia/Kolkata",
        @"china": @"Asia/Shanghai", @"beijing": @"Asia/Shanghai", @"japan": @"Asia/Tokyo", @"uk": @"Europe/London",
    };
}

// "Paris", "new york", "Asia/Tokyo" or "+05:30".
static NSTimeZone *zone_named(NSString *typed) {
    NSString *name = [typed stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
    if (!name.length || [name isEqualToString:@"here"] || [name isEqualToString:@"local"]) return NSTimeZone.localTimeZone;
    NSString *known = nicknames()[name];
    if (known) return [NSTimeZone timeZoneWithName:known];
    NSString *offset = [name hasPrefix:@"utc"] || [name hasPrefix:@"gmt"] ? [name substringFromIndex:3] : name;
    if ([offset hasPrefix:@"+"] || [offset hasPrefix:@"-"]) {
        NSArray<NSString *> *parts = [[offset substringFromIndex:1] componentsSeparatedByString:@":"];
        NSCharacterSet *other = NSCharacterSet.decimalDigitCharacterSet.invertedSet;
        for (NSString *part in parts) if (!part.length || part.length > 2 || [part rangeOfCharacterFromSet:other].length) return nil;
        NSInteger seconds = parts[0].integerValue * 3600 + (parts.count > 1 ? parts[1].integerValue * 60 : 0);
        if (parts.count > 2 || seconds > 18 * 3600) return nil;
        return [NSTimeZone timeZoneForSecondsFromGMT:[offset hasPrefix:@"-"] ? -seconds : seconds];
    }
    NSString *wanted = [name stringByReplacingOccurrencesOfString:@" " withString:@"_"];
    for (NSString *id_ in NSTimeZone.knownTimeZoneNames) {
        NSString *lower = id_.lowercaseString;
        if ([lower isEqualToString:wanted] || [lower hasSuffix:[@"/" stringByAppendingString:wanted]]) return [NSTimeZone timeZoneWithName:id_];
    }
    return nil;
}

static NSInteger offset_at(NSTimeZone *zone, double unix_) {
    return [zone secondsFromGMTForDate:[NSDate dateWithTimeIntervalSince1970:unix_]];
}

// NSCalendar turns Julian before 1582, so the clock is worked out with the C calendar, which does not.
static NSDictionary *shown_in(double unix_, NSTimeZone *zone, NSString *name) {
    NSInteger offset = offset_at(zone, unix_);
    time_t local = (time_t)unix_ + offset;
    struct tm c;
    gmtime_r(&local, &c);
    // Summer time is only worth naming where the clocks are further back at some other time of year.
    BOOL summer = NO;
    if ([zone isDaylightSavingTimeForDate:[NSDate dateWithTimeIntervalSince1970:unix_]])
        for (int step = -3; step <= 3 && !summer; step++) summer = offset_at(zone, unix_ + step * 61 * 86400.0) < offset;
    return @{@"name": name, @"zone": zone.name, @"y": @(c.tm_year + 1900), @"mo": @(c.tm_mon + 1), @"d": @(c.tm_mday), @"h": @(c.tm_hour), @"mi": @(c.tm_min), @"s": @(c.tm_sec),
             @"offset": @(offset), @"dst": @(summer)};
}

// Days from 1970 to a date (month 1 to 12). timegm gives up on early years.
static long long day_number(long long y, long long m, long long d) {
    y -= m <= 2;
    long long era = (y >= 0 ? y : y - 399) / 400, of_era = y - era * 400;
    long long of_year = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
    return era * 146097 + of_era * 365 + of_era / 4 - of_era / 100 + of_year - 719468;
}

// The moment at which the clock in `zone` reads `wall`, counted as if it were UTC.
static double moment_of(double wall, NSTimeZone *zone, NSString **warning) {
    NSInteger before = offset_at(zone, wall - 86400), after = offset_at(zone, wall + 86400);
    double early = wall - MAX(before, after), late = wall - MIN(before, after);
    BOOL first = offset_at(zone, early) == wall - early, second = offset_at(zone, late) == wall - late;
    if (first && second) {
        if (early != late) *warning = @"The clocks go back then, so that time happens twice there. The first one is used.";
        return early;
    }
    if (first) return early;
    if (second) return late;
    *warning = @"The clocks jump forward then, so that time does not happen there. The time shown is just after the jump.";
    return wall - before;
}

// A moment is "now", seconds since 1970, or the clock on the wall in `from`. It comes back as that
// clock and as the clock in each place of `to`.
static NSDictionary *moment(NSDictionary *args, NSString **why) {
    NSTimeZone *from = zone_named(args[@"from"] ?: @"");
    if (!from) { *why = [NSString stringWithFormat:@"I do not know the place \"%@\". Try a big city, such as London, or a zone such as +05:30.", args[@"from"]]; return nil; }
    NSString *kind = args[@"kind"], *warning = @"";
    double unix_ = NSDate.date.timeIntervalSince1970;
    if ([kind isEqualToString:@"unix"]) {
        unix_ = [args[@"unix"] doubleValue];
    } else if ([kind isEqualToString:@"clock"]) {
        long long days = day_number([args[@"y"] longLongValue], [args[@"mo"] longLongValue], [args[@"d"] longLongValue]);
        long long wall = days * 86400 + [args[@"h"] longLongValue] * 3600 + [args[@"mi"] longLongValue] * 60 + [args[@"s"] longLongValue];
        unix_ = moment_of((double)wall, from, &warning);
    }
    unix_ = floor(unix_);
    NSMutableArray *rows = [NSMutableArray array];
    for (NSString *name in args[@"to"]) {
        NSTimeZone *zone = zone_named(name);
        if (!zone) { *why = [NSString stringWithFormat:@"I do not know the place \"%@\". Try a big city, such as London, or a zone such as +05:30.", name]; return nil; }
        [rows addObject:shown_in(unix_, zone, name.length ? name : zone.name)];
    }
    return @{@"unix": @(unix_), @"here": shown_in(unix_, from, args[@"from"] ?: @""), @"rows": rows, @"warning": warning};
}

NSDictionary *cbw_kit_misc(NSString *job, NSDictionary *args, NSString **why) {
    if ([job isEqualToString:@"place"]) return place(args, why);
    if ([job isEqualToString:@"barcode"]) return barcode(args, why);
    if ([job isEqualToString:@"read"]) return read_codes(args, why);
    if ([job isEqualToString:@"time"]) return moment(args, why);
    *why = @"This tool is missing.";
    return nil;
}
