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

static NSCalendar *calendar_in(NSTimeZone *zone) {
    NSCalendar *calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = zone;
    return calendar;
}

static const NSCalendarUnit PARTS = NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond;

static NSDictionary *shown_in(NSDate *date, NSTimeZone *zone, NSString *name) {
    NSDateComponents *c = [calendar_in(zone) components:PARTS fromDate:date];
    return @{@"name": name, @"zone": zone.name, @"y": @(c.year), @"mo": @(c.month), @"d": @(c.day), @"h": @(c.hour), @"mi": @(c.minute), @"s": @(c.second),
             @"offset": @([zone secondsFromGMTForDate:date]), @"dst": @([zone isDaylightSavingTimeForDate:date])};
}

static BOOL same_clock(NSCalendar *calendar, NSDate *date, NSDateComponents *asked) {
    NSDateComponents *c = [calendar components:PARTS fromDate:date];
    return c.day == asked.day && c.hour == asked.hour && c.minute == asked.minute;
}

// A moment is "now", seconds since 1970, or the clock on the wall in `from`. It comes back as that
// clock and as the clock in each place of `to`.
static NSDictionary *moment(NSDictionary *args, NSString **why) {
    NSTimeZone *from = zone_named(args[@"from"] ?: @"");
    if (!from) { *why = [NSString stringWithFormat:@"I do not know the place \"%@\". Try a big city, such as London, or a zone such as +05:30.", args[@"from"]]; return nil; }
    NSString *kind = args[@"kind"], *warning = @"";
    NSDate *date = NSDate.date;
    if ([kind isEqualToString:@"unix"]) {
        date = [NSDate dateWithTimeIntervalSince1970:[args[@"unix"] doubleValue]];
    } else if ([kind isEqualToString:@"clock"]) {
        NSCalendar *calendar = calendar_in(from);
        NSDateComponents *asked = [NSDateComponents new];
        asked.year = [args[@"y"] integerValue];
        asked.month = [args[@"mo"] integerValue];
        asked.day = [args[@"d"] integerValue];
        asked.hour = [args[@"h"] integerValue];
        asked.minute = [args[@"mi"] integerValue];
        asked.second = [args[@"s"] integerValue];
        date = [calendar dateFromComponents:asked];
        if (!date) { *why = @"That date and time could not be read."; return nil; }
        if (!same_clock(calendar, date, asked)) warning = @"The clocks jump forward then, so that time does not happen there. The time shown is just after the jump.";
        else {
            for (NSNumber *step in @[@-3600, @3600, @-1800, @1800]) {
                NSDate *other = [date dateByAddingTimeInterval:step.doubleValue];
                if (!same_clock(calendar, other, asked)) continue;
                warning = @"The clocks go back then, so that time happens twice there. The first one is used.";
                if (step.doubleValue < 0) date = other;
                break;
            }
        }
    }
    NSMutableArray *rows = [NSMutableArray array];
    for (NSString *name in args[@"to"]) {
        NSTimeZone *zone = zone_named(name);
        if (!zone) { *why = [NSString stringWithFormat:@"I do not know the place \"%@\". Try a big city, such as London, or a zone such as +05:30.", name]; return nil; }
        [rows addObject:shown_in(date, zone, name.length ? name : zone.name)];
    }
    return @{@"unix": @(floor(date.timeIntervalSince1970)), @"here": shown_in(date, from, args[@"from"] ?: @""), @"rows": rows, @"warning": warning};
}

NSDictionary *cbw_kit_misc(NSString *job, NSDictionary *args, NSString **why) {
    if ([job isEqualToString:@"place"]) return place(args, why);
    if ([job isEqualToString:@"barcode"]) return barcode(args, why);
    if ([job isEqualToString:@"read"]) return read_codes(args, why);
    if ([job isEqualToString:@"time"]) return moment(args, why);
    *why = @"This tool is missing.";
    return nil;
}
