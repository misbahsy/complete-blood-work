#ifndef CBW_PDFS_MAC_H
#define CBW_PDFS_MAC_H

#include <stdint.h>

// Event byte sent on the shell's pipe, once for each result.
#define CBW_EV_PDFS 'D'

// Byte length of the oldest result that was not taken yet, which is JSON in UTF-8.
uint64_t cbw_pdfs_result_len(void);
// Copies that result into out and forgets it. Returns 0 and keeps it if out is too small.
uint64_t cbw_pdfs_take_result(uint8_t *out, uint64_t cap);

#endif
