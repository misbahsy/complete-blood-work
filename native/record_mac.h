#ifndef CBW_RECORD_MAC_H
#define CBW_RECORD_MAC_H

#include <stdint.h>

// Records the screen, the camera and sound into a folder. See "Recording folder" in studio_mac.h.

// Event byte sent on the shell's pipe, once for each result.
#define CBW_EV_RECORD 'R'

// What macOS allows: bit 0 screen, bit 1 microphone, bit 2 camera, bit 3 microphone was never asked for,
// bit 4 camera was never asked for.
uint32_t cbw_record_allowed(void);
// Shows the macOS prompt for the microphone (1) or the camera (2), then sends {"kind":"allowed"}.
void cbw_record_ask(uint32_t what);
void cbw_record_open_privacy_settings(uint32_t what); // 0 screen, 1 microphone, 2 camera

// JSON: {"mics":[{"id","name"}],"cameras":[{"id","name"}]}, the default device first.
// Read it with cbw_record_result_len and cbw_record_take_result: it sends {"kind":"devices",...}.
void cbw_record_list_devices(void);

// Starts a recording. `setup` is JSON:
// {"folder":str, "screen":u64, "x","y","w","h":f64 (points from the top left of that screen, w 0 for all of it),
//  "window":u64 (0 for none), "mic":str (device id, "" for none), "camera":str ("" for none), "system_sound":bool,
//  "fps":u64}
// Creates the folder, sends {"kind":"started"} at the first frame, or {"kind":"failed","why":str}.
void cbw_record_start(const uint8_t *setup, uint64_t len);
void cbw_record_pause(uint32_t on);
// Ends the recording and sends {"kind":"saved","folder":str,"seconds":f64}, or failed. When a recording ends by itself
// (disk almost full, the window closed, the screen unplugged) the same event comes with "note":str in plain English.
void cbw_record_stop(void);
// Ends it and deletes the folder that this recording created.
void cbw_record_discard(void);
// Recorded time so far in milliseconds, without pauses. 0 when not recording.
uint64_t cbw_record_elapsed(void);
// Loudness of the microphone now, 0 to 1000, for a level meter.
uint32_t cbw_record_level(void);
// Meters this microphone (a device id) without recording anything; "" stops. Never asks for permission: without it
// nothing is opened. cbw_record_start stops it, and it does nothing while a recording runs.
void cbw_record_listen(const uint8_t *mic, uint64_t len);

uint64_t cbw_record_result_len(void);
uint64_t cbw_record_take_result(uint8_t *out, uint64_t cap);

#endif
