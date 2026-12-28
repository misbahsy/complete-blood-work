#include "studio_mac.h"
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
        cbw_shell_send_event(CBW_EV_STUDIO);
    });
}

uint64_t cbw_studio_result_len(void) { return g_results.firstObject.length; }

uint64_t cbw_studio_take_result(uint8_t *out, uint64_t cap) {
    NSData *first = g_results.firstObject;
    if (!first || first.length > cap) return 0;
    [first getBytes:out length:first.length];
    [g_results removeObjectAtIndex:0];
    return first.length;
}

// Not built yet.
void cbw_studio_open(const uint8_t *folder, uint64_t len) { finish(@{@"kind": @"failed", @"why": @"The studio is not ready yet."}); }
void cbw_studio_close(void) {}
uint32_t cbw_studio_set(const uint8_t *look, uint64_t look_len, const float *frames, uint64_t count) { return 0; }
void cbw_studio_show(uint64_t frame, uint64_t max_h) {}
void cbw_studio_play(uint64_t frame, uint64_t max_h) {}
void cbw_studio_pause(void) {}
uint64_t cbw_studio_position(void) { return 0; }
uint64_t cbw_studio_frame(void) { return 0; }
uint64_t cbw_studio_peaks(float *out, uint64_t count) { return 0; }
void cbw_studio_make_strip(uint64_t pictures, uint64_t height) {}
uint64_t cbw_studio_take_strip(uint8_t *out, uint64_t cap) { return 0; }
void cbw_studio_export(const uint8_t *path, uint64_t len, uint32_t kind) {}
void cbw_studio_cancel_export(void) {}
