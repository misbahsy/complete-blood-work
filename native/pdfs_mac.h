#ifndef CBW_PDFS_MAC_H
#define CBW_PDFS_MAC_H

#include <stdint.h>

// Event byte sent on the shell's pipe, once for each result.
#define CBW_EV_PDFS 'D'

// Byte length of the oldest result that was not taken yet, which is JSON in UTF-8.
uint64_t cbw_pdfs_result_len(void);
// Copies that result into out and forgets it. Returns 0 and keeps it if out is too small.
uint64_t cbw_pdfs_take_result(uint8_t *out, uint64_t cap);

// `paths` is NUL-separated. Ends with an "opened" result.
void cbw_pdfs_add(const uint8_t *paths, uint64_t len);
// Ends with an "opened" result for that file.
void cbw_pdfs_unlock(uint64_t source, const uint8_t *password, uint64_t len);
// Forgets every opened file.
void cbw_pdfs_reset(void);
// Draws one page into a box of at most max_w by max_h pixels. Ends with a "drawn" result.
void cbw_pdfs_render(uint64_t token, uint64_t max_w, uint64_t max_h, const uint8_t *page, uint64_t len);
// Copies the RGBA pixels of a drawn page into out and forgets them.
uint64_t cbw_pdfs_take_pixels(uint64_t token, uint8_t *out, uint64_t cap);
// Ends with a "saved", "not_smaller", "cancelled" or "failed" result. Never replaces a file.
void cbw_pdfs_save(const uint8_t *job, uint64_t len, const uint8_t *password, uint64_t password_len);
void cbw_pdfs_cancel(void);
// Width divided by height of one line of text.
double cbw_pdfs_text_shape(uint64_t script, const uint8_t *text, uint64_t len);
// Today's date as the Mac writes it, and the text on the clipboard. Both return the bytes written.
uint64_t cbw_pdfs_today(uint8_t *out, uint64_t cap);
uint64_t cbw_pdfs_clipboard(uint8_t *out, uint64_t cap);

#endif
