#include "pictures_mac.h"
#include "shell_mac.h"

#import <AppKit/AppKit.h>

static NSMutableArray<NSData *> *g_results; // Oldest first; used on the main thread only

// Work runs off the main thread, so results hop back before the app reads them.
__attribute__((unused)) static void finish(NSDictionary *result) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_results) g_results = [NSMutableArray array];
        [g_results addObject:json];
        cbw_shell_send_event(CBW_EV_IMAGES);
    });
}

uint64_t cbw_pictures_result_len(void) { return g_results.firstObject.length; }

uint64_t cbw_pictures_take_result(uint8_t *out, uint64_t cap) {
    NSData *first = g_results.firstObject;
    if (!first || first.length > cap) return 0;
    [first getBytes:out length:first.length];
    [g_results removeObjectAtIndex:0];
    return first.length;
}
