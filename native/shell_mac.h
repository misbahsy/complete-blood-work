#ifndef CBW_SHELL_MAC_H
#define CBW_SHELL_MAC_H

#include <stdint.h>

// Event bytes written to the pipe returned by cbw_shell_start.
#define CBW_EV_TOGGLE   't'
#define CBW_EV_OPEN     'o'
#define CBW_EV_SETTINGS 's'
#define CBW_EV_QUIT     'q'
#define CBW_EV_DROP     'd'
#define CBW_EV_DRAG_IN  'i'
#define CBW_EV_DRAG_OUT 'x'

// Adds the menu bar icon. Call on the main thread, after the first window
// exists. Returns a non-blocking descriptor that yields event bytes, or -1.
int32_t cbw_shell_start(void);

// Accepts dropped files on every titled window of this app and returns how many accept them.
// Calling it again only adds windows that are new.
uint64_t cbw_shell_accept_drops(void);

// The next event byte, or 0 when there is none.
uint32_t cbw_shell_next_event(void);

// Byte length of the last drop's paths, which are UTF-8 and separated by NUL.
uint64_t cbw_shell_drop_len(void);

// Copies those paths into out and forgets them. Returns 0 and keeps them if out is too small.
uint64_t cbw_shell_take_drop(uint8_t *out, uint64_t cap);

#endif
