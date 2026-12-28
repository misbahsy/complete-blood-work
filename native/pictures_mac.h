#ifndef CBW_PICTURES_MAC_H
#define CBW_PICTURES_MAC_H

#include <stdint.h>

// Event byte sent on the shell's pipe, once for each result.
#define CBW_EV_IMAGES 'I'

// Byte length of the oldest result that was not taken yet, which is JSON in UTF-8.
uint64_t cbw_pictures_result_len(void);
// Copies that result into out and forgets it. Returns 0 and keeps it if out is too small.
uint64_t cbw_pictures_take_result(uint8_t *out, uint64_t cap);

// Looks for pictures in these files and folders (paths separated by NUL), then sends one "added" result.
void cbw_pictures_add(const uint8_t *paths, uint64_t len);

// Each takes JSON that `complete_blood_work.pictures` encodes, and answers later.
// A thumbnail: one "thumb" result, and pixels under key id * 4.
void cbw_pictures_thumb(const uint8_t *job, uint64_t len);
// Before and after for one picture: one "preview" result, and pixels under keys 1 and 2.
// A newer request makes older ones that have not finished say nothing.
void cbw_pictures_preview(const uint8_t *job, uint64_t len);
// Makes one copy. Sends "started" and then "made". Never replaces a file.
void cbw_pictures_make(const uint8_t *job, uint64_t len);
// Drops the copies that have not been saved yet. No file is created after this returns.
void cbw_pictures_cancel(void);

// Pixel width << 32 | height of the RGBA pixels waiting under a key, or 0.
uint64_t cbw_pictures_pixels_size(uint64_t key);
// Copies them (straight-alpha sRGB, 4 bytes each) into out and forgets them.
uint64_t cbw_pictures_take_pixels(uint64_t key, uint8_t *out, uint64_t cap);

// Shows these files (paths separated by NUL) in Finder: the ones in the same folder as the first.
void cbw_pictures_reveal(const uint8_t *paths, uint64_t len);

#endif
