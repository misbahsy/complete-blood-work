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
#define CBW_EV_STOP_RECORDING 'p'

// Adds the menu bar icon. Call on the main thread, after the first window
// exists. Returns a non-blocking descriptor that yields event bytes, or -1.
int32_t cbw_shell_start(void);

// While on, the menu bar icon is a red record sign and its menu starts with "Stop recording".
void cbw_shell_recording(uint32_t on);

// Accepts dropped files on every titled window of this app and returns how many accept them.
// Calling it again only adds windows that are new.
uint64_t cbw_shell_accept_drops(void);

// Puts an event byte in the pipe. Safe on any thread.
void cbw_shell_send_event(uint8_t byte);

// The next event byte, or 0 when there is none.
uint32_t cbw_shell_next_event(void);

// Byte length of the last drop's paths, which are UTF-8 and separated by NUL.
uint64_t cbw_shell_drop_len(void);

// Copies those paths into out and forgets them. Returns 0 and keeps them if out is too small.
uint64_t cbw_shell_take_drop(uint8_t *out, uint64_t cap);

// Stops the Mac and its screen from sleeping for this many seconds, or until cbw_shell_allow_sleep
// when it is 0. Replaces an earlier request. Returns 1, or 0 if macOS refused.
uint32_t cbw_shell_stay_awake(uint64_t seconds);
void cbw_shell_allow_sleep(void);

// Copies text for this Mac only (not Universal Clipboard), marked as private so that clipboard
// history apps leave it out. Returns 1 on success.
uint32_t cbw_shell_copy_secret(const uint8_t *text, uint64_t len);

// The full path of this program. Returns its length, or 0 if out is too small.
uint64_t cbw_shell_program(uint8_t *out, uint64_t cap);

#endif
