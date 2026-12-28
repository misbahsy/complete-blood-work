#include "kit_mac.h"
#import <AppKit/AppKit.h>

static NSDictionary *pick_color(NSString **why) {
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
    __block NSColor *picked = nil;
    __block BOOL done = NO;
    NSColorSampler *sampler = [NSColorSampler new];
    [sampler showSamplerWithSelectionHandler:^(NSColor *color) {
        picked = color;
        done = YES;
    }];
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:120];
    while (!done && end.timeIntervalSinceNow > 0) {
        @autoreleasepool {
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate dateWithTimeIntervalSinceNow:0.1] inMode:NSDefaultRunLoopMode dequeue:YES];
            if (e) [NSApp sendEvent:e];
        }
    }
    NSColor *c = [picked colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (!c) {
        *why = @"No color was picked.";
        return nil;
    }
    return @{@"red": @(lround(c.redComponent * 255)), @"green": @(lround(c.greenComponent * 255)), @"blue": @(lround(c.blueComponent * 255))};
}

NSDictionary *cbw_kit_screen(NSString *job, NSDictionary *args, NSString **why) {
    (void)args;
    if ([job isEqualToString:@"color"]) return pick_color(why);
    *why = @"This tool is missing.";
    return nil;
}
