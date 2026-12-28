#include "record_mac.h"
#include "shell_mac.h"

#pragma clang diagnostic ignored "-Wunused-parameter"

#import <AppKit/AppKit.h>

static NSMutableArray<NSData *> *g_results; // Oldest first; used on the main thread only

// Work runs off the main thread, so results hop back before the app reads them.
static void finish(NSDictionary *result) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_results) g_results = [NSMutableArray array];
        [g_results addObject:json];
        cbw_shell_send_event(CBW_EV_RECORD);
    });
}

uint64_t cbw_record_result_len(void) { return g_results.firstObject.length; }

uint64_t cbw_record_take_result(uint8_t *out, uint64_t cap) {
    NSData *first = g_results.firstObject;
    if (!first || first.length > cap) return 0;
    [first getBytes:out length:first.length];
    [g_results removeObjectAtIndex:0];
    return first.length;
}

// Not built yet.
uint32_t cbw_record_allowed(void) { return 0; }
void cbw_record_ask(uint32_t what) {}
void cbw_record_open_privacy_settings(uint32_t what) {}
void cbw_record_list_devices(void) {}
void cbw_record_start(const uint8_t *setup, uint64_t len) { finish(@{@"kind": @"failed", @"why": @"Recording is not ready yet."}); }
void cbw_record_pause(uint32_t on) {}
void cbw_record_stop(void) {}
void cbw_record_discard(void) {}
uint64_t cbw_record_elapsed(void) { return 0; }
uint32_t cbw_record_level(void) { return 0; }
