#ifndef CBW_SHOTS_MAC_H
#define CBW_SHOTS_MAC_H

#include <stdint.h>

// Event bytes sent on the shell's pipe when slow work ends.
#define CBW_EV_SCREENS  'S'
#define CBW_EV_PICTURE  'P'
#define CBW_EV_TEXT     'T'
#define CBW_EV_FAILED   'F'

// Whether macOS lets this app see the screen, and the request that shows its permission prompt.
uint32_t cbw_shots_allowed(void);
void cbw_shots_ask(void);
void cbw_shots_open_privacy_settings(void);

// Takes a still of every screen without this app's windows, then sends CBW_EV_SCREENS. The result
// text is JSON: {"screens":[{x,y,w,h,scale}],"windows":[{id,x,y,w,h,name}]}, in points from the top
// left of the main screen, windows front to back.
void cbw_shots_freeze(void);
// A CVPixelBuffer of one still, valid until the next freeze or thaw. 0 if there is none.
uint64_t cbw_shots_still(uint64_t screen);
void cbw_shots_thaw(void);

// Each makes a new picture to edit. The first two answer at once with 1 or 0; the window one sends
// CBW_EV_PICTURE. Area is in points inside that screen.
uint32_t cbw_shots_use_area(uint64_t screen, double x, double y, double w, double h);
uint32_t cbw_shots_use_file(const uint8_t *path, uint64_t len);
uint32_t cbw_shots_use_clipboard(void);
void cbw_shots_use_window(uint64_t window);

// Pixel width << 32 | height of the picture, or 0.
uint64_t cbw_shots_size(void);

// Draws the picture with its marks. `doc` is the JSON that `complete_blood_work.shots.encode` makes.
// Returns a CVPixelBuffer valid until the next call, or 0.
uint64_t cbw_shots_render(const uint8_t *doc, uint64_t len);
uint32_t cbw_shots_copy(const uint8_t *doc, uint64_t len);
// Writes a PNG or JPEG file by its extension. 1 is saved, 0 failed, and 2 means that it would have
// replaced the file the picture came from, so nothing was written.
uint32_t cbw_shots_save(const uint8_t *doc, uint64_t len, const uint8_t *path, uint64_t path_len);

// Each reads the words in a picture on this Mac, then sends CBW_EV_TEXT with the text as the result.
// The first reads the picture as it would be saved, so nothing hidden or cropped away is read. The
// others leave the picture being edited alone. 0 means there was nothing to read.
uint32_t cbw_shots_read_text(const uint8_t *doc, uint64_t len);
uint32_t cbw_shots_read_area(uint64_t screen, double x, double y, double w, double h);
uint32_t cbw_shots_read_file(const uint8_t *path, uint64_t len);

uint64_t cbw_shots_result_len(void);
uint64_t cbw_shots_take_result(uint8_t *out, uint64_t cap);

#endif
